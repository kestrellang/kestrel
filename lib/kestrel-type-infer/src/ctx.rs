//! Inference context: solver state, TyVar allocation, and constraint emission.
//!
//! `InferCtx` holds all mutable state for type inference of a single body.
//! It owns the type variable table, pending constraints, and result tables.

use crate::collections::{HashMap, HashSet};

use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::Builtin;
use kestrel_hir::body::HirExprId;
use kestrel_hir::res::LocalId;
use kestrel_span::Span;

use kestrel_hir::ty::HirTy;

use crate::constraint::{CallArg, Constraint, Reason};
use crate::error::InferError;
use crate::resolve::TypeResolver;
use crate::ty::{LiteralKind, TyKind, TySlot, TyVar};
use kestrel_ast_builder::NodeKind;

/// One level of an in-progress `Indirection` peel, accumulated during solving.
/// `target_tv` is resolved to a concrete `ResolvedTy` in `build_result` to
/// form the final `crate::result::IndirectionPeel`.
pub(crate) struct PendingPeel {
    pub read_method: kestrel_hecs::Entity,
    pub mut_method: Option<kestrel_hecs::Entity>,
    pub target_tv: TyVar,
}

/// Which *projection* a cached `where_clause_assoc_subs` TyVar stands for.
///
/// The base is a `TyVar`, not a `WhereSubject`: this table is a memo over the
/// *inference* world, six of its seven readers hold a TyVar and no subject, and
/// `lower_subject` is not invertible — by the time a reader asks, the base may
/// have unified with a concrete type no `WhereSubject` names.
///
/// The base is stored **raw** — never `resolve()`d at push. A direct equality (`V = X`)
/// writes `TySlot::Redirect` straight into a param slot and ordinary
/// unification redirects constantly, so a canonical snapshot taken at push goes
/// stale and yields a false *miss* (the over-rejection failure mode). Both
/// sides are resolved at lookup instead; union-find is monotone, so
/// resolve-at-lookup only ever becomes *more* permissive as inference proceeds.
/// Same convention as `witness_protocol_args`.
#[derive(Clone, Copy, Debug)]
struct AssocSubKey {
    /// `None` only for a genuinely baseless binding — a direct equality on a
    /// TypeAlias entity (`where Item = Int64`), which names no receiver.
    base: Option<TyVar>,
    assoc: Entity,
}

/// What a *strict* `(resolved base, assoc)` key answers at a read site,
/// relative to the base-blind answer. Detection only — see
/// [`InferCtx::audit_assoc_sub`].
#[derive(Clone, Copy, PartialEq, Eq)]
enum SubVerdict {
    /// The memo has no entry for this assoc at all; strict and blind agree.
    None_,
    /// Strict and blind pick the same TyVar.
    Match,
    /// Strict picks a *different* TyVar than blind — a live receiver confusion.
    Mismatch,
    /// Blind found an entry; strict finds none (no entry shares the base).
    Miss,
    /// Baseless query with >1 candidate: strict would bail to the general path.
    Ambiguous,
}

impl SubVerdict {
    fn tag(self) -> &'static str {
        match self {
            SubVerdict::None_ => "NONE",
            SubVerdict::Match => "MATCH",
            SubVerdict::Mismatch => "MISMATCH",
            SubVerdict::Miss => "MISS",
            SubVerdict::Ambiguous => "AMBIGUOUS",
        }
    }
}

