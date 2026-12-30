//! HIR body types: expressions, patterns, statements, and their arena container.
//!
//! The HIR is a desugared, partially-resolved representation where:
//! - All syntactic sugar is expanded (operators → protocol calls, for → loop, etc.)
//! - Scope-resolvable names are resolved to entities/locals
//! - Type-dependent names (methods, fields) remain as strings for type inference
//! - Types are resolved to entities (not just names)

use kestrel_ast::arena::{Arena, Idx};
use kestrel_ast::{BinaryOp, CompoundAssignOp, PostfixOp, UnaryOp};
use kestrel_hecs::Entity;
use kestrel_span::Span;

use crate::builtin::Builtin;
use crate::res::{Local, LocalId};
use crate::ty::HirTy;

// ===== Arena index type aliases =====

pub type HirExprId = Idx<HirExpr>;
pub type HirPatId = Idx<HirPat>;
pub type HirStmtId = Idx<HirStmt>;

// ===== Top-level body container =====

/// A function/getter/setter body after HIR lowering: arenas of desugared
/// expressions, patterns, and statements, plus a locals table.
#[derive(Clone, Debug, Hash)]
pub struct HirBody {
    pub exprs: Arena<HirExpr>,
    pub pats: Arena<HirPat>,
    pub stmts: Arena<HirStmt>,
    pub locals: Arena<Local>,
    /// Function parameters in declaration order
    pub params: Vec<LocalId>,
    /// Top-level statements in the body
    pub statements: Vec<HirStmtId>,
    /// Trailing expression (the block's value), if any
    pub tail_expr: Option<HirExprId>,
    /// Statements that originated from guard desugaring.
    /// Used by the guard divergence analyzer to check that the else block diverges.
    pub guard_stmts: Vec<HirStmtId>,
    /// Original condition expressions from while-loop desugaring.
    /// Used by the condition type analyzer to check that while conditions are Bool.
    pub while_conditions: Vec<HirExprId>,
    /// Every `|>` in the body, with what its right side was. Type inference
    /// rewords a failed pipe's errors into a fix-it from this.
    pub pipes: Vec<PipeSite>,
    /// Source extent of every `unsafe expr` / `unsafe { … }` in the body,
    /// in source order. The wrapper itself lowers to its operand, so HIR is
    /// unchanged for every other pass; the unsafe-use analyzer reads these
    /// to decide which uses are inside an unsafe context (a lexical rule).
    pub unsafe_regions: Vec<Span>,
}

/// One `lhs |> rhs` (`SugarKind::Pipe`), as HIR lowering saw its right side.
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub struct PipeSite {
    /// The whole pipe's span; the call it builds carries it too.
    pub span: Span,
    /// The right side's span.
    pub rhs_span: Span,
    /// The right side, as written.
    pub rhs_text: String,
    pub shape: PipeShape,
}

/// What a pipe's right side was, for its fix-it.
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub enum PipeShape {
    /// A call with `_` in its arguments: the slot is explicit, no fix-it.
    Slotted,
    /// A path, called with the piped value: `x |> f`. `call` is that call.
    Path { call: HirExprId },
    /// A call with no `_`, whose result is called: `x |> f(a)`.
    /// `suggestion` is the call with a leading slot: `f(_, a)`.
    CallValue { suggestion: String },
    /// `x |> f ?? d`, which is `x |> (f ?? d)`.
    Coalesce,
    /// A closure literal: its own errors say what's wrong.
    Closure,
    /// Anything else, called with the piped value.
    Value,
}

impl HirBody {
    /// An empty body — no exprs/pats/stmts/locals/params. Used as the (unused)
    /// HIR backing when hand-synthesizing a MIR body that drives the OSSA emit
    /// helpers directly (e.g. stored-var witness accessors) rather than lowering
    /// from an AST body.
    pub fn empty() -> Self {
        Self {
            exprs: Arena::default(),
            pats: Arena::default(),
            stmts: Arena::default(),
            locals: Arena::default(),
            params: Vec::new(),
            statements: Vec::new(),
            tail_expr: None,
            guard_stmts: Vec::new(),
            while_conditions: Vec::new(),
            pipes: Vec::new(),
            unsafe_regions: Vec::new(),
        }
    }

    /// Every `?.` bind in the body: its scrutinee `ProtocolCall` and the
    /// `.Some` arm's binder `$o` (see `MatchSource::OptionalChain`).
    pub fn optional_chain_binds(&self) -> Vec<OptionalChainBind> {
        let mut binds = Vec::new();
        for (_, expr) in self.exprs.iter() {
            let HirExpr::Match {
                scrutinee,
                arms,
                source: MatchSource::OptionalChain,
                ..
            } = expr
            else {
                continue;
            };
            // Arm 0 is the `Some($o)` lang-case pattern by construction.
            let Some(HirPat::Variant { args, .. }) = arms.first().map(|a| &self.pats[a.pattern])
            else {
                continue;
            };
            let Some(HirPat::Binding { local, .. }) = args.first().map(|a| &self.pats[a.pattern])
            else {
                continue;
            };
            binds.push(OptionalChainBind {
                scrutinee: *scrutinee,
                binder: *local,
            });
        }
        binds
    }