/// Mutable state for type inference of a single function/init/getter body.
pub struct InferCtx<'a> {
    /// Type resolver for querying the world (members, conformances, builtins).
    pub(crate) resolver: &'a dyn TypeResolver,

    /// Direct ECS access for reading entity structure (TypeParams, Callable, etc.)
    pub(crate) query_ctx: &'a QueryContext<'a>,

    /// All type variables. Index = TyVar(n).
    pub(crate) types: Vec<TySlot>,

    /// Pending constraints to solve.
    pub(crate) constraints: Vec<Constraint>,

    /// Accumulated errors (each produces an Error TyVar).
    pub(crate) errors: Vec<InferError>,

    /// Error description strings, computed at report-time before any
    /// cascade-suppression poisoning alters the referenced TyVars.
    /// Parallel to `errors`.
    pub(crate) error_details: Vec<String>,

    /// Parallel to `errors`: did the error mention an already-failed
    /// (`Error`) type when it was reported? Taken at report time, because
    /// the solver poisons an error's own types right after reporting it.
    /// `obligations::finish_body` drops these cascades (bidi §10) when the
    /// body has a root-cause error.
    pub(crate) error_is_cascade: Vec<bool>,

    /// HirExprIds that have had a Coerce-derived error reported. Used to
    /// suppress duplicate errors on subsequent args of the same call (e.g.
    /// `Point(x: "a", y: "b")` — emit once, not per field).
    pub(crate) errored_coerce_exprs: HashSet<HirExprId>,

    /// HirExprIds used as `match` scrutinees. A scrutinee is a VALUE context
    /// (stage-1 transparent place): a ref-returning call here binds its
    /// result var to the POINTEE (decay) in `bind_call_result`, so patterns
    /// never see a ref. Patterns stay wired directly to the scrutinee var.
    pub(crate) scrutinee_exprs: HashSet<HirExprId>,

    /// Reads in a context that needs a mutable place: a scrutinee whose arms
    /// write through a `&mutating` binder, or a value returned as
    /// `&mutating T`. A place member read there goes through its `mutating
    /// ref` and is typed `&mutating T` (`Optional[&mutating T]` failable).
    pub(crate) mutating_place_reads: HashSet<HirExprId>,

    /// HirExprIds that are a `Call`'s direct callee. A direct callee Def
    /// legitimately carries `TyKind::Function { ret: Ref }` — exempted from
    /// the E491 function-as-value check in `validate_ref_placement`.
    pub(crate) direct_callee_exprs: HashSet<HirExprId>,

    /// For a direct call of a named function, the parameter slot each
    /// argument fills, in argument order. Skipping a defaulted parameter
    /// shifts later arguments past it, so the solver's `Function` arm reads
    /// this instead of pairing arguments with parameters by position.
    pub(crate) call_arg_slots: HashMap<HirExprId, Vec<usize>>,

    /// Call expressions whose callee NAMES a type (`T(...)`, `Self(...)`,
    /// `B.Item(...)`) rather than holding a value. The callee's type can't
    /// tell them apart — `T` and a `t: T` are both `Param` — so `solve_call`
    /// reads this to dispatch an init versus an instance subscript.
    pub(crate) type_callee_calls: HashSet<HirExprId>,

    /// HirExprIds that initialize a `let`/`var` binding. Bindings are VALUE
    /// contexts (decay): a ref-returning call here binds its result to the
    /// POINTEE in `bind_call_result` — order-independently (the binding's
    /// Coerce may unify local ≡ result before the member resolves, which
    /// would defeat the coerce-side decay arm).
    pub(crate) binding_init_exprs: HashSet<HirExprId>,

    /// The `binding_init_exprs` whose binding has a type annotation: its type
    /// flows into the initializer (a generic return infers from it), so a
    /// not-yet-known return never waits on the deferred decay.
    pub(crate) annotated_init_exprs: HashSet<HirExprId>,

    /// HirExprIds that are an `Assign`'s TARGET. A `&mutating T`-returning
    /// target (`arr.mutableAt(index: i) = v`) types as the POINTEE so the
    /// value's Coerce just works — order-independently (the value side may
    /// literal-link the target var before the member resolves). Place-ness
    /// for the analyzer and MIR comes from the resolved callee's
    /// `CallableRefReturn`, not from this expression's recorded type.
    pub(crate) assign_target_exprs: HashSet<HirExprId>,

    /// The VALUE exprs of assignments whose target is a call / member
    /// access (`d(k) = v`), so `solve_assign_target` can tell a lent
    /// failable place (never assignable: the analyzer reports E214) from an
    /// `Optional[&T]` local being rebound.
    pub(crate) place_assign_values: HashSet<HirExprId>,

    /// HirExprIds in ALWAYS-DECAY value positions: `if`/`match` ARM VALUES
    /// (refs cannot cross merges) and array/tuple/dict LITERAL ELEMENTS
    /// (aggregates own their elements). A ref-returning call here binds its
    /// result to the POINTEE in `bind_call_result`, so the arm-merge /
    /// element `Equal`s only ever see owned types — order-independently,
    /// like the other value-context sets. The constraints stay `Equal`, so
    /// bidirectional back-flow (annotation → arms/elements, literal
    /// defaulting, ExpressibleByArrayLiteral targeting) is untouched.
    pub(crate) always_decay_exprs: HashSet<HirExprId>,

    /// HirExprIds that are a call's ARGUMENT. Params never carry ref types
    /// (E480), so an argument's value type is the POINTEE: a ref-returning
    /// call here binds its result to the pointee in `bind_call_result`,
    /// before a generic param (`m(s(i))`, `I` of the outer subscript) can
    /// adopt the pending ref wholesale. The place itself still reaches MIR
    /// through `ref_return_calls`.
    pub(crate) call_arg_exprs: HashSet<HirExprId>,

    /// Check-mode leaves whose type comes from their OWN pending constraint
    /// (a call, method call or operator — bidi §2.1 synth). While
    /// `synth_gate` is up, a Coerce from such a leaf waits for that type
    /// instead of unifying it with the target first, so `n * 2` in a
    /// `-> Int64 throws E` tail synthesizes `Int64` and then promotes to
    /// `.Ok` (the "3-i" bug). The gate drops at the stall-breaker, so a call
    /// whose type only the target can give (`none()`) still unifies.
    pub(crate) synth_pending_exprs: HashSet<HirExprId>,
    pub(crate) synth_gate: bool,
    /// While up, a borrowed argument whose own type is still pending (a
    /// method call's result) waits for it before coercing, so it can peel
    /// through `Indirection` instead of being pinned to the param's type.
    /// Drops after the first flush, before literal defaults, so a pending
    /// argument only the param can type (`x.f(1 << 26)`) still unifies with
    /// it ahead of defaulting.
    pub(crate) view_peel_gate: bool,
    /// While up, a borrowed argument whose type is still open is not linked
    /// to an equally open param type (`show(sl)` with `let sl = xs(0..<2)`
    /// still deferred): the argument may yet turn out to be a ref, which
    /// passes its pointee. Drops after the defaults, so an argument only the
    /// param can type (`show(.none)`) still unifies with it.
    pub(crate) view_link_gate: bool,
    /// The receiver a member lookup started on, for one that peeled through
    /// `Indirection`: a miss reports the type the user wrote (`String`), not
    /// the pointee the lookup ended on (`StringSlice`).
    pub(crate) peel_receivers: HashMap<HirExprId, TyVar>,
    /// Values assigned to a `var` local (`a = s.trimmedStart()`). When the
    /// local holds a shared ref, the assignment REBINDS it to the new ref:
    /// writing through a `&` is never legal, so nothing else can be meant.
    pub(crate) rebind_values: HashSet<HirExprId>,
    /// Array / dictionary literal elements: a slice element decays to its
    /// pointee (a collection's element must be Static, which a ref never
    /// is), so the error is the clearer "it is unsized" one.
    pub(crate) collection_elements: HashSet<HirExprId>,
    /// Tail leaves of optional-chain arms. Their pending coerce waits for
    /// the leaf's own type even after `synth_gate` drops: unifying first
    /// would assume flattening, a silent miscompile when the tail is not an
    /// `Optional` (optional-chaining design, Q4).
    pub(crate) optional_chain_leaves: HashSet<HirExprId>,

    /// Each `?.` bind's mode, decided after solving
    /// (`optional_chain::decide_chain_modes`). Surfaced on
    /// `TypedBody.chain_modes`.
    pub(crate) chain_modes: HashMap<HirExprId, crate::result::ChainMode>,

    /// Nesting depth of string-interpolation desugarings being generated;
    /// their accumulator calls are exempt from the known-receiver rule.
    pub(crate) interpolation_depth: u32,
    /// Nesting depth of `solver::try_solve`. Constraints the walker emits
    /// (depth 0) are decided on the spot (bidi P5); constraints the solver
    /// emits while deciding another one — an overload candidate's parameter
    /// equalities, say — stay queued, since that decision may still back out.
    pub(crate) solving_depth: u32,
    /// Span of the member or call constraint being solved. Types formed by
    /// instantiating the callee's signature report their well-formedness
    /// here (the user's `.collect()`), not at the signature in std.
    pub(crate) formation_site: Option<Span>,
    /// Off while the body's assumptions Γ (params, where clauses) are being
    /// set up: those constraints are interdependent and settle as one batch.
    /// On once the walker starts (bidi P5).
    pub(crate) eager: bool,

    /// HirExprIds of `HirExpr::ProtocolCall` nodes that sit inside a
    /// `HirExpr::Sugar` wrapper (the desugaring's primary call). When the
    /// `ProtocolCall` arm of `gen_expr` sees its own `id` in this set, it
    /// emits a poison-on-failure `Conforms` so a non-conforming receiver
    /// stops the cascade by poisoning downstream Member/ImplicitMember
    /// errors inside the desugared subtree. Populated by Sugar's per-kind
    /// gen helpers before they recurse into `inner`.
    pub(crate) poison_protocol_call_recv_on_failure: HashSet<HirExprId>,

    /// Compound-assign ProtocolCalls whose receiver is a member place
    /// (`d(k) += 1`, `b.head += 1`): their receiver Conforms uses
    /// [`ConformsOrigin::CompoundPlace`](crate::constraint::ConformsOrigin).
    pub(crate) compound_place_calls: HashSet<HirExprId>,

    /// The `Iterable.iter()` ProtocolCall of each `for` loop. Its `gen_expr`
    /// arm emits `Constraint::ForLoopIterator` instead of a plain protocol
    /// call, which picks "the iterable is the iterator" vs `iter()` once the
    /// iterable's type is known. Populated by `mark_sugar_primary`.
    pub(crate) for_loop_iter_calls: HashSet<HirExprId>,

    /// The `for_loop_iter_calls` whose iterable is itself an `Iterator`.
    /// Surfaced on `TypedBody.direct_iterators`.
    pub(crate) direct_iterators: HashSet<HirExprId>,

    /// Calls `f(x)` dispatched through a calling protocol, with the tagged
    /// requirement called. Surfaced on `TypedBody.callable_calls`.
    pub(crate) callable_calls: HashMap<HirExprId, Entity>,

    /// Arguments of a calling-protocol call that fill a `&T` / `&mutating T`
    /// `Args` slot by borrowing their place (`true` = mutably). Surfaced on
    /// `TypedBody.callable_ref_args`.
    pub(crate) callable_ref_args: HashMap<HirExprId, bool>,
    /// Values coerced to a `&T` type. Surfaced on
    /// `TypedBody.ref_slot_values`.
    pub(crate) ref_slot_values: HashSet<HirExprId>,

    /// Reference arguments of a calling-protocol call that fill a `&T` /
    /// `&mutating T` `Args` slot as is. Surfaced on
    /// `TypedBody.callable_ref_passthrough`.
    pub(crate) callable_ref_passthrough: HashSet<HirExprId>,

    /// Place reads typed `&mutating T` (see `mutating_place_reads`).
    /// Surfaced on `TypedBody.mutating_lends`.
    pub(crate) mutating_lends: HashSet<HirExprId>,

    /// Expressions whose `Optional[&T]` value decays to `Optional[T]`: bound
    /// initializers and operator receivers. Surfaced on `TypedBody.optional_ref_decays`.
    pub(crate) optional_ref_decays: HashSet<HirExprId>,

    /// Every resolved call's instantiated return var (`bind_call_result`).
    /// Those that resolve to a ref surface as `TypedBody.ref_return_calls`.
    pub(crate) call_return_tvs: HashMap<HirExprId, TyVar>,

    /// Member-access exprs that came from a desugared `ProtocolCall`
    /// (operators, for-in, try). The lazy `Indirection` peel in `solve_member`
    /// is SKIPPED for these — operators/conformances forward via explicit
    /// `extend`, never through the member peel (the receiver-only rule, R7).
    /// Populated by the `ProtocolCall` arm of `generate.rs`.
    pub(crate) protocol_dispatch_members: HashSet<HirExprId>,

    /// Subset of `protocol_dispatch_members`: exprs desugared from OPERATORS
    /// (HIR `ProtocolCall.from_operator`). These members follow the
    /// `Output = Self`-by-convention operator protocols, which licenses the
    /// solver's literal passes (receiver-from-result inference, operator
    /// shape projection) — for-in/try sugar must NOT get that reasoning.
    /// Maps the expr to its operator protocol (`Addable`, `Equal`, …), which
    /// Rule L checks the right operand against.
    pub(crate) operator_members: HashMap<HirExprId, Entity>,
    /// Operator call → its receiver (left operand) expression.
    pub(crate) operator_receivers: HashMap<HirExprId, HirExprId>,
    /// Receivers of instance method calls (`xs.first().map(f)`): a lent
    /// `Optional[&T]` there decays to `Optional[T]` (`optional_ref_decay_site`).
    pub(crate) method_receiver_exprs: HashSet<HirExprId>,

    /// Protocol calls that name their requirement (HIR
    /// `ProtocolCall.requirement`): the member IS that entity, so on a
    /// concrete receiver `solve_member` resolves it directly instead of
    /// looking the name up among the receiver's members (which could type
    /// `V + 1.5` against an unrelated `add(Float64)` while codegen calls the
    /// `Addable[V]` witness).
    pub(crate) protocol_call_requirements: HashMap<HirExprId, Entity>,

    // === Results (populated during solving) ===
    /// Resolved entity for MethodCall/Field expressions.
    pub(crate) resolutions: HashMap<HirExprId, Entity>,

    /// `Indirection`-peel plan per member-access expr (outer→inner chain).
    /// Accumulated by the peel arm in `solve_member`; `build_result` resolves
    /// each `target_tv` and copies the chain to `TypedBody.indirection_peels`.
    pub(crate) indirection_peels: HashMap<HirExprId, Vec<PendingPeel>>,

    /// Arguments bound to a borrowed param (`false`) or a mutably borrowed
    /// one (`true`). Only these may peel through `Indirection`
    /// (`solve_coerce`); a `consuming` argument never does.
    pub(crate) view_args: HashMap<HirExprId, bool>,

    /// Borrowed arguments converted by `DecaysFrom` (`see(x: String)` given a
    /// slice): the call copies a view it could have borrowed, so a lint
    /// suggests taking `&View` instead.
    pub(crate) borrowed_decay_args: HashSet<HirExprId>,

    /// While up, a ref whose pointee is still open waits before coercing
    /// into a `DecaysFrom` target, so the view isn't pinned to the owned
    /// type. Dropped once every default has run.
    pub(crate) decay_wait_gate: bool,

    /// `Indirection`-peel chain per ARGUMENT expr (`takes(xs)` with
    /// `takes(xs: &Slice[T])` and `xs: Array[T]`). Kept apart from
    /// `indirection_peels`, which an argument that is itself a peeled member
    /// access (`takes(box.items)`) also uses.
    pub(crate) arg_indirection_peels: HashMap<HirExprId, Vec<PendingPeel>>,

    /// MethodCall exprs where the resolution went through a field access.
    /// Maps expr → field entity. MIR lowering must interpose a field
    /// projection before the call (the resolution points to the subscript/
    /// method on the field's type, not the receiver's type).
    pub(crate) field_subscripts: HashMap<HirExprId, Entity>,

    /// Promotion info for Coerce sites that needed wrapping.
    pub(crate) promotions: HashMap<HirExprId, PromotionInfo>,

    /// Inferred type arguments for generic calls.
    pub(crate) type_args: HashMap<HirExprId, Vec<TyVar>>,

    /// Span of the call/ref expression for each `type_args` entry.
    /// Used by the phase-4 unresolved-type-param diagnostic so we can
    /// point at the right call site without threading HirBody through
    /// the solver.
    pub(crate) type_arg_spans: HashMap<HirExprId, Span>,
    /// For a recorded type-arg list whose slots aren't the callee's own
    /// `TypeParams` (a member reached through a protocol extension leads
    /// with the protocol's params), the param each slot stands for, `None`
    /// where it has no name. Read by `report_unresolved_type_params`.
    pub(crate) type_arg_params: HashMap<HirExprId, Vec<Option<Entity>>>,

    /// Source span of each collection-literal TyVar (array / dictionary), so
    /// the type it defaults to (`Array[?E]`) is well-formedness-checked at
    /// the literal, like an annotation.
    pub(crate) literal_spans: HashMap<TyVar, Span>,

    /// Type-arg vars created for collection-literal defaults (`?E` in
    /// `Array[?E]`); see `report_unsolved`.
    pub(crate) literal_default_args: Vec<TyVar>,

    // === Bookkeeping ===
    /// Type assigned to each HirExpr during constraint generation.
    pub(crate) expr_types: HashMap<HirExprId, TyVar>,

    /// Type assigned to each Local during constraint generation.
    pub(crate) local_types: HashMap<LocalId, TyVar>,

    /// The function's declared return type TyVar.
    pub(crate) return_ty: TyVar,
    /// Span of the declared return type, when there is one — the
    /// `Reason::Return` of checks against `return_ty`.
    pub(crate) return_ty_span: Option<Span>,

    /// Entity being inferred (function/init/getter).
    pub(crate) owner: Entity,
    pub(crate) root: Entity,

    /// Where clause associated type substitutions (e.g., Output_entity → Item_tv
    /// from `Item.Output = Item`). Used by lower_hir_ty_sub to substitute
    /// associated type entities found in protocol member signatures.
    ///
    /// **Private to this module on purpose** (G17 stage 3a). Every reader goes
    /// through [`InferCtx::assoc_sub`], so the `(base, assoc)` comparison rule
    /// lives in exactly one place — [`InferCtx::lookup_assoc_sub`] — and no
    /// reader can re-derive its own. Every reader is base-aware (C3); the last
    /// base-blind one, the cross-protocol `Name` fallback, was deleted by G25.
    where_clause_assoc_subs: Vec<(AssocSubKey, TyVar)>,

    /// Maps type parameter entities to their canonical TyVars.
    /// Ensures all references to the same type param share one TyVar,
    /// even after the TyVar is redirected by a direct equality (`V = X`).
    pub(crate) param_tyvars: HashMap<Entity, TyVar>,

    /// Tracks Def(TypeParameter) expressions that haven't been consumed
    /// by a MethodCall or Call. After constraint generation, remaining
    /// entries are reported as "type parameter used as value" errors.
    pub(crate) type_param_defs: HashMap<HirExprId, Span>,

    /// Flex closure TyVars: 0 explicit params, adapts to any expected arity.
    pub(crate) closure_flex: HashSet<TyVar>,
    /// Implicit-it closure TyVars: 1 param named "it", requires exactly 1-param context.
    pub(crate) closure_it: HashSet<TyVar>,

    /// Kind-flexible function TyVars — *bare* callable values (named `Def`s and
    /// enum-case constructors, built by [`InferCtx::function`]). A bare function
    /// pointer has no environment, so it satisfies every closure kind: in
    /// `unify` and `solve_coerce` the flex side ADOPTS the other side's kind
    /// instead of forcing equality. Modeled as a TyVar set rather than a fifth
    /// `FnTypeKind` variant (plan D1) — a wildcard kind that survives
    /// unification would poison control-flow merge points.
    pub(crate) kind_flex: HashSet<TyVar>,

    /// Accepted CROSS-kind coercions: `expr → (source kind, target kind)`.
    /// Surfaced on `TypedBody.kind_coercions`. NOTE: currently RECORDED but
    /// UNCONSUMED — mir-lower ended up deriving every representation
    /// conversion from the value/slot types directly (bare→owning widens via
    /// the nop-shim `ApplyPartial` path; escaping→normal/consuming reads the
    /// shared first two words). Kept as the audit trail of the solver's
    /// passing-table decisions and as the channel a future conversion that
    /// *cannot* be type-derived would use.
    pub(crate) kind_coercions:
        HashMap<HirExprId, (kestrel_ast::FnTypeKind, kestrel_ast::FnTypeKind)>,

    /// A method call that calls a field's value (`s.callback(x)`): the type
    /// of the value called. Surfaced on `TypedBody.field_callee_types`.
    pub(crate) field_callee_types: HashMap<HirExprId, TyVar>,

    /// Existential conversions accepted at check leaves (`T → any P`,
    /// `B[T] → any[B] P`, `any Q → any P`), keyed by the converted
    /// expression. Surfaced on `TypedBody.existential_conversions`; the
    /// single source MIR lowering reads them from (existentials design §4).
    pub(crate) existential_conversions: HashMap<HirExprId, crate::existential::PendingConversion>,

    /// `is T` patterns, keyed by pattern, with the scrutinee's TyVar there.
    /// Surfaced on `TypedBody.type_tests`.
    pub(crate) type_tests: HashMap<kestrel_hir::body::HirPatId, TyVar>,

    /// Literal and range patterns, keyed by pattern, with the type of the
    /// value they match. Surfaced on `TypedBody.literal_pat_types`.
    pub(crate) literal_pats: HashMap<kestrel_hir::body::HirPatId, TyVar>,
    /// `.Case` patterns with the value they match. Surfaced on
    /// `TypedBody.implicit_variant_types`.
    pub(crate) implicit_variants: HashMap<kestrel_hir::body::HirPatId, TyVar>,

    /// HirExprIds of closure-*literal* expressions, recorded during constraint
    /// generation. `solve_call` uses this to gate the no-annotation `MutBorrow`
    /// convention upgrade to literals only — a named function value's
    /// conventions reflect its real ABI and must not be rewritten.
    pub(crate) closure_literal_exprs: HashSet<HirExprId>,
    /// The kind each closure literal with no expected type is built at, from
    /// a previous pass's capture plan (`InferBody`): a literal that writes a
    /// capture is `mutating` (docs/design/closures.md, Inference). Absent
    /// means `Normal`.
    pub(crate) closure_kind_hints: HashMap<HirExprId, kestrel_ast::FnTypeKind>,
    /// The closure literal each view-typed literal TyVar was generated for,
    /// so a later coercion into an erased closure can retype the literal as
    /// its own owning closure type (`retype_literal_as_closure`).
    pub(crate) closure_literal_tvs: HashMap<TyVar, HirExprId>,
    /// Collection-literal arguments generated as a placeholder and checked
    /// against the param's type later (`gen_call_args_phased`). Their
    /// coercion is what hands them that type, so it never waits.
    pub(crate) postponed_literal_args: HashSet<HirExprId>,

    /// TyVars that were unified with `Never` while still unresolved.
    /// `unify(Never, Unresolved)` is intentionally a no-op — Never is
    /// the bottom type and shouldn't pin a TyVar that a sibling arm
    /// might still make concrete. But if fixpoint ends and no other
    /// constraint has touched the var, Rust's never-fallback rule says
    /// "it's Never": the entries here get defaulted to Never in phase
    /// 4.25. Populated by `unify::unify`; drained by
    /// `default_never_fallback`.
    pub(crate) never_fallback_targets: HashSet<TyVar>,

    /// The expectation `check_expr` hands to the next `gen_expr` (bidi
    /// design §2.1, `check(e, E@r)`). `gen_expr` takes it on entry, so it is
    /// never seen by a child. Introduction forms (`if`/`match`/block/array/
    /// dictionary) push it inward and coerce at their leaves, which is what
    /// makes `FromValue` promotion position-independent (D7).
    pub(crate) expectation: Option<(TyVar, crate::constraint::Reason)>,

    /// Set by a form that consumed `expectation` by checking its leaves, so
    /// `check_expr`'s caller must not coerce the whole expression again.
    pub(crate) expectation_pushed: bool,

    /// The `init(interpolation:)` calls that finish a string interpolation
    /// (set by `mark_sugar_primary`). `gen_expr` types each as an open
    /// `LiteralKind::StringInterpolation` var: the interpolated literal's
    /// type, taken from context or defaulted to `String`. A set, not one
    /// slot: a hole may hold another interpolation, generated before the
    /// outer tail.
    pub(crate) interpolation_results: HashSet<kestrel_hir::body::HirExprId>,

    /// TyVars created from an explicit `_` (HirTy::Infer) in a type-argument
    /// position. These intentionally stay unresolved when the caller doesn't
    /// care about the value (e.g. `lang.cast_ptr[_, T](p)`). They must not
    /// generate "could not infer type" diagnostics. Wildcard status propagates
    /// through unification so that any TyVar unified with a wildcard is also
    /// treated as one.
    pub(crate) wildcard_tvars: HashSet<TyVar>,

    /// Witness protocol args, keyed by `(canonical container TyVar, protocol)`.
    /// Populated when a `where T: Proto[Args]` clause emits its Conforms
    /// constraint — the args lower to TyVars and get cached here. Read by
    /// `solve_associated` to substitute the extension's free TypeParams when
    /// projecting through an `extend ConcreteType: Proto[FreeParams]` binding.
    pub(crate) witness_protocol_args: HashMap<(TyVar, Entity), Vec<TyVar>>,

    /// Per-loop type variable for break targets. `break` unifies `()` with
    /// the innermost (or label-matched) entry; the loop expr returns the
    /// type variable. If no break is reachable the var stays unconstrained
    /// and defaults to Never via never-fallback.
    pub(crate) loop_break_tys: Vec<(Option<String>, TyVar)>,

    /// Metadata for a function with an opaque return type (`some P`).
    /// Set in `create_return_type` when the return annotation is `HirTy::Opaque`.
    /// Used by `build_result` to extract the concrete type for `TypedBody`.
    pub(crate) opaque_return: Option<OpaqueReturnInfo>,

    /// Deferred type-parameter defaults (e.g. `H = DefaultHasher`).
    /// Applied after constraint solving: only type vars still unconstrained
    /// get their default, so generic bodies like `Set.init()` keep `H` free.
    pub(crate) type_param_defaults: Vec<(TyVar, HirTy)>,
    /// Vars instantiating a `not Static` type param: a ref argument binds
    /// them to the ref itself, not to a copy of its pointee (see
    /// `apply_ref_decay_defaults_into`).
    pub(crate) ref_admitting_vars: Vec<TyVar>,

    /// De-dup set for TYPE-ARGUMENT conformance FAILURES, keyed by
    /// `(structural type string, protocol)`. The same wellformedness
    /// obligation (`X: Copyable`/`Static`) is emitted from several layers —
    /// the call-site where-clause (`emit_where_clause_constraints_with_subs`),
    /// the annotation formation (`lower_hir_ty_with_subs`), and the
    /// return-position formation (`lower_return_ty_with_opaque`) — so the same
    /// concrete violation can fail more than once. Report each distinct
    /// `(type, protocol)` only once; the first (earliest-solved, best-span)
    /// wins. Keyed structurally, not by TyVar, because the duplicate sites
    /// form independent TyVar trees for the same concrete type.
    pub(crate) reported_typearg_conformance: HashSet<(String, Entity)>,

    /// `(type, protocol)` conformances that failed while solving. A failed
    /// `T: P` is the one diagnostic for it: a projection `T.Assoc` of one of
    /// `P`'s associated types is then poisoned, not a second E102.
    pub(crate) failed_conformances: Vec<(TyVar, Entity)>,
}