    /// Every expression in `block`, nested blocks and closure bodies
    /// included, in no particular order.
    pub fn exprs_in_block(&self, block: &HirBlock) -> Vec<HirExprId> {
        let mut found = Vec::new();
        let mut exprs: Vec<HirExprId> = Vec::new();
        let mut blocks: Vec<&HirBlock> = vec![block];
        loop {
            if let Some(block) = blocks.pop() {
                exprs.extend(block.stmts.iter().filter_map(|&s| match &self.stmts[s] {
                    HirStmt::Let { value, .. } => *value,
                    HirStmt::Expr { expr, .. } => Some(*expr),
                    HirStmt::Deinit { .. } => None,
                }));
                exprs.extend(block.tail_expr);
                continue;
            }
            let Some(id) = exprs.pop() else {
                return found;
            };
            found.push(id);
            let values = |args: &[HirCallArg]| args.iter().map(|a| a.value).collect::<Vec<_>>();
            match &self.exprs[id] {
                HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
                    exprs.extend(elements)
                },
                HirExpr::Dict { entries, .. } => {
                    exprs.extend(entries.iter().flat_map(|e| [e.key, e.value]))
                },
                HirExpr::Closure { body, .. }
                | HirExpr::Loop { body, .. }
                | HirExpr::Block { body, .. } => blocks.push(body),
                HirExpr::Borrow { inner, .. }
                | HirExpr::Field { base: inner, .. }
                | HirExpr::TupleIndex { base: inner, .. }
                | HirExpr::TakePayload { expr: inner, .. }
                | HirExpr::Sugar { inner, .. } => exprs.push(*inner),
                HirExpr::ImplicitMember { owner, args, .. } => {
                    exprs.extend(owner);
                    exprs.extend(values(args.as_deref().unwrap_or_default()));
                },
                HirExpr::Call { callee, args, .. } => {
                    exprs.push(*callee);
                    exprs.extend(values(args));
                },
                HirExpr::MethodCall { receiver, args, .. }
                | HirExpr::ProtocolCall { receiver, args, .. } => {
                    exprs.push(*receiver);
                    exprs.extend(values(args));
                },
                HirExpr::If {
                    condition,
                    then_body,
                    else_body,
                    ..
                } => {
                    exprs.push(*condition);
                    blocks.push(then_body);
                    blocks.extend(else_body);
                },
                HirExpr::Match {
                    scrutinee, arms, ..
                } => {
                    exprs.push(*scrutinee);
                    exprs.extend(
                        arms.iter()
                            .flat_map(|a| a.guard.into_iter().chain([a.body])),
                    );
                },
                HirExpr::Return { value, .. } => exprs.extend(value),
                HirExpr::Assign { target, value, .. } => exprs.extend([target, value]),
                HirExpr::Literal { .. }
                | HirExpr::Local(..)
                | HirExpr::Def(..)
                | HirExpr::TypeRef { .. }
                | HirExpr::OverloadSet { .. }
                | HirExpr::Break { .. }
                | HirExpr::Continue { .. }
                | HirExpr::Error { .. } => {},
            }
        }
    }

    /// The local a place expression projects from, through fields, tuple
    /// elements and transparent sugar (`a.b.0` → `a`).
    pub fn place_root(&self, mut expr: HirExprId) -> Option<LocalId> {
        loop {
            match &self.exprs[expr] {
                HirExpr::Local(local, _) => return Some(*local),
                HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => expr = *base,
                HirExpr::Sugar { inner, .. } => expr = *inner,
                _ => return None,
            }
        }
    }
}

/// One `?.` bind (`HirBody::optional_chain_binds`).
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct OptionalChainBind {
    /// `ProtocolCall(base, OptionalChain, …)`.
    pub scrutinee: HirExprId,
    /// `$o`: the payload binder of the `.Some` arm.
    pub binder: LocalId,
}

/// Name of the synthetic local a destructuring `let` binds a non-place
/// initializer to (`let (a, b) = f()` is `{ let $let_tmp = f(); match
/// $let_tmp { (a, b) => () } }`). Nothing else reads it, so the destructure
/// may move out of it.
pub const LET_DESTRUCTURE_TEMP: &str = "$let_tmp";

/// Where a `HirExpr::Match` came from. Drives diagnostic phrasing and lets
/// analyzers skip desugared matches (for-loop bodies, if-let wildcards) that
/// would otherwise produce false-positive unreachable / irrefutable warnings.
#[derive(Copy, Clone, Debug, Hash, PartialEq, Eq)]
pub enum MatchSource {
    /// `match x { ... }` written by the user.
    UserMatch,
    /// Desugared from `if let p = v { ... } else { ... }`.
    IfLet,
    /// Desugared from `while let p = v { ... }`.
    WhileLet,
    /// Desugared from `guard <condition> else { ... }` (bool-only, no pattern bindings).
    Guard,
    /// CPS-desugared from `guard let p = v else { ... }`: pattern arm = continuation,
    /// wildcard arm = else body (must diverge).
    GuardLet,
    /// Desugared from `for p in iter { ... }` (the Option match on iterator.next()).
    ForLoop,
    /// Desugared from `let <pattern> = expr;`. A non-place initializer is
    /// first bound to a [`LET_DESTRUCTURE_TEMP`] local, the scrutinee.
    LetDestructure,
    /// Desugared from a destructured fn / method / closure parameter
    /// (`func f((a, b): (I, I))` or `{ ((a, b): (I, I)) in ... }`).
    /// Distinct from `LetDestructure` so inference can skip the cascading
    /// tuple-arity equate when `param_pattern` will emit E111 for the same site.
    ParamDestructure,
    /// Desugared from `try expr` (Continue/Break matching on ControlFlow).
    TryOp,
    /// Desugared from `x is T` or `x as? T`: one `is T` arm and `_`.
    TypeTest,
    /// One `?.` bind of an optional chain: the scrutinee is
    /// `ProtocolCall(base, OptionalChain, chainBorrow | chainTake)`, the arms
    /// are `.Some($o) => <rest of the chain>` and `.None => .None`. Arms are
    /// checked against `Optional[α]`, so the tail is wrapped or flattened.
    OptionalChain,
}

impl MatchSource {
    /// True if this match is a desugared construct whose arms are synthetic
    /// (analyzers should skip exhaustiveness/redundancy checks).
    pub fn is_desugared(self) -> bool {
        !matches!(self, MatchSource::UserMatch)
    }
}

/// Identifies the user-facing language construct that produced a `HirExpr::Sugar`
/// wrapper's `inner` subtree. Lets post-typing analyzers fire user-language
/// diagnostics anchored on the surface keyword without re-deriving the source
/// from protocol identity, and serves as the anchor for cascade suppression
/// (inference emits a kind-specific primary `Conforms` whose failure poisons
/// the receiver TyVar so synthesized inner Member/ImplicitMember errors absorb).
#[derive(Copy, Clone, Debug, Hash, PartialEq, Eq)]
pub enum SugarKind {
    /// `for pat in iter { ... }` — `inner` is the outer `Block`
    /// (`let $iter = iter.iter(); loop { match $iter.next() { … } }`).
    ForLoop,
    /// `try expr` — `inner` is the `Match { source: TryOp, … }` whose
    /// scrutinee is `ProtocolCall(operand, Tryable, "tryExtract")`.
    Try,
    /// `lhs += rhs` (and other `CompoundAssignOp`s) — `inner` is the
    /// `ProtocolCall(lhs, AddAssign, "addAssign", [rhs])`, or `HirExpr::Error`
    /// if the AST-level place check rejected the LHS at desugar time.
    CompoundAssign,
    /// `"hello \(name)!"` — `inner` is the Block containing the
    /// accumulator init / append / `init(interpolation:)` sequence.
    StringInterpolation,
    /// `x is T` / `x is not T` — `inner` is `match x { is T => true, _ =>
    /// false }` (arms swapped for `is not`).
    TypeTest,
    /// `x as? T` — `inner` is the Block `{ let $cast: Optional[&T] = match x
    /// { &$hit is T => .Some($hit), _ => .None }; $cast }`.
    Cast,
    /// `consuming x as? T` — `inner` is the Block `{ let $boxed = x; if
    /// $boxed is T { .Ok(TakePayload($boxed)) } else { .Err($boxed) } }`.
    ConsumingCast,
    /// `lhs |> rhs` — `inner` is the call it rewrites to (`rhs(lhs)`, or
    /// `rhs` with its `_` slots filled), wrapped in `{ let $pipe = lhs; … }`
    /// when `lhs` is not a place. No protocol: pipe is function application.
    Pipe,
    /// `f(_, 1)` / `map(_.name)` — `inner` is the synthesized `Closure` whose
    /// parameters stand for the `_`s.
    Placeholder,
    /// `a?.b.c` — `inner` is the outermost `Match { source: OptionalChain }`;
    /// each further bind is a nested match in the `.Some` arm.
    OptionalChain,
    /// `throw e` — `inner` is the `Return` of `.Err(e)`. Lets later stages
    /// tell a `throw` from a written `return`; code matching `Return`
    /// shallowly must peel it (`HirBody::peel_throw`).
    Throw,
}

/// A nested code block (if/loop/match arm bodies, desugared blocks).
#[derive(Clone, Debug, Hash)]
pub struct HirBlock {
    pub stmts: Vec<HirStmtId>,
    pub tail_expr: Option<HirExprId>,
}

/// A name read from a name-bearing HIR position (field accesses, method
/// calls, implicit-member, struct-pat fields, …).
///
/// `Missing` means the parser recovered from an absent identifier (cursor
/// mid-edit, `foo.` with no member yet). Inference must short-circuit to
/// `ResolvedTy::Error` on `Missing` instead of emitting a "name not found"
/// cascade — the parser already reported the gap.
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub enum HirName {
    Name(String),
    Missing,
}

impl HirName {
    /// Convenience constructor for the non-missing case. Use at desugar
    /// sites that hard-code names (operator method names like `"add"`,
    /// for-loop method names like `"next"`) — those are never missing
    /// because the parser doesn't synthesize them.
    pub fn name(s: impl Into<String>) -> Self {
        HirName::Name(s.into())
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            HirName::Name(s) => Some(s),
            HirName::Missing => None,
        }
    }

    /// `&str` view that collapses `Missing` to `""`. Use at boundaries where
    /// a string is structurally required — e.g. building MIR call witness
    /// keys — and you've already verified inference will short-circuit
    /// `Missing` to `Error` upstream so the empty string is unreachable in
    /// practice. Prefer `as_str()` whenever the consumer can branch on the
    /// `Option`.
    pub fn as_str_or_empty(&self) -> &str {
        self.as_str().unwrap_or("")
    }

    pub fn is_missing(&self) -> bool {
        matches!(self, HirName::Missing)
    }
}

impl std::fmt::Display for HirName {
    /// Renders `Missing` as `""`. Same caveats as `as_str_or_empty`: only
    /// used in diagnostic / debug paths that won't fire for missing names
    /// because inference's `HirName::Missing` short-circuit poisons the
    /// expression to `ResolvedTy::Error` first.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str_or_empty())
    }
}

// ===== Expressions (20 variants) =====

/// Desugared expression. All operators, for-loops, while-loops, try/throw,
/// and string interpolation have been lowered into calls and control flow.
#[derive(Clone, Debug, Hash)]
pub enum HirExpr {
    // === Values ===
    Literal {
        value: HirLiteral,
        span: Span,
    },
    Tuple {
        elements: Vec<HirExprId>,
        span: Span,
    },
    Array {
        elements: Vec<HirExprId>,
        span: Span,
    },
    Dict {
        entries: Vec<HirDictEntry>,
        span: Span,
    },
    Closure {
        params: Vec<HirClosureParam>,
        body: HirBlock,
        span: Span,
    },

    // === Resolved references ===
    /// Local variable, resolved by name resolution
    Local(LocalId, Span),
    /// Function, enum case, type, etc. — resolved by name resolution.
    /// Optional type args for explicit generic instantiation (e.g., `Pointer[UInt8]`).
    Def(Entity, Vec<crate::ty::HirTy>, Span),
    /// A type written in expression position whose meaning needs more than
    /// one entity — today the receiver of a static call on an associated-type
    /// projection, `B.Item.zero()`. Carries the full `HirTy`
    /// (`AssocProjection { base: Param(B), assoc: Item }`), so inference types
    /// it exactly as the annotation `-> B.Item` and the projection keeps its
    /// base (G17 S5). A `Def` of the alias entity would drop `B`.
    TypeRef {
        ty: crate::ty::HirTy,
        span: Span,
    },
    /// Multiple overloaded function entities sharing the same name.
    /// Resolved by type inference at the call site via OverloadedCall constraint.
    OverloadSet {
        candidates: Vec<Entity>,
        type_args: Vec<crate::ty::HirTy>,
        span: Span,
    },

    /// `&expr` / `&mutating expr` — a borrow of a place (stage 1.5 named
    /// ref bindings). Only constructed by the `let`-initializer carve in
    /// hir-lower; everywhere else prefix `&` is rejected (E488). Types as
    /// `&T` / `&mutating T` of the inner place's value type.
    Borrow {
        inner: HirExprId,
        mutating: bool,
        span: Span,
    },