/// Info about a promotion inserted at a Coerce site.
#[derive(Clone, Debug)]
pub struct PromotionInfo {
    /// The `FromValue.from()` method entity to call.
    pub method: Entity,
    /// Target type (what we're promoting to).
    pub target_ty: TyVar,
    /// A `DecaysFrom` conversion's view type (`StringSlice`), held by
    /// reference; `None` for a `FromValue` promotion.
    pub view: Option<TyVar>,
}

/// Metadata for a function with an opaque return type (`some P`).
/// Stored on `InferCtx` during inference of the defining body.
/// The `concrete_tv` is a fresh TyVar that the body's return expressions
/// unify with; `bounds` are the protocol constraints callers see.
#[derive(Clone, Debug)]
#[allow(dead_code)] // bounds/span used by future phases (external view, diagnostics)
pub(crate) struct OpaqueReturnInfo {
    pub concrete_tv: TyVar,
    pub bounds: Vec<(Entity, Vec<TyVar>)>,
    /// `and not Copyable` on the annotation — the underlier may be move-only,
    /// so the post-solve Copyable check on `concrete_tv` is skipped.
    pub not_copyable: bool,
    pub span: Span,
    /// A function-type bound (`-> some mutating (A) -> R`): its calling tier
    /// and pinned `Args` / `Result`, so a closure literal returned here gets
    /// its own owned closure type.
    pub callable: Option<ClosureDestination>,
}