    // === Access (member name resolved by type inference) ===
    Field {
        base: HirExprId,
        name: HirName,
        span: Span,
    },
    TupleIndex {
        base: HirExprId,
        index: u32,
        span: Span,
    },
    /// `.Case` or `.Case(args)` — resolved by type inference based on expected
    /// type. With an `owner`, the member is named through a type instead —
    /// `Opt[Int64].Some(1)`, `Opt.Some(x)`, `Self.None` — and `owner` (a
    /// type-level `Def`/`TypeRef` receiver) is the type it is looked up on,
    /// so the type's args are the owner's, never mixed into a flat list.
    ImplicitMember {
        owner: Option<HirExprId>,
        name: HirName,
        args: Option<Vec<HirCallArg>>,
        /// Set by desugarings that call one protocol requirement on the
        /// expected type (`try`'s `FromResidual.fromResidual`): the member IS
        /// this requirement (the `@builtin`-tagged entity), so inference types
        /// it from the requirement's signature with `Self` = the expected type
        /// instead of looking `name` up among the type's members — which would
        /// see every same-named static of every extension. `None` for
        /// user-written `.name` and enum-case sugar.
        requirement: Option<Entity>,
        span: Span,
    },

    // === Calls ===
    /// Direct function/constructor call: `foo(x)`, `Point(x: 1, y: 2)`
    Call {
        callee: HirExprId,
        args: Vec<HirCallArg>,
        span: Span,
    },
    /// User-written method call: `x.foo()` or `x.map[Int](...)`.
    /// Method resolved by type inference.
    MethodCall {
        receiver: HirExprId,
        method: HirName,
        type_args: Option<Vec<HirTy>>,
        args: Vec<HirCallArg>,
        span: Span,
    },
    /// Protocol method call (from desugared operators, for-loops, try, etc.).
    /// Protocol entity is resolved by name resolution. Type inference generates
    /// a conformance constraint: receiver must conform to `protocol`.
    ProtocolCall {
        receiver: HirExprId,
        protocol: Entity,
        method: HirName,
        /// The `@builtin`-tagged requirement of `protocol` this call IS
        /// (operators' `AddOperatorMethod`, …). When set, inference types the
        /// call from this requirement — never by looking `method` up among the
        /// receiver's members — and MIR keys the witness from it. `None` falls
        /// back to the by-name lookup (a prelude without the method tag, and
        /// desugarings not converted yet).
        requirement: Option<Entity>,
        type_args: Option<Vec<HirTy>>,
        args: Vec<HirCallArg>,
        /// True when this call was desugared from an operator (binary, unary,
        /// postfix, short-circuit, compound-assign) — i.e. the method follows
        /// the `Output = Self`-by-convention operator protocols. False for
        /// other sugar (for-in's iterate/next, try's branch). Consumed by the
        /// solver's literal-inference passes, which must not apply
        /// operator-shaped reasoning to non-operator sugar.
        from_operator: bool,
        span: Span,
    },

    // === Control flow ===
    If {
        condition: HirExprId,
        then_body: HirBlock,
        else_body: Option<HirBlock>,
        span: Span,
    },
    Loop {
        label: Option<String>,
        body: HirBlock,
        span: Span,
    },
    Match {
        scrutinee: HirExprId,
        arms: Vec<HirMatchArm>,
        source: MatchSource,
        span: Span,
    },
    Break {
        label: Option<String>,
        span: Span,
    },
    Continue {
        label: Option<String>,
        span: Span,
    },
    Return {
        value: Option<HirExprId>,
        span: Span,
    },

    // === Other ===
    Assign {
        target: HirExprId,
        value: HirExprId,
        span: Span,
    },
    /// Block expression: `{ stmts; tail_expr }`.
    /// Used when a match arm body contains statements before its result
    /// expression, for `unsafe { }`, and by desugarings.
    Block {
        body: HirBlock,
        span: Span,
        /// The block is a drop scope of its own: its locals drop at its `}`
        /// (`unsafe { }`). Otherwise they live to the enclosing scope's end,
        /// which desugarings and match arms (scoped by the arm) rely on.
        own_scope: bool,
    },
    /// Malformed expression (error recovery)
    Error {
        span: Span,
    },
    /// Consume an existential box whose payload is known to be `target`
    /// (a preceding `is` test proved it) and return the payload by value.
    /// Only produced by the `consuming x as? T` desugaring.
    TakePayload {
        expr: HirExprId,
        target: crate::ty::HirTy,
        span: Span,
    },

    /// Transparent wrapper marking that `inner` was synthesized from
    /// desugaring a user-language construct identified by `kind`.
    /// Type-of(Sugar) == type-of(inner); `span` is the user-typed span
    /// (covers the keyword like `for`/`try` or operator like `+=`).
    /// All consumers of `HirExpr` must recurse into `inner` transparently
    /// — see `SugarKind` for the per-kind cascade-suppression contract.
    Sugar {
        kind: SugarKind,
        inner: HirExprId,
        span: Span,
    },
}

// ===== Statements (3 variants) =====

/// HIR statement. Guard is desugared into if + diverging block.
#[derive(Clone, Debug, Hash)]
pub enum HirStmt {
    Let {
        local: LocalId,
        ty: Option<HirTy>,
        value: Option<HirExprId>,
        span: Span,
    },
    Expr {
        expr: HirExprId,
        span: Span,
    },
    /// Destructor registration: `deinit name` binds a cleanup action to a local.
    /// `local` is resolved during HIR lowering; `None` means the name did not
    /// resolve to any in-scope local (diagnostic is emitted at lowering time).
    Deinit {
        name: HirName,
        local: Option<LocalId>,
        span: Span,
    },
    // Guard desugared: if !condition { else_body } where else_body diverges
}

// ===== Patterns (10 variants) =====

/// HIR pattern. `Rest` patterns are absorbed during lowering.
#[derive(Clone, Debug, Hash)]
pub enum HirPat {
    Wildcard {
        span: Span,
    },
    /// Binding resolved to a local slot
    Binding {
        local: LocalId,
        /// `&`/`&mutating` binder (stage 1.5 `&` patterns): `None` = plain
        /// owned binding, `Some(false)` = `&name` (borrows the payload in
        /// place), `Some(true)` = `&mutating name`.
        by_ref: Option<bool>,
        span: Span,
    },
    Tuple {
        prefix: Vec<HirPatId>,
        has_rest: bool,
        suffix: Vec<HirPatId>,
        span: Span,
    },
    Literal {
        value: HirLiteral,
        span: Span,
    },
    Range {
        start: Option<HirLiteral>,
        end: Option<HirLiteral>,
        inclusive: bool,
        span: Span,
    },
    /// Fully qualified variant: resolved by name resolution
    Variant {
        entity: Entity,
        args: Vec<HirPatArg>,
        span: Span,
    },
    /// Implicit variant (`.Case`): resolved by type inference
    ImplicitVariant {
        name: HirName,
        args: Vec<HirPatArg>,
        span: Span,
    },
    Struct {
        entity: Entity,
        fields: Vec<HirStructPatField>,
        has_rest: bool,
        span: Span,
    },
    Array {
        prefix: Vec<HirPatId>,
        /// Rest pattern:
        /// - `None` — no rest (`[a, b]`)
        /// - `Some(None)` — bare rest (`[a, .., b]`)
        /// - `Some(Some(local))` — named rest (`[a, ..name, b]`), bound to `Slice[T]`
        rest: Option<Option<LocalId>>,
        suffix: Vec<HirPatId>,
        span: Span,
    },
    Or {
        alternatives: Vec<HirPatId>,
        span: Span,
    },
    /// `name @ subpattern` — binds the whole matched value while also matching a subpattern.
    At {
        binding: LocalId,
        subpattern: HirPatId,
        span: Span,
    },
    /// `[c] is T [{ .. }]`: the scrutinee is an existential whose payload is
    /// a `target`. `binding` (`c`) borrows the payload as `&T`; `sub` (a
    /// struct pattern, or `_`) matches the payload in place.
    TypeTest {
        binding: Option<LocalId>,
        target: crate::ty::HirTy,
        sub: HirPatId,
        span: Span,
    },
    /// Error recovery
    Error {
        span: Span,
    },
}

impl HirPat {
    /// Takes its scrutinee apart (or tests its value) rather than binding
    /// it whole: such a pattern matches through a ref to the pointee.
    pub fn destructures(&self) -> bool {
        matches!(
            self,
            HirPat::Tuple { .. }
                | HirPat::Struct { .. }
                | HirPat::Variant { .. }
                | HirPat::ImplicitVariant { .. }
                | HirPat::Literal { .. }
                | HirPat::Range { .. }
        )
    }
}

// ===== Supporting types =====

/// Parsed literal value. Unlike `AstLiteral` which stores source text,
/// HIR literals have been parsed into their concrete types.
#[derive(Clone, Debug, PartialEq)]
pub enum HirLiteral {
    /// Integer literal magnitude as `i128` so every valid target value
    /// round-trips losslessly: `UInt64.maxValue` (2^64-1) stays a positive
    /// magnitude, and the `2^63`/`i64::MIN` collision that hid out-of-range
    /// `Int64` literals can no longer occur. Negation is applied by the
    /// `negate` operator, not folded here. The range check lives in the
    /// integer-literal-range analyzer (E121).
    Integer(i128),
    Float(f64),
    /// Decoded string value plus any escape-sequence errors discovered during
    /// lowering. Errors are data on the node — a separate analyzer turns them
    /// into diagnostics. Codegen consumes `value` directly.
    String {
        value: String,
        escape_errors: Vec<EscapeError>,
    },
    /// Unicode scalar value (a valid `char`: `<= 0x10FFFF` and not a surrogate)
    /// plus any escape-sequence errors found decoding it.
    ///
    /// Errors are carried exactly like `String`'s, so the same analyzer assigns
    /// the same E700-E703 codes. They used to be `ctx.accumulate`d ad hoc from
    /// the char decoder — uncoded, and skipped entirely in pattern position, so
    /// `'\u{D800}'` in a `match` arm silently became NUL (F26).
    Char {
        value: u32,
        escape_errors: Vec<EscapeError>,
    },
    Bool(bool),
    Null,
}

/// An escape-sequence error discovered while decoding a string literal.
/// Stored on `HirLiteral::String` and surfaced by the string-escape analyzer.
#[derive(Clone, Debug, PartialEq)]
pub struct EscapeError {
    pub span: Span,
    pub kind: EscapeErrorKind,
}

// `EscapeErrorKind` / `UnicodeEscapeErrorReason` live in `kestrel-ast` beside
// the decoder that produces them: `kestrel-ast-builder` needs them too (the
// literal segments of interpolated strings) and cannot depend on `kestrel-hir`.
// Re-exported here so every existing `kestrel_hir::body::EscapeErrorKind` path
// keeps working — there is still exactly one definition (F26).
pub use kestrel_ast::escape::{EscapeErrorKind, UnicodeEscapeErrorReason};

/// Manual Hash because f64 doesn't implement Hash.
/// We hash the bit representation which is deterministic.
/// String escape errors are derived from `value` + source spans, so we hash
/// `value` only — two literals with the same decoded value hash equal even
/// if their error lists differ in span detail.
impl std::hash::Hash for HirLiteral {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        std::mem::discriminant(self).hash(state);
        match self {
            HirLiteral::Integer(v) => v.hash(state),
            HirLiteral::Float(v) => v.to_bits().hash(state),
            HirLiteral::String { value, .. } => value.hash(state),
            HirLiteral::Char { value, .. } => value.hash(state),
            HirLiteral::Bool(v) => v.hash(state),
            HirLiteral::Null => {},
        }
    }
}

/// A single argument in a call expression.
#[derive(Clone, Debug, Hash)]
pub struct HirCallArg {
    pub label: Option<String>,
    pub value: HirExprId,
    /// An unlabeled trailing closure (`f(x) { … }`, `f { … }`). It may also
    /// fill a labeled closure-typed parameter; see
    /// `kestrel_ast_builder::arg_binding`.
    pub trailing_closure: bool,
}

/// A key-value entry in a dictionary literal.
#[derive(Clone, Debug, Hash)]
pub struct HirDictEntry {
    pub key: HirExprId,
    pub value: HirExprId,
}

/// A place where a pattern borrows from its scrutinee instead of copying
/// or moving out of it.
#[derive(Clone, Copy, Debug)]
pub struct PatBorrow<'a> {
    /// `&mutating name`: the borrow needs a mutable scrutinee place.
    pub mutating: bool,
    pub span: &'a Span,
    /// A type test (`c is T`) reads its payload in place; every other
    /// borrow is a written `&` / `&mutating` binder.
    pub type_test: bool,
}

/// Every borrow in `pat`, in source order. The single walk behind "does
/// this pattern borrow?" questions: place-mode match lowering, E210, E499,
/// and which accessor a failable scrutinee reads through.
pub fn pat_borrows(pats: &Arena<HirPat>, pat: HirPatId) -> Vec<PatBorrow<'_>> {
    let mut out = Vec::new();
    collect_pat_borrows(pats, pat, &mut out);
    out
}