/// A `some` holder a closure literal is headed for: a `some (A) -> R`
/// parameter's generic or a `some` closure return. The literal gets its own
/// closure type (`TyKind::Closure`) instead of a function view.
#[derive(Clone, Debug)]
pub(crate) struct ClosureDestination {
    /// The calling tier the holder needs (`Normal`, `Mutating`, `Consuming`).
    pub tier: kestrel_ast::FnTypeKind,
    /// Captures by value (a return, or a one-shot `some consuming`).
    pub owned: bool,
    /// The pinned `Args` tuple and `Result`, when known.
    pub args: Option<TyVar>,
    pub result: Option<TyVar>,
}

impl<'a> InferCtx<'a> {
    pub fn new(
        resolver: &'a dyn TypeResolver,
        query_ctx: &'a QueryContext<'a>,
        owner: Entity,
        root: Entity,
    ) -> Self {
        // Allocate a dummy TyVar(0) for the return type — will be overwritten
        let types = vec![TySlot::Unresolved { literal: None }];

        Self {
            resolver,
            query_ctx,
            types,
            constraints: Vec::new(),
            errors: Vec::new(),
            error_details: Vec::new(),
            error_is_cascade: Vec::new(),
            errored_coerce_exprs: HashSet::default(),
            scrutinee_exprs: HashSet::default(),
            mutating_place_reads: HashSet::default(),
            assign_target_exprs: HashSet::default(),
            place_assign_values: HashSet::default(),
            always_decay_exprs: HashSet::default(),
            call_arg_exprs: HashSet::default(),
            direct_callee_exprs: HashSet::default(),
            call_arg_slots: HashMap::default(),
            type_callee_calls: HashSet::default(),
            binding_init_exprs: HashSet::default(),
            annotated_init_exprs: HashSet::default(),
            synth_pending_exprs: HashSet::default(),
            optional_chain_leaves: HashSet::default(),
            chain_modes: HashMap::default(),
            synth_gate: true,
            view_peel_gate: true,
            view_link_gate: true,
            peel_receivers: HashMap::default(),
            rebind_values: HashSet::default(),
            collection_elements: HashSet::default(),
            interpolation_depth: 0,
            solving_depth: 0,
            formation_site: None,
            eager: false,
            poison_protocol_call_recv_on_failure: HashSet::default(),
            compound_place_calls: HashSet::default(),
            for_loop_iter_calls: HashSet::default(),
            direct_iterators: HashSet::default(),
            callable_calls: HashMap::default(),
            callable_ref_args: HashMap::default(),
            ref_slot_values: HashSet::default(),
            callable_ref_passthrough: HashSet::default(),
            mutating_lends: HashSet::default(),
            optional_ref_decays: HashSet::default(),
            call_return_tvs: HashMap::default(),
            protocol_dispatch_members: HashSet::default(),
            operator_members: HashMap::default(),
            protocol_call_requirements: HashMap::default(),
            operator_receivers: HashMap::default(),
            method_receiver_exprs: HashSet::default(),
            resolutions: HashMap::default(),
            indirection_peels: HashMap::default(),
            view_args: HashMap::default(),
            borrowed_decay_args: HashSet::default(),
            decay_wait_gate: true,
            arg_indirection_peels: HashMap::default(),
            field_subscripts: HashMap::default(),
            promotions: HashMap::default(),
            type_args: HashMap::default(),
            type_arg_spans: HashMap::default(),
            type_arg_params: HashMap::default(),
            literal_spans: HashMap::default(),
            literal_default_args: Vec::new(),
            expr_types: HashMap::default(),
            local_types: HashMap::default(),
            return_ty: TyVar(0),
            return_ty_span: None,
            owner,
            root,
            where_clause_assoc_subs: Vec::new(),
            param_tyvars: HashMap::default(),
            type_param_defs: HashMap::default(),
            closure_flex: HashSet::default(),
            closure_it: HashSet::default(),
            kind_flex: HashSet::default(),
            kind_coercions: HashMap::default(),
            field_callee_types: HashMap::default(),
            existential_conversions: HashMap::default(),
            type_tests: HashMap::default(),
            literal_pats: HashMap::default(),
            implicit_variants: HashMap::default(),
            closure_literal_exprs: HashSet::default(),
            closure_kind_hints: HashMap::default(),
            closure_literal_tvs: HashMap::default(),
            postponed_literal_args: HashSet::default(),
            never_fallback_targets: HashSet::default(),
            expectation: None,
            expectation_pushed: false,
            interpolation_results: HashSet::default(),
            wildcard_tvars: HashSet::default(),
            witness_protocol_args: HashMap::default(),
            loop_break_tys: Vec::new(),
            opaque_return: None,
            type_param_defaults: Vec::new(),
            ref_admitting_vars: Vec::new(),
            reported_typearg_conformance: HashSet::default(),
            failed_conformances: Vec::new(),
        }
    }