fn collect_pat_borrows<'a>(pats: &'a Arena<HirPat>, pat: HirPatId, out: &mut Vec<PatBorrow<'a>>) {
    let children: Vec<HirPatId> = match &pats[pat] {
        HirPat::Binding {
            by_ref: Some(mutating),
            span,
            ..
        } => {
            out.push(PatBorrow {
                mutating: *mutating,
                span,
                type_test: false,
            });
            Vec::new()
        },
        HirPat::At { subpattern, .. } => vec![*subpattern],
        HirPat::TypeTest { sub, span, .. } => {
            out.push(PatBorrow {
                mutating: false,
                span,
                type_test: true,
            });
            vec![*sub]
        },
        HirPat::Tuple { prefix, suffix, .. } | HirPat::Array { prefix, suffix, .. } => {
            prefix.iter().chain(suffix).copied().collect()
        },
        HirPat::Variant { args, .. } | HirPat::ImplicitVariant { args, .. } => {
            args.iter().map(|a| a.pattern).collect()
        },
        HirPat::Struct { fields, .. } => fields.iter().filter_map(|f| f.pattern).collect(),
        HirPat::Or { alternatives, .. } => alternatives.clone(),
        _ => Vec::new(),
    };
    for child in children {
        collect_pat_borrows(pats, child, out);
    }
}

impl HirBody {
    /// `id`, or the `Return` under it when `id` is a `throw`. For code that
    /// matches `HirExpr::Return` without walking through `Sugar`.
    pub fn peel_throw(&self, id: HirExprId) -> HirExprId {
        match self.exprs[id] {
            HirExpr::Sugar {
                kind: SugarKind::Throw,
                inner,
                ..
            } => inner,
            _ => id,
        }
    }

    /// How a match with these arms holds its scrutinee: `None` when no arm
    /// borrows from it (value mode), `Some(mutating)` when one does (place
    /// mode), mutable iff any borrow is `&mutating`.
    pub fn arms_borrow_mode(&self, arms: &[HirMatchArm]) -> Option<bool> {
        arms.iter()
            .flat_map(|arm| pat_borrows(&self.pats, arm.pattern))
            .map(|b| b.mutating)
            .max()
    }
}

/// A single arm in a match expression.
#[derive(Clone, Debug, Hash)]
pub struct HirMatchArm {
    pub pattern: HirPatId,
    pub guard: Option<HirExprId>,
    pub body: HirExprId,
}

/// A parameter in a closure expression.
///
/// Destructured closure params (`{ (a, b) in … }`) are desugared in hir-lower
/// into a synthetic `local` plus a prepended `match` statement. The original
/// pattern is still recorded in `pattern` so analyzers can validate it
/// without re-reading the AST.
#[derive(Clone, Debug, Hash)]
pub struct HirClosureParam {
    pub local: LocalId,
    pub ty: Option<HirTy>,
    /// Present for destructured params (tuple/struct). `None` for simple
    /// bindings and wildcards (the `local` already captures those).
    pub pattern: Option<HirPatId>,
    /// `true` when the param was written `mutating` (by-reference). Inference
    /// may additionally treat a param as `MutBorrow` based on the expected
    /// type even when this is `false`.
    pub is_mut: bool,
}

/// A single argument in an enum/variant pattern.
#[derive(Clone, Debug, Hash)]
pub struct HirPatArg {
    pub label: Option<String>,
    pub pattern: HirPatId,
}

/// A single field in a struct pattern.
#[derive(Clone, Debug, Hash)]
pub struct HirStructPatField {
    pub field_name: HirName,
    pub pattern: Option<HirPatId>,
}

// ===== Operator desugaring tables =====
//
// Each entry maps an operator to its `@builtin` protocol and method tags.
// The protocol entity is resolved from the DefMap during HIR lowering.
// Adding a new operator = one table entry, no new HIR variants needed.

/// (operator, protocol, method). The method's spelling and its argument
/// label are read off the tagged requirement itself, never written here.
pub const BINARY_OP_PROTOCOLS: &[(BinaryOp, Builtin, Builtin)] = &[
    (
        BinaryOp::Add,
        Builtin::AddOperatorProtocol,
        Builtin::AddOperatorMethod,
    ),
    (
        BinaryOp::Sub,
        Builtin::SubtractOperatorProtocol,
        Builtin::SubtractOperatorMethod,
    ),
    (
        BinaryOp::Mul,
        Builtin::MultiplyOperatorProtocol,
        Builtin::MultiplyOperatorMethod,
    ),
    (
        BinaryOp::Div,
        Builtin::DivideOperatorProtocol,
        Builtin::DivideOperatorMethod,
    ),
    (
        BinaryOp::Rem,
        Builtin::RemainderOperatorProtocol,
        Builtin::RemainderOperatorMethod,
    ),
    (
        BinaryOp::Eq,
        Builtin::EqualsOperatorProtocol,
        Builtin::EqualsOperatorMethod,
    ),
    (
        BinaryOp::Ne,
        Builtin::NotEqualsOperatorProtocol,
        Builtin::NotEqualsOperatorMethod,
    ),
    (
        BinaryOp::Lt,
        Builtin::LessThanOperatorProtocol,
        Builtin::LessThanOperatorMethod,
    ),
    (
        BinaryOp::Gt,
        Builtin::GreaterThanOperatorProtocol,
        Builtin::GreaterThanOperatorMethod,
    ),
    (
        BinaryOp::Le,
        Builtin::LessOrEqualOperatorProtocol,
        Builtin::LessOrEqualOperatorMethod,
    ),
    (
        BinaryOp::Ge,
        Builtin::GreaterOrEqualOperatorProtocol,
        Builtin::GreaterOrEqualOperatorMethod,
    ),
    (
        BinaryOp::BitAnd,
        Builtin::BitwiseAndOperatorProtocol,
        Builtin::BitwiseAndOperatorMethod,
    ),
    (
        BinaryOp::BitOr,
        Builtin::BitwiseOrOperatorProtocol,
        Builtin::BitwiseOrOperatorMethod,
    ),
    (
        BinaryOp::BitXor,
        Builtin::BitwiseXorOperatorProtocol,
        Builtin::BitwiseXorOperatorMethod,
    ),
    (
        BinaryOp::Shl,
        Builtin::ShiftLeftOperatorProtocol,
        Builtin::ShiftLeftOperatorMethod,
    ),
    (
        BinaryOp::Shr,
        Builtin::ShiftRightOperatorProtocol,
        Builtin::ShiftRightOperatorMethod,
    ),
    (
        BinaryOp::RangeInclusive,
        Builtin::InclusiveRangeOperatorProtocol,
        Builtin::InclusiveRangeOperatorMethod,
    ),
    (
        BinaryOp::RangeExclusive,
        Builtin::ExclusiveRangeOperatorProtocol,
        Builtin::ExclusiveRangeOperatorMethod,
    ),
];

/// Short-circuit operators: right operand is wrapped in a closure.
/// `logicalAnd(other:)` and `logicalOr(other:)` are single-name params (no label).
/// `coalesce(default:)` is also single-name (no label).
pub const SHORT_CIRCUIT_OP_PROTOCOLS: &[(BinaryOp, Builtin, Builtin)] = &[
    (
        BinaryOp::And,
        Builtin::LogicalAndOperatorProtocol,
        Builtin::LogicalAndOperatorMethod,
    ),
    (
        BinaryOp::Or,
        Builtin::LogicalOrOperatorProtocol,
        Builtin::LogicalOrOperatorMethod,
    ),
    (
        BinaryOp::Coalesce,
        Builtin::CoalesceOperatorProtocol,
        Builtin::CoalesceOperatorMethod,
    ),
];

/// (operator, protocol_builtin, method_builtin, method_name)
pub const UNARY_OP_PROTOCOLS: &[(UnaryOp, Builtin, Builtin)] = &[
    (
        UnaryOp::Neg,
        Builtin::NegateOperatorProtocol,
        Builtin::NegateOperatorMethod,
    ),
    (
        UnaryOp::BitNot,
        Builtin::BitwiseNotOperatorProtocol,
        Builtin::BitwiseNotOperatorMethod,
    ),
    (
        UnaryOp::LogicalNot,
        Builtin::LogicalNotOperatorProtocol,
        Builtin::LogicalNotOperatorMethod,
    ),
    (
        UnaryOp::RangeUpTo,
        Builtin::RangeUpToOperatorProtocol,
        Builtin::RangeUpToOperatorMethod,
    ),
    (
        UnaryOp::RangeThrough,
        Builtin::RangeThroughOperatorProtocol,
        Builtin::RangeThroughOperatorMethod,
    ),
];

/// (operator, protocol_builtin, method_builtin, method_name)
pub const POSTFIX_OP_PROTOCOLS: &[(PostfixOp, Builtin, Builtin)] = &[
    (
        PostfixOp::RangeFrom,
        Builtin::RangeFromOperatorProtocol,
        Builtin::RangeFromOperatorMethod,
    ),
    (
        PostfixOp::Unwrap,
        Builtin::ForceUnwrapOperatorProtocol,
        Builtin::ForceUnwrapOperatorMethod,
    ),
];

/// (operator, protocol_builtin, method_builtin, method_name, arg_label)
///
/// Most compound assign methods use single-name params (no label).
/// Only shift-assign ops have a `"by"` label.
pub const COMPOUND_ASSIGN_PROTOCOLS: &[(CompoundAssignOp, Builtin, Builtin)] = &[
    (
        CompoundAssignOp::AddAssign,
        Builtin::AddAssignProtocol,
        Builtin::AddAssignMethod,
    ),
    (
        CompoundAssignOp::SubAssign,
        Builtin::SubtractAssignProtocol,
        Builtin::SubtractAssignMethod,
    ),
    (
        CompoundAssignOp::MulAssign,
        Builtin::MultiplyAssignProtocol,
        Builtin::MultiplyAssignMethod,
    ),
    (
        CompoundAssignOp::DivAssign,
        Builtin::DivideAssignProtocol,
        Builtin::DivideAssignMethod,
    ),
    (
        CompoundAssignOp::RemAssign,
        Builtin::RemainderAssignProtocol,
        Builtin::RemainderAssignMethod,
    ),
    (
        CompoundAssignOp::BitAndAssign,
        Builtin::BitwiseAndAssignProtocol,
        Builtin::BitwiseAndAssignMethod,
    ),
    (
        CompoundAssignOp::BitOrAssign,
        Builtin::BitwiseOrAssignProtocol,
        Builtin::BitwiseOrAssignMethod,
    ),
    (
        CompoundAssignOp::BitXorAssign,
        Builtin::BitwiseXorAssignProtocol,
        Builtin::BitwiseXorAssignMethod,
    ),
    (
        CompoundAssignOp::ShlAssign,
        Builtin::ShiftLeftAssignProtocol,
        Builtin::ShiftLeftAssignMethod,
    ),
    (
        CompoundAssignOp::ShrAssign,
        Builtin::ShiftRightAssignProtocol,
        Builtin::ShiftRightAssignMethod,
    ),
];

/// What an operator desugars to: a call to `method` (an `@builtin`-tagged
/// requirement of `protocol`). Its name and argument label are the
/// requirement's own.
#[derive(Copy, Clone, Debug)]
pub struct OperatorRequirement {
    pub protocol: Builtin,
    pub method: Builtin,
}

fn find_op<O: PartialEq>(table: &[(O, Builtin, Builtin)], op: &O) -> Option<OperatorRequirement> {
    table
        .iter()
        .find(|(o, ..)| o == op)
        .map(|&(_, protocol, method)| OperatorRequirement { protocol, method })
}

/// Look up the protocol for a binary operator.
pub fn lookup_binary_op(op: &BinaryOp) -> Option<OperatorRequirement> {
    find_op(BINARY_OP_PROTOCOLS, op)
}

/// Look up the protocol for a short-circuit binary operator.
pub fn lookup_short_circuit_op(op: &BinaryOp) -> Option<OperatorRequirement> {
    find_op(SHORT_CIRCUIT_OP_PROTOCOLS, op)
}

/// Look up the protocol for a unary operator.
pub fn lookup_unary_op(op: &UnaryOp) -> Option<OperatorRequirement> {
    find_op(UNARY_OP_PROTOCOLS, op)
}