    /// Record protocol args for a `(container, protocol)` witness pair.
    /// Keyed by the container's canonical TyVar (after redirects) so lookups
    /// in `solve_associated` use the same canonical form.
    pub(crate) fn record_witness_args(&mut self, tv: TyVar, protocol: Entity, args: Vec<TyVar>) {
        let key = (self.resolve(tv), protocol);
        self.witness_protocol_args.insert(key, args);
    }

    /// Walk the owner's container chain to find the protocol for which `Self`
    /// refers to the implementer: a `protocol P { … }` or `extend T { … }` whose
    /// target `T` is a protocol. Returns `None` for bodies in concrete-type
    /// scopes (struct/enum methods) — `Self` there lowers to the concrete type
    /// directly, not through `HirTy::SelfType`.
    pub fn owning_self_protocol(&self) -> Option<Entity> {
        let mut current = Some(self.owner);
        while let Some(e) = current {
            match self.query_ctx.get::<kestrel_ast_builder::NodeKind>(e) {
                Some(kestrel_ast_builder::NodeKind::Protocol) => return Some(e),
                Some(kestrel_ast_builder::NodeKind::Extension) => {
                    let target = self
                        .query_ctx
                        .query(kestrel_name_res::ExtensionTargetEntity {
                            extension: e,
                            root: self.root,
                        })?;
                    if matches!(
                        self.query_ctx.get::<kestrel_ast_builder::NodeKind>(target),
                        Some(kestrel_ast_builder::NodeKind::Protocol)
                    ) {
                        return Some(target);
                    }
                    return None;
                },
                _ => current = self.query_ctx.parent_of(e),
            }
        }
        None
    }

    /// The protocol `member` belongs to: declared in its body (a requirement)
    /// or in an extension of it (a default). `None` for any other member.
    pub fn declaring_protocol(&self, member: Entity) -> Option<Entity> {
        use kestrel_ast_builder::NodeKind;
        let parent = self.query_ctx.parent_of(member)?;
        let protocol = match self.query_ctx.get::<NodeKind>(parent) {
            Some(NodeKind::Protocol) => parent,
            Some(NodeKind::Extension) => {
                self.query_ctx
                    .query(kestrel_name_res::ExtensionTargetEntity {
                        extension: parent,
                        root: self.root,
                    })?
            },
            _ => return None,
        };
        (self.query_ctx.get::<NodeKind>(protocol) == Some(&NodeKind::Protocol)).then_some(protocol)
    }

    // ===== TyVar creation =====