/// Look up the protocol for a postfix operator.
pub fn lookup_postfix_op(op: &PostfixOp) -> Option<OperatorRequirement> {
    find_op(POSTFIX_OP_PROTOCOLS, op)
}

/// Look up the protocol for a compound assignment operator.
pub fn lookup_compound_assign_op(op: &CompoundAssignOp) -> Option<OperatorRequirement> {
    find_op(COMPOUND_ASSIGN_PROTOCOLS, op)
}

// ===== Loop-label resolution =====

/// Does a `break`/`continue` carrying `use_label` resolve to the loop labeled
/// `loop_label`?
///
/// This is the single source of truth for Kestrel's one label rule, mirrored by
/// `kestrel-mir-lower`'s `find_loop` and by `kestrel-analyze`'s control-flow
/// walk: an **unlabeled** `break` claims the nearest enclosing loop; a
/// **labeled** `break` claims the nearest loop whose label matches exactly — so
/// an inner loop reusing the same label shadows the outer one.
///
/// Callers apply it to a loop stack, innermost-first, and take the first hit.
pub fn label_selects_loop(use_label: Option<&str>, loop_label: Option<&str>) -> bool {
    match use_label {
        None => true,
        Some(l) => loop_label == Some(l),
    }
}

// ===== Tests =====

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_ast::arena::Arena;

    #[test]
    fn arena_alloc_hir_expr() {
        let mut exprs: Arena<HirExpr> = Arena::new();
        let span = Span::synthetic(0);

        let lit = exprs.alloc(HirExpr::Literal {
            value: HirLiteral::Integer(42),
            span: span.clone(),
        });
        let ret = exprs.alloc(HirExpr::Return {
            value: Some(lit),
            span: span.clone(),
        });

        // Verify we can index back into the arena
        assert!(matches!(
            &exprs[lit],
            HirExpr::Literal {
                value: HirLiteral::Integer(42),
                ..
            }
        ));
        assert!(matches!(
            &exprs[ret],
            HirExpr::Return { value: Some(_), .. }
        ));
        assert_eq!(exprs.len(), 2);
    }

    #[test]
    fn arena_alloc_hir_pat() {
        let mut pats: Arena<HirPat> = Arena::new();
        let span = Span::synthetic(0);

        let w = pats.alloc(HirPat::Wildcard { span: span.clone() });
        let err = pats.alloc(HirPat::Error { span });

        assert!(matches!(&pats[w], HirPat::Wildcard { .. }));
        assert!(matches!(&pats[err], HirPat::Error { .. }));
    }

    #[test]
    fn label_selects_loop_rules() {
        // (use_label, loop_label, expected)
        let cases: &[(Option<&str>, Option<&str>, bool)] = &[
            // Unlabeled break claims the nearest enclosing loop, labeled or not.
            (None, None, true),
            (None, Some("outer"), true),
            // Labeled break claims only an exactly-matching label.
            (Some("outer"), Some("outer"), true),
            (Some("outer"), Some("inner"), false),
            (Some("outer"), None, false),
        ];
        for &(use_label, loop_label, expected) in cases {
            assert_eq!(
                label_selects_loop(use_label, loop_label),
                expected,
                "label_selects_loop({use_label:?}, {loop_label:?})"
            );
        }
    }

    #[test]
    fn binary_op_table_coverage() {
        // Every BinaryOp should be in either BINARY_OP_PROTOCOLS or SHORT_CIRCUIT_OP_PROTOCOLS
        let all_ops = [
            BinaryOp::Add,
            BinaryOp::Sub,
            BinaryOp::Mul,
            BinaryOp::Div,
            BinaryOp::Rem,
            BinaryOp::BitAnd,
            BinaryOp::BitOr,
            BinaryOp::BitXor,
            BinaryOp::Shl,
            BinaryOp::Shr,
            BinaryOp::Eq,
            BinaryOp::Ne,
            BinaryOp::Lt,
            BinaryOp::Gt,
            BinaryOp::Le,
            BinaryOp::Ge,
            BinaryOp::And,
            BinaryOp::Or,
            BinaryOp::Coalesce,
            BinaryOp::RangeInclusive,
            BinaryOp::RangeExclusive,
            // BinaryOp::Pipe is intentionally absent: it is rewritten into a
            // call by HIR lowering, not desugared to a protocol.
        ];

        for op in &all_ops {
            let found = lookup_binary_op(op).is_some() || lookup_short_circuit_op(op).is_some();
            assert!(found, "BinaryOp::{op:?} has no protocol mapping");
        }
    }

    #[test]
    fn unary_op_table_coverage() {
        // Neg, BitNot, LogicalNot should all have mappings.
        // Pos (+x) is a no-op and intentionally omitted.
        assert!(lookup_unary_op(&UnaryOp::Neg).is_some());
        assert!(lookup_unary_op(&UnaryOp::BitNot).is_some());
        assert!(lookup_unary_op(&UnaryOp::LogicalNot).is_some());
        assert!(lookup_unary_op(&UnaryOp::Pos).is_none()); // intentionally no protocol
    }

    #[test]
    fn compound_assign_table_coverage() {
        let all_ops = [
            CompoundAssignOp::AddAssign,
            CompoundAssignOp::SubAssign,
            CompoundAssignOp::MulAssign,
            CompoundAssignOp::DivAssign,
            CompoundAssignOp::RemAssign,
            CompoundAssignOp::BitAndAssign,
            CompoundAssignOp::BitOrAssign,
            CompoundAssignOp::BitXorAssign,
            CompoundAssignOp::ShlAssign,
            CompoundAssignOp::ShrAssign,
        ];

        for op in &all_ops {
            assert!(
                lookup_compound_assign_op(op).is_some(),
                "CompoundAssignOp::{op:?} has no protocol mapping"
            );
        }
    }

    #[test]
    fn hir_literal_equality() {
        assert_eq!(HirLiteral::Integer(42), HirLiteral::Integer(42));
        assert_ne!(HirLiteral::Integer(1), HirLiteral::Integer(2));
        assert_eq!(HirLiteral::Bool(true), HirLiteral::Bool(true));
        assert_eq!(HirLiteral::Null, HirLiteral::Null);
        assert_eq!(
            HirLiteral::String {
                value: "hello".into(),
                escape_errors: vec![]
            },
            HirLiteral::String {
                value: "hello".into(),
                escape_errors: vec![]
            }
        );
    }
}