    /// Allocate a fresh unconstrained type variable.
    pub fn fresh(&mut self) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Unresolved { literal: None });
        TyVar(idx)
    }

    /// Give `tv` type param `param`'s declared default (`A = GlobalAllocator`)
    /// if nothing pins it by the end of solving. No-op without a default.
    pub(crate) fn defer_type_param_default(&mut self, tv: TyVar, param: Entity) {
        self.note_type_param_var(tv, param);
        if let Some(default_ty) = self
            .query_ctx
            .query(kestrel_hir_lower::LowerTypeAnnotation {
                entity: param,
                root: self.root,
            })
        {
            self.type_param_defaults.push((tv, default_ty));
        }
    }

    /// Record that `tv` instantiates type param `param`. A `not Static`
    /// param may hold a reference, so it joins `ref_admitting_vars`. An
    /// enum's params don't: an unpinned payload (`.Some(r)`) is an owned
    /// snapshot of the pointee, and `Optional[&T]` takes an annotation.
    pub(crate) fn note_type_param_var(&mut self, tv: TyVar, param: Entity) {
        let context = self.query_ctx.parent_of(param).unwrap_or(param);
        if self.query_ctx.get::<kestrel_ast_builder::NodeKind>(context)
            == Some(&kestrel_ast_builder::NodeKind::Enum)
        {
            return;
        }
        let requirement = self
            .query_ctx
            .query(kestrel_semantics::TypeParamStaticRequirement {
                param,
                context,
                root: self.root,
            });
        if requirement == kestrel_semantics::StaticRequirement::MayBeNonStatic {
            self.ref_admitting_vars.push(tv);
        }
    }

    /// Whether `tv` instantiates a `not Static` type param.
    pub(crate) fn admits_ref(&self, tv: TyVar) -> bool {
        let tv = self.resolve(tv);
        self.ref_admitting_vars
            .iter()
            .any(|&v| self.resolve(v) == tv)
    }

    /// Allocate a fresh type variable with a literal marker.
    pub fn fresh_literal(&mut self, kind: LiteralKind) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Unresolved {
            literal: Some(kind),
        });
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a nominal type, dispatching on the entity's
    /// NodeKind to pick the right variant (Struct / Enum / Protocol / TypeAlias).
    ///
    /// Callers that know the kind should prefer the explicit builders
    /// (`struct_ty`, `enum_ty`, `protocol_ty`, `type_alias`) for clarity.
    pub fn named(&mut self, entity: Entity, args: Vec<TyVar>) -> TyVar {
        let kind = match self.query_ctx.get::<NodeKind>(entity).cloned() {
            Some(NodeKind::Enum) => TyKind::Enum { entity, args },
            Some(NodeKind::Protocol) => TyKind::Protocol { entity, args },
            Some(NodeKind::TypeAlias) => TyKind::TypeAlias { entity, args },
            Some(NodeKind::TypeParameter) => {
                // A type-parameter used as a Named slot: fall back to Param.
                debug_assert!(args.is_empty(), "TypeParameter should not have args");
                return self.param(entity);
            },
            // Struct is the default for Typed entities without a more specific kind
            // (covers Struct, lang.* primitives seeded as leaf types, etc.).
            _ => TyKind::Struct { entity, args },
        };
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(kind));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a Struct type.
    pub fn struct_ty(&mut self, entity: Entity, args: Vec<TyVar>) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::Struct { entity, args }));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to an Enum type.
    pub fn enum_ty(&mut self, entity: Entity, args: Vec<TyVar>) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::Enum { entity, args }));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a Protocol type.
    pub fn protocol_ty(&mut self, entity: Entity, args: Vec<TyVar>) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::Protocol { entity, args }));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a raw existential (`any`'s box payload).
    pub fn raw_existential_ty(
        &mut self,
        bounds: Vec<(Entity, Vec<TyVar>)>,
        bindings: Vec<(Entity, TyVar)>,
    ) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(TyKind::RawExistential {
            bounds,
            bindings,
        }));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a reference type (`&T` / `&mutating T`).
    pub fn ref_ty(&mut self, pointee: TyVar, mutating: bool) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::Ref { pointee, mutating }));
        TyVar(idx)
    }

    /// Allocate a TyVar for abstract `Self` inside `extend P` / `protocol P`.
    /// Behaves like `protocol_ty(P, vec![])` for associated-type / conformance
    /// lookups but is distinguished at output so MIR sees `MirTy::SelfType`.
    pub fn self_type_ty(&mut self, entity: Entity) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::SelfType { entity }));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a TypeAlias. Inference will `Reduce` this to
    /// the substituted definition (or leave it for protocol-bound lookup if
    /// the alias is abstract — no `TypeAnnotation`).
    pub fn type_alias(&mut self, entity: Entity, args: Vec<TyVar>) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::TypeAlias { entity, args }));
        TyVar(idx)
    }

    /// Project an associated type on a base TyVar, emitting the constraint
    /// that drives the solver to resolve it.
    ///
    /// Returns a fresh TyVar that `solve_associated` will unify with the
    /// concrete projected type once `base` is known. Pairs allocation +
    /// constraint emission in a single call — the previous two-step API
    /// (`assoc_projection` raw, then `associated` separately) was easy to
    /// misuse: callers who forgot the constraint caused abstract `Item`
    /// names to leak into diagnostics. Do not add a raw variant back.
    pub fn project_associated(&mut self, base: TyVar, assoc: Entity, span: Span) -> TyVar {
        let result = self.fresh();
        self.associated_entity(base, assoc, result, span);
        result
    }

    /// [`Self::project_associated`] through the conformance `protocol_args`
    /// select (see [`AssocKey::Conformance`](crate::constraint::AssocKey)).
    pub fn project_conformance_associated(
        &mut self,
        base: TyVar,
        assoc: Entity,
        protocol_args: Vec<TyVar>,
        span: Span,
    ) -> TyVar {
        let result = self.fresh();
        self.emit(Constraint::Associated {
            container: base,
            key: crate::constraint::AssocKey::Conformance {
                assoc,
                protocol_args,
            },
            result,
            span,
        });
        result
    }

    /// Allocate a TyVar directly resolved to an AssocProjection.
    /// Unlike `project_associated`, this does NOT emit an Associated constraint —
    /// use when the projection must survive as-is (e.g. cycle-breaking in
    /// `solve_associated` where re-emitting the constraint would loop).
    pub fn assoc_projection(&mut self, base: TyVar, assoc: Entity) -> TyVar {
        let idx = self.types.len() as u32;
        self.types
            .push(TySlot::Resolved(TyKind::AssocProjection { base, assoc }));
        TyVar(idx)
    }

    // === where-clause associated-type memo (G17 stage 3a) ===

    /// Record `base.assoc → tv`. The base is stored **raw**; see [`AssocSubKey`].
    pub(crate) fn push_assoc_sub(&mut self, base: Option<TyVar>, assoc: Entity, tv: TyVar) {
        self.where_clause_assoc_subs
            .push((AssocSubKey { base, assoc }, tv));
    }

    /// Base-aware memo lookup (G17 C3): an entry answers only if its recorded
    /// base and the query's base resolve to the same TyVar.
    ///
    /// `base` is the receiver the caller is projecting off — `None` only where
    /// the read site genuinely has no receiver in scope, which then resolves by
    /// unambiguity. A miss is never an error: the memo is a shortcut, so every
    /// caller falls through to its general path (`project_associated`, an
    /// `Associated` constraint, a protocol-bound search) exactly as it does for
    /// a `None` answer today.
    pub(crate) fn assoc_sub(
        &self,
        site: &'static str,
        base: Option<TyVar>,
        assoc: Entity,
    ) -> Option<TyVar> {
        self.lookup_assoc_sub(site, base, assoc, &|e| e == assoc)
    }

    /// Audit-only probe: report the strict verdict a read site *would* get for
    /// a hypothetical base, without performing a lookup. Used at R6, whose base
    /// (`recv_tv`) is identified rather than passed through, so the C2 and C3
    /// deltas can be sized separately. Inert unless the audit category is on.
    pub(crate) fn probe_assoc_sub(&self, site: &'static str, base: Option<TyVar>, assoc: Entity) {
        if !kestrel_debug::is_enabled("audit-subject") {
            return;
        }
        self.audit_assoc_sub(site, base, assoc, &|e: Entity| e == assoc);
    }

    /// The one place the memo is scanned. `matches` selects candidate entries
    /// by assoc entity; the receiver then filters them. There is no base-blind
    /// reader: the cross-protocol `Name` fallback that was one is gone (G25).
    fn lookup_assoc_sub(
        &self,
        site: &'static str,
        base: Option<TyVar>,
        assoc: Entity,
        matches: &dyn Fn(Entity) -> bool,
    ) -> Option<TyVar> {
        if kestrel_debug::is_enabled("audit-subject") {
            self.audit_assoc_sub(site, base, assoc, matches);
        }
        self.strict_assoc_sub(base, matches)
    }

    /// Candidate entries in push order — the scan every lookup shares.
    fn assoc_sub_candidates<'m>(
        &'m self,
        matches: &'m dyn Fn(Entity) -> bool,
    ) -> impl Iterator<Item = &'m (AssocSubKey, TyVar)> {
        self.where_clause_assoc_subs
            .iter()
            .filter(move |(k, _)| matches(k.assoc))
    }

    /// The `(resolved base, assoc)` answer. Both sides are resolved **here**,
    /// never at push: raw indices differ after any redirect, and union-find is
    /// monotone so resolving at lookup only ever becomes more permissive.
    fn strict_assoc_sub(
        &self,
        base: Option<TyVar>,
        matches: &dyn Fn(Entity) -> bool,
    ) -> Option<TyVar> {
        let mut cands = self.assoc_sub_candidates(matches);
        let Some(q) = base else {
            // Baseless query: resolve by unambiguity — a lone candidate is the
            // answer, two or more bail to the general path rather than picking
            // arbitrarily (the `witness_protocol_args` rule).
            let first = cands.next()?;
            return cands.next().is_none().then_some(first.1);
        };
        // A baseless *entry* matches only a baseless query; widening it to
        // "matches anything" would reintroduce the receiver confusion.
        cands
            .find(|(k, _)| k.base.is_some_and(|s| self.resolve(s) == self.resolve(q)))
            .map(|&(_, tv)| tv)
    }

    /// Log how the base-aware key differs from the base-blind one at a read
    /// site. Detection only: never influences either answer.
    fn audit_assoc_sub(
        &self,
        site: &'static str,
        base: Option<TyVar>,
        assoc: Entity,
        matches: &dyn Fn(Entity) -> bool,
    ) {
        let cands: Vec<(AssocSubKey, TyVar)> =
            self.assoc_sub_candidates(matches).copied().collect();
        let blind = cands.first().map(|&(_, tv)| tv);
        let strict = self.strict_assoc_sub(base, matches);
        // Two distinct indices that already resolve to the same canonical are
        // behaviourally the same answer, so compare resolved, not raw.
        let verdict = match (blind, strict) {
            (None, _) => SubVerdict::None_,
            (Some(b), Some(s)) if self.resolve(b) == self.resolve(s) => SubVerdict::Match,
            (Some(_), Some(_)) => SubVerdict::Mismatch,
            (Some(_), None) if base.is_none() => SubVerdict::Ambiguous,
            (Some(_), None) => SubVerdict::Miss,
        };
        let tv = |t: Option<TyVar>| t.map_or(-1i64, |t| i64::from(self.resolve(t).0));
        // `cands[0]` *is* the entry the base-blind read picked, so reporting its
        // own assoc + base says exactly which receiver the answer leaked from.
        let via = cands.first().map_or_else(
            || "-".to_string(),
            |(k, _)| format!("{}@{}", self.assoc_path(k.assoc), tv(k.base)),
        );
        kestrel_debug::ktrace!(
            "audit-subject",
            "{} site={site} assoc={} base={} blind={} strict={} cands={} via={via}",
            verdict.tag(),
            self.assoc_path(assoc),
            tv(base),
            tv(blind),
            tv(strict),
            cands.len(),
        );
    }

    /// `Owner.Name` for an associated-type entity — audit output only.
    fn assoc_path(&self, assoc: Entity) -> String {
        let name = |e: Entity| {
            self.query_ctx
                .get::<kestrel_ast_builder::Name>(e)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| "?".to_string())
        };
        match self.query_ctx.parent_of(assoc) {
            Some(p) => format!("{}.{}", name(p), name(assoc)),
            None => name(assoc),
        }
    }

    /// Allocate a TyVar already resolved to `kind`.
    pub fn resolved(&mut self, kind: TyKind) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(kind));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a Tuple type.
    /// A closure literal's own type (see `TyKind::Closure`).
    pub(crate) fn closure_type(
        &mut self,
        owner: Entity,
        expr: kestrel_hir::body::HirExprId,
        sig: TyKind,
        owned: bool,
    ) -> TyVar {
        let tv = TyVar(self.types.len() as u32);
        self.types.push(TySlot::Resolved(TyKind::Closure {
            owner,
            expr,
            sig: Box::new(sig),
            owned,
        }));
        tv
    }

    pub fn tuple(&mut self, elements: Vec<TyVar>) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(TyKind::Tuple(elements)));
        TyVar(idx)
    }

    /// Allocate a TyVar for a *bare* callable value — a named `Def` or an
    /// enum-case constructor. Every param defaults to `Consuming` (the pre-#106
    /// convention) and the kind is built at `Normal`, but the fresh TyVar is
    /// also registered in [`Self::kind_flex`]: a capture-free function pointer
    /// "has no environment, satisfies every kind, and escapes freely"
    /// (closures.md), so it ADOPTS whatever kind it is checked against rather
    /// than carrying a wildcard kind through unification (plan D1 — a wildcard
    /// kind poisons merge points). Each use site instantiates a fresh TyVar, so
    /// in-place adoption never retroactively re-kinds another site.
    ///
    /// Use [`Self::function_conv`] for types whose kind and conventions are
    /// fixed by an annotation or a closure literal.
    pub fn function(&mut self, params: Vec<TyVar>, ret: TyVar) -> TyVar {
        let conventions = vec![kestrel_ast::ParamConvention::Consuming; params.len()];
        let tv = self.function_conv(kestrel_ast::FnTypeKind::Normal, params, conventions, ret);
        self.kind_flex.insert(tv);
        tv
    }

    /// Allocate a TyVar bound to a Function type with an explicit closure
    /// `kind` and explicit per-param conventions (parallel to `params`).
    pub fn function_conv(
        &mut self,
        kind: kestrel_ast::FnTypeKind,
        params: Vec<TyVar>,
        conventions: Vec<kestrel_ast::ParamConvention>,
        ret: TyVar,
    ) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(TyKind::Function {
            kind,
            params,
            conventions,
            ret,
        }));
        TyVar(idx)
    }

    /// A view-typed closure literal reached an erased closure only after its
    /// body was generated (an enum case's `any` payload): retype it in place
    /// as its own closure type, called at `tier` and owning its captures, as
    /// if the destination had been known. `false` when `tv` is not such a
    /// literal, or `at` (the expression being converted) is not the literal
    /// itself.
    pub(crate) fn retype_literal_as_closure(
        &mut self,
        tv: TyVar,
        at: HirExprId,
        tier: kestrel_ast::FnTypeKind,
    ) -> bool {
        let root = self.resolve(tv);
        let Some(&expr) = self.closure_literal_tvs.get(&root) else {
            return false;
        };
        if expr != at {
            return false;
        }
        let TySlot::Resolved(TyKind::Function {
            params,
            conventions,
            ret,
            ..
        }) = self.types[root.0 as usize].clone()
        else {
            return false;
        };
        self.types[root.0 as usize] = TySlot::Resolved(TyKind::Closure {
            owner: self.owner,
            expr,
            sig: Box::new(TyKind::Function {
                kind: tier,
                params,
                conventions,
                ret,
            }),
            owned: true,
        });
        true
    }

    /// Overwrite the resolved `TyKind::Function` *kind* of `tv` in place — the
    /// closure-literal retrofit (`{ … }` is always built at `Normal`; the
    /// expected type selects the real kind) and the `kind_flex` adoption.
    /// No-op if `tv` does not resolve to a function type.
    pub fn set_function_kind(&mut self, tv: TyVar, kind: kestrel_ast::FnTypeKind) {
        let root = self.resolve(tv);
        if let TySlot::Resolved(TyKind::Function { kind: k, .. }) = &mut self.types[root.0 as usize]
        {
            *k = kind;
        }
    }

    /// Set parameter `index`'s convention of the function type `tv` in place
    /// (a named function value's declared `mutating` params). No-op unless
    /// `tv` resolves to a function type with that parameter.
    pub(crate) fn set_fn_param_convention(
        &mut self,
        tv: TyVar,
        index: usize,
        convention: kestrel_ast::ParamConvention,
    ) {
        let root = self.resolve(tv);
        if let TySlot::Resolved(TyKind::Function { conventions, .. }) =
            &mut self.types[root.0 as usize]
            && let Some(c) = conventions.get_mut(index)
        {
            *c = convention;
        }
    }

    /// Mark parameter `index` of the function view `tv` borrowed, in place:
    /// a `(T) -> R` value filling a `some (&T) -> R` slot. Free at runtime,
    /// since a function value already takes every non-`mutating` argument
    /// by borrow; only the `Args` it answers changes. `false` (no change)
    /// unless `tv` is a view whose parameter `index` is by value.
    pub(crate) fn borrow_fn_param(&mut self, tv: TyVar, index: usize) -> bool {
        let root = self.resolve(tv);
        let TySlot::Resolved(TyKind::Function {
            kind, conventions, ..
        }) = &mut self.types[root.0 as usize]
        else {
            return false;
        };
        if !kind.is_view() {
            return false;
        }
        match conventions.get_mut(index) {
            Some(c @ kestrel_ast::ParamConvention::Consuming) => {
                *c = kestrel_ast::ParamConvention::Borrow;
                true
            },
            _ => false,
        }
    }

    /// Allocate a TyVar bound to Never.
    pub fn never(&mut self) -> TyVar {
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(TyKind::Never));
        TyVar(idx)
    }

    /// Allocate a TyVar bound to a type parameter.
    /// Get or create a Param TyVar for a type parameter entity.
    /// Reuses an existing TyVar if one already exists for this entity,
    /// ensuring all references to the same type param share one TyVar
    /// (so redirects from where clause equalities are visible everywhere).
    pub fn param(&mut self, entity: Entity) -> TyVar {
        if let Some(&tv) = self.param_tyvars.get(&entity) {
            return tv;
        }
        let idx = self.types.len() as u32;
        let tv = TyVar(idx);
        self.types.push(TySlot::Resolved(TyKind::Param { entity }));
        self.param_tyvars.insert(entity, tv);
        tv
    }

    // ===== Error reporting =====

    /// Report an error and return an Error TyVar.
    /// Guarantees every Error TyVar has a corresponding diagnostic.
    ///
    /// The error's description is computed immediately so it reflects TyVar
    /// state *before* any cascade-suppression poisoning rewrites the
    /// referenced TyVars to `TyKind::Error`.
    pub fn report_error(&mut self, err: InferError) -> TyVar {
        let err = self.reword_conformance(err);
        let detail = crate::result::describe_error(self, &err);
        kestrel_debug::ktrace!(
            "infer-err",
            "{detail:?} in {:?}",
            self.query_ctx
                .get::<kestrel_ast_builder::Name>(self.owner)
                .map(|n| n.0.clone())
        );
        let cascade = err
            .mentioned_types()
            .into_iter()
            .any(|tv| self.contains_error(tv));
        self.errors.push(err);
        self.error_details.push(detail);
        self.error_is_cascade.push(cascade);
        let idx = self.types.len() as u32;
        self.types.push(TySlot::Resolved(TyKind::Error));
        TyVar(idx)
    }

    /// A failed conformance to a protocol that backs an operator, in the
    /// operator's words.
    fn reword_conformance(&self, err: InferError) -> InferError {
        match err {
            InferError::DoesNotConform {
                ty, protocol, span, ..
            } if self.resolver.builtin(Builtin::OptionalChainProtocol) == Some(protocol) => {
                InferError::OptionalChainNotConforming { ty, span }
            },
            other => other,
        }
    }

    /// Record the instantiated type args for a call/ref expression along
    /// with its source span. Both maps must stay in sync so phase-4 can
    /// report unresolved type parameters at the right site.
    pub fn record_type_args(&mut self, expr: HirExprId, tvs: Vec<TyVar>, span: Span) {
        self.type_args.insert(expr, tvs);
        self.type_arg_spans.insert(expr, span);
    }

    // ===== Resolution =====

    /// Follow redirect chains to find the root TyVar.
    pub fn resolve(&self, tv: TyVar) -> TyVar {
        match &self.types[tv.0 as usize] {
            TySlot::Redirect(target) => self.resolve(*target),
            _ => tv,
        }
    }

    /// Resolve and return a reference to the slot.
    pub fn slot(&self, tv: TyVar) -> &TySlot {
        let resolved = self.resolve(tv);
        &self.types[resolved.0 as usize]
    }

    /// Check if a TyVar is resolved to a concrete type (not Unresolved).
    pub fn is_concrete(&self, tv: TyVar) -> bool {
        matches!(self.slot(tv), TySlot::Resolved(_))
    }

    /// Check if a TyVar is resolved to Error.
    pub fn is_error(&self, tv: TyVar) -> bool {
        matches!(self.slot(tv), TySlot::Resolved(TyKind::Error))
    }

    /// Overwrite `tv`'s resolved root with `TyKind::Error` so downstream
    /// constraints referencing it absorb silently (cascade suppression).
    /// Does `tv` mention `Error` anywhere (an already-failed type)?
    pub(crate) fn contains_error(&self, tv: TyVar) -> bool {
        self.contains_error_at(tv, 0)
    }

    fn contains_error_at(&self, tv: TyVar, depth: u32) -> bool {
        if depth > 32 {
            return false;
        }
        let TySlot::Resolved(kind) = self.slot(self.resolve(tv)) else {
            return false;
        };
        let children: Vec<TyVar> = match kind {
            TyKind::Error => return true,
            TyKind::Struct { args, .. }
            | TyKind::Enum { args, .. }
            | TyKind::Protocol { args, .. }
            | TyKind::TypeAlias { args, .. } => args.clone(),
            TyKind::Tuple(elems) => elems.clone(),
            TyKind::Function { params, ret, .. } => params
                .iter()
                .copied()
                .chain(std::iter::once(*ret))
                .collect(),
            TyKind::Ref { pointee, .. } => vec![*pointee],
            TyKind::AssocProjection { base, .. } => vec![*base],
            closure @ TyKind::Closure { .. } => {
                let (params, ret) = closure.fn_parts().expect("closure sig is a function");
                params.iter().copied().chain(std::iter::once(ret)).collect()
            },
            _ => Vec::new(),
        };
        children
            .into_iter()
            .any(|c| self.contains_error_at(c, depth + 1))
    }

    pub fn poison(&mut self, tv: TyVar) {
        let root = self.resolve(tv);
        self.types[root.0 as usize] = TySlot::Resolved(TyKind::Error);
    }

    /// Poison `tv` for a failure that is still to be reported about it, and
    /// return a copy of its type as it was, for the diagnostic to name.
    /// Poisoning first left the message naming the Error type (`_ !:
    /// AddAssign`).
    /// An unresolved `tv` has nothing to show: it is returned poisoned, so the
    /// report is suppressed as a cascade like any other on an Error type.
    pub fn poison_keeping_shown(&mut self, tv: TyVar) -> TyVar {
        let slot = self.slot(self.resolve(tv)).clone();
        self.poison(tv);
        if !matches!(slot, TySlot::Resolved(ref k) if !matches!(k, TyKind::Error)) {
            return tv;
        }
        let shown = self.fresh();
        self.types[shown.0 as usize] = slot;
        shown
    }

    /// Mark `tv` as a wildcard (created from explicit `_` in a type-arg position).
    /// Wildcard TyVars that stay Unresolved don't generate "could not infer type"
    /// diagnostics. Call after creating the TyVar; propagation to unified vars
    /// is handled in unify::unify.
    pub fn mark_wildcard(&mut self, tv: TyVar) {
        self.wildcard_tvars.insert(tv);
    }

    /// Returns true if `tv`'s resolved root is marked as a wildcard.
    pub fn is_wildcard(&self, tv: TyVar) -> bool {
        self.wildcard_tvars.contains(&self.resolve(tv))
    }

    // ===== Constraint emission =====

    /// Bidi P5: a constraint the walker emits is decided where it is emitted;
    /// only one still blocked on an open var reaches the end-of-body flush.
    /// Inside the solver, or while Γ is set up, it is queued (see
    /// `solving_depth`, `eager`).
    fn emit(&mut self, c: Constraint) {
        if self.eager && self.solving_depth == 0 {
            crate::solver::solve_now(self, c);
        } else {
            self.constraints.push(c);
        }
    }

    pub fn equal(&mut self, a: TyVar, b: TyVar, span: Span) {
        self.equal_because(a, b, span, Reason::Unspecified);
    }

    /// `equal` with the user-facing cause of the expectation on `a`.
    pub fn equal_because(&mut self, a: TyVar, b: TyVar, span: Span, reason: Reason) {
        self.emit(Constraint::Equal { a, b, span, reason });
    }

    pub fn coerce(&mut self, from: TyVar, to: TyVar, expr: HirExprId, span: Span) {
        self.coerce_because(from, to, expr, span, Reason::Unspecified);
    }

    /// `coerce` for a call argument; `view` is its param's
    /// `AstParam::view`. A borrowed argument may reach the param's type by
    /// peeling through `Indirection`.
    pub(crate) fn coerce_arg(
        &mut self,
        from: TyVar,
        to: TyVar,
        expr: HirExprId,
        view: Option<bool>,
        span: Span,
    ) {
        if let Some(mutating) = view {
            self.view_args.insert(expr, mutating);
        }
        self.coerce(from, to, expr, span);
    }

    /// `coerce` with the user-facing cause of the expected type `to`.
    pub fn coerce_because(
        &mut self,
        from: TyVar,
        to: TyVar,
        expr: HirExprId,
        span: Span,
        reason: Reason,
    ) {
        self.emit(Constraint::Coerce {
            from,
            to,
            expr,
            span,
            reason,
        });
    }

    pub fn borrow_pointee(&mut self, inner: TyVar, pointee: TyVar, span: Span) {
        self.emit(Constraint::BorrowPointee {
            inner,
            pointee,
            span,
        });
    }

    /// Equal with the ref-decay dimension — see `Constraint::EqualDecayed`.
    pub fn equal_decayed(&mut self, value: TyVar, target: TyVar, span: Span) {
        self.equal_decayed_because(value, target, span, Reason::Unspecified);
    }

    /// `equal_decayed` with the user-facing cause of the expectation on `target`.
    pub fn equal_decayed_because(
        &mut self,
        value: TyVar,
        target: TyVar,
        span: Span,
        reason: Reason,
    ) {
        self.emit(Constraint::EqualDecayed {
            value,
            target,
            span,
            reason,
        });
    }

    /// Assignment into a local target — see `Constraint::AssignTarget`.
    pub fn assign_target(&mut self, value: TyVar, target: TyVar, expr: HirExprId, span: Span) {
        self.emit(Constraint::AssignTarget {
            value,
            target,
            expr,
            span,
        });
    }

    /// One argument of a calling-protocol call into its `Args` slot — see
    /// `Constraint::CallableArg`.
    pub(crate) fn callable_arg(
        &mut self,
        arg: TyVar,
        elem: TyVar,
        expr: HirExprId,
        span: Span,
        reason: crate::constraint::Reason,
    ) {
        self.emit(Constraint::CallableArg {
            arg,
            elem,
            expr,
            span,
            reason,
        });
    }

    pub fn conforms(&mut self, ty: TyVar, protocol: Entity, span: Span) {
        self.emit(Constraint::Conforms {
            ty,
            protocol,
            span,
            poison_ty_on_failure: false,
            origin: crate::constraint::ConformsOrigin::Expr,
            protocol_args: Vec::new(),
        });
    }

    /// `ty: protocol[protocol_args]` — a value-level conformance whose
    /// protocol args must match one of the receiver's declared
    /// instantiations (a call resolved through a generic protocol's member).
    pub fn conforms_with_args(
        &mut self,
        ty: TyVar,
        protocol: Entity,
        protocol_args: Vec<TyVar>,
        span: Span,
    ) {
        self.emit(Constraint::Conforms {
            ty,
            protocol,
            span,
            poison_ty_on_failure: false,
            origin: crate::constraint::ConformsOrigin::Expr,
            protocol_args,
        });
    }

    /// A `where T: P[Args]` bound: the TYPE-ARGUMENT conformance obligation
    /// carrying its protocol args (checked against the declared
    /// instantiations), plus the args recorded for `solve_associated`'s
    /// projection through `extend Concrete: P[FreeParams]`.
    pub fn bound_typearg(
        &mut self,
        ty: TyVar,
        protocol: Entity,
        protocol_args: Vec<TyVar>,
        span: Span,
    ) {
        self.emit(Constraint::Conforms {
            ty,
            protocol,
            span,
            poison_ty_on_failure: false,
            origin: crate::constraint::ConformsOrigin::TypeArg,
            protocol_args: protocol_args.clone(),
        });
        if !protocol_args.is_empty() {
            self.record_witness_args(ty, protocol, protocol_args);
        }
    }

    /// Conforms variant for TYPE-ARGUMENT obligations (where-clause bounds,
    /// formation wellformedness, alias bounds): a ref judged here is the
    /// ref ITSELF, never its pointee — see `ConformsOrigin`.
    pub fn conforms_typearg(&mut self, ty: TyVar, protocol: Entity, span: Span) {
        self.emit(Constraint::Conforms {
            ty,
            protocol,
            span,
            poison_ty_on_failure: false,
            origin: crate::constraint::ConformsOrigin::TypeArg,
            protocol_args: Vec::new(),
        });
    }

    /// Conforms variant that poisons `ty` on failure. Used by Sugar's
    /// primary-constraint emission so cascading Member/ImplicitMember errors
    /// inside the desugared subtree absorb silently when the receiver type
    /// doesn't conform to the expected protocol.
    /// A `for` loop's iterator source — see `Constraint::ForLoopIterator`.
    pub fn for_loop_iterator(
        &mut self,
        iterable: TyVar,
        result: TyVar,
        protocol: Entity,
        expr: HirExprId,
        span: Span,
    ) {
        self.emit(Constraint::ForLoopIterator {
            iterable,
            result,
            protocol,
            expr,
            span,
        });
    }

    pub fn conforms_poisoning(
        &mut self,
        ty: TyVar,
        protocol: Entity,
        span: Span,
        origin: crate::constraint::ConformsOrigin,
    ) {
        self.emit(Constraint::Conforms {
            ty,
            protocol,
            span,
            poison_ty_on_failure: true,
            origin,
            protocol_args: Vec::new(),
        });
    }

    /// `container.<name>` for a producer that has only a spelling — see
    /// [`AssocKey::Name`](crate::constraint::AssocKey). Anything holding the
    /// associated type's entity uses [`Self::associated_entity`].
    pub fn associated(&mut self, container: TyVar, name: &str, result: TyVar, span: Span) {
        self.emit(Constraint::Associated {
            container,
            key: crate::constraint::AssocKey::Name(name.to_string()),
            result,
            span,
        });
    }

    /// The source spelling of an [`AssocKey`](crate::constraint::AssocKey) —
    /// for diagnostics, and for a concrete conformer's by-name binding.
    pub(crate) fn assoc_key_name(&self, key: &crate::constraint::AssocKey) -> String {
        match key {
            crate::constraint::AssocKey::Entity(e)
            | crate::constraint::AssocKey::Conformance { assoc: e, .. } => {
                crate::resolve::assoc_name(self.query_ctx, *e)
            },
            crate::constraint::AssocKey::Name(n) => n.clone(),
        }
    }

    /// `container.<assoc>` keyed by the associated type's entity (G29): the
    /// solver resolves that requirement, not the first one spelled alike.
    pub fn associated_entity(
        &mut self,
        container: TyVar,
        assoc: Entity,
        result: TyVar,
        span: Span,
    ) {
        self.emit(Constraint::Associated {
            container,
            key: crate::constraint::AssocKey::Entity(assoc),
            result,
            span,
        });
    }

    pub fn member(
        &mut self,
        receiver: TyVar,
        name: &str,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        is_call: bool,
        span: Span,
    ) {
        self.emit(Constraint::Member {
            receiver,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            is_static_context: false,
            explicit_type_args: Vec::new(),
            span,
        });
    }

    /// Like `member` but carries explicit type args from the call site
    /// (e.g., `x.flatMap[Int](...)`).
    pub fn member_with_type_args(
        &mut self,
        receiver: TyVar,
        name: &str,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        is_call: bool,
        explicit_type_args: Vec<kestrel_hir::ty::HirTy>,
        span: Span,
    ) {
        self.emit(Constraint::Member {
            receiver,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            is_static_context: false,
            explicit_type_args,
            span,
        });
    }

    /// Like `member` but marks the constraint as a static context call
    /// (e.g., `Counter.method()` or `T.method()`). Optionally carries
    /// explicit type args for cases like `Pointer[UInt8].nullPointer()`.
    pub fn member_static(
        &mut self,
        receiver: TyVar,
        name: &str,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        is_call: bool,
        explicit_type_args: Vec<kestrel_hir::ty::HirTy>,
        span: Span,
    ) {
        self.emit(Constraint::Member {
            receiver,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            is_static_context: true,
            explicit_type_args,
            span,
        });
    }

    pub fn call(
        &mut self,
        callee: TyVar,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        span: Span,
    ) {
        self.emit(Constraint::Call {
            callee,
            args,
            result,
            expr,
            span,
        });
    }

    pub fn overloaded_call(
        &mut self,
        candidates: Vec<Entity>,
        type_args: Vec<kestrel_hir::ty::HirTy>,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        span: Span,
    ) {
        self.emit(Constraint::OverloadedCall {
            candidates,
            type_args,
            args,
            result,
            expr,
            span,
        });
    }

    /// Emit a constraint that reduces a TypeAlias TyVar to its substituted
    /// definition (and emits bound obligations).
    pub fn reduce(&mut self, alias: TyVar, result: TyVar, span: Span) {
        self.emit(Constraint::Reduce {
            alias,
            result,
            span,
        });
    }

    pub fn implicit(
        &mut self,
        expected: TyVar,
        name: &str,
        args: Vec<CallArg>,
        result: TyVar,
        expr: HirExprId,
        is_call: bool,
        span: Span,
    ) {
        self.emit(Constraint::Implicit {
            expected,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            span,
        });
    }
}
