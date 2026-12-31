//! Type inference output: fully resolved types and resolution tables.
//!
//! `TypedBody` is the final output of type inference for a single body.
//! All TyVars have been resolved to `ResolvedTy`.

use crate::collections::{HashMap, HashSet};
use std::hash::Hash;

use kestrel_ast::arena::Idx;
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::body::HirExprId;
use kestrel_hir::res::LocalId;

use crate::ctx::InferCtx;
use crate::error::InferError;
use crate::ty::{LiteralKind, TyKind, TySlot, TyVar};
use kestrel_ast_builder::TypeParams;
use kestrel_hir::ty::HirTy;

/// Result of type inference for a single body.
#[derive(Clone, Debug)]
pub struct TypedBody {
    /// Type of every expression.
    pub expr_types: HashMap<HirExprId, ResolvedTy>,

    /// Type of every local variable.
    pub local_types: HashMap<LocalId, ResolvedTy>,

    /// Resolved entity for MethodCall/Field expressions.
    /// Used by codegen to know which function to call.
    pub resolutions: HashMap<HirExprId, Entity>,

    /// MethodCall exprs where the call resolved through a field access.
    /// Maps expr → field entity. MIR lowering interposes a field projection
    /// before the call so the receiver is the field value, not `self`.
    pub field_subscripts: HashMap<HirExprId, Entity>,

    /// Promotion info for expressions that need wrapping.
    /// Codegen inserts FromValue.from() calls at these sites.
    pub promotions: HashMap<HirExprId, ResolvedPromotion>,

    /// Inferred type arguments for generic calls.
    pub type_args: HashMap<HirExprId, Vec<ResolvedTy>>,

    /// Errors accumulated during inference.
    pub errors: Vec<InferError>,

    /// Human-readable error descriptions with resolved types.
    pub error_details: Vec<String>,

    /// If this body has an opaque return type (`some P`), the resolved
    /// concrete type that the body's return expressions unified to.
    /// Used by MIR lowering to substitute the opaque type with concrete.
    pub opaque_concrete_type: Option<ResolvedTy>,

    /// `Indirection`-peel plan for member-access exprs that resolved through a
    /// smart-pointer's pointee (`wrapper.m` → `wrapper.value.m`). The
    /// `Vec` is the peel CHAIN, outer→inner, for nested wrappers
    /// (`RcBox[Pointer[T]]`). MIR lowering replays it: project the receiver
    /// through each level's `value` accessor before the member access.
    /// Single source of truth — MIR never re-derives the peel (mirrors
    /// `resolutions` / `ClosureCaptures`).
    pub indirection_peels: HashMap<HirExprId, Vec<IndirectionPeel>>,

    /// `Indirection`-peel chain per call ARGUMENT bound to a view param
    /// (`takes(xs)` with `takes(xs: &Slice[T])`, `xs: Array[T]`). MIR passes
    /// the chain's last pointee view instead of the argument itself.
    pub arg_indirection_peels: HashMap<HirExprId, Vec<IndirectionPeel>>,

    /// Accepted CROSS-kind closure coercions: `expr → (source kind, target
    /// kind)`. Only cells where the two kinds DIFFER are recorded, and the
    /// source value's own type is never re-labelled (`expr_types[expr]` still
    /// reports the source kind — `escaping → normal` must not turn a shared
    /// handle into a bitwise-copyable view). NOTE: currently recorded but
    /// unconsumed — mir-lower derives the representation conversions from the
    /// value/slot types (see `InferCtx::kind_coercions`); this map is the
    /// audit trail of the solver's passing-table decisions.
    pub kind_coercions: HashMap<HirExprId, (kestrel_ast::FnTypeKind, kestrel_ast::FnTypeKind)>,

    /// A method call that calls a field's value (`s.callback(x)`): the type
    /// of the value called (a function, or a subscriptable value).
    pub field_callee_types: HashMap<HirExprId, ResolvedTy>,

    /// `for` loops whose iterable is already an `Iterator`: the loop's
    /// `Iterable.iter()` protocol call (keyed by its expr id) is not made —
    /// the iterable itself is CONSUMED as the loop's iterator. Decided once
    /// by inference; the move checker and MIR lowering both read it.
    pub direct_iterators: HashSet<HirExprId>,

    /// Calls `f(x)` on a value whose type conforms to a calling protocol
    /// (`Callable` / `MutatingCallable` / `ConsumingCallable`): the tagged
    /// requirement to call. MIR lowering packs the arguments into the `Args`
    /// tuple and calls it as a witness.
    pub callable_calls: HashMap<HirExprId, Entity>,

    /// Arguments of a `callable_calls` call that fill a `&T` /
    /// `&mutating T` `Args` slot (a borrowed or `mutating` parameter): MIR
    /// borrows the argument's place into the tuple, mutably when `true`.
    pub callable_ref_args: HashMap<HirExprId, bool>,

    /// Values coerced to a `&T` type: what fills a `&T` field or payload, or
    /// is returned as `&T`. The slot keeps a reference, so a value that isn't
    /// one already (`View(r: k)`) is borrowed in place. A call's `&T`
    /// parameters aren't here: they are typed as `T` (`AstParam::by_ref`).
    pub ref_slot_values: HashSet<HirExprId>,

    /// Arguments of a `callable_calls` call that are already references
    /// and fill a `&T` / `&mutating T` `Args` slot: MIR passes the borrow
    /// into the tuple instead of decaying it to a copy.
    pub callable_ref_passthrough: HashSet<HirExprId>,

    /// Subscript / computed-property reads that lend a MUTABLE place: a
    /// value returned as `&mutating T` (`func f(mutating xs: [T]) ->
    /// &mutating T { xs(0) }`). Inference types them `&mutating T`; MIR
    /// lowering calls the member's `mutating ref` accessor for them.
    pub mutating_lends: HashSet<HirExprId>,
    /// Expressions of type `Optional[&T]` whose value decays to `Optional[T]`:
    /// bound initializers (`let f = b.first`) and operator receivers
    /// (`xs.first() ?? 0`). MIR copies the payload out wherever the
    /// expression is lowered, through `@builtin(.DecayOptionalRef)`.
    pub optional_ref_decays: HashSet<HirExprId>,
    /// Calls whose callee returns a ref ONCE INSTANTIATED (value: mutating),
    /// including generic returns that only become refs through their type
    /// arguments (`-> I.Ref` at `I.Ref = &T`, `-> T` at `T = &U`). A
    /// declared `-> &T` is covered too. MIR lowering reads this as the
    /// call's return convention; the declared signature alone can't say.
    pub ref_return_calls: HashMap<HirExprId, bool>,
    /// Existential conversions at check leaves: `expr` (of type `from`)
    /// becomes the existential `to` by the recorded rule. MIR lowering emits
    /// them from here and never re-derives one (existentials design §4).
    pub existential_conversions: HashMap<HirExprId, ExistentialConversion>,

    /// Every `is T` pattern, with the type of the value it tests (an
    /// existential box when well-typed; analyzers report E152 otherwise).
    pub type_tests: HashMap<kestrel_hir::body::HirPatId, ResolvedTy>,

    /// Every literal and range pattern, with the type of the value it
    /// matches, so analyzers range-check pattern literals (E120, E121)
    /// exactly as they check expression literals.
    pub literal_pat_types: HashMap<kestrel_hir::body::HirPatId, ResolvedTy>,
    /// `.Case` patterns → the type of the value they match. The pattern names
    /// its enum only through this, so tools need it to find the case.
    pub implicit_variant_types: HashMap<kestrel_hir::body::HirPatId, ResolvedTy>,

    /// The mode each `?.` bind settled on, keyed by its scrutinee
    /// `ProtocolCall` (optional-chaining design §2). Overrides the
    /// provisional requirement HIR lowering tagged; MIR lowering and the
    /// analyzers read it through `chain_requirement`.
    pub chain_modes: HashMap<HirExprId, ChainMode>,
}

/// How a `?.` bind reaches its payload.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ChainMode {
    /// `chainBorrow`: the chain only reads the payload.
    Borrow,
    /// `chainMutate`: the chain mutates the payload of a place base.
    Mutate,
    /// `chainTake`: the base is a temporary; the chain owns its payload.
    Take,
}

impl ChainMode {
    /// The `@builtin`-tagged `OptionalChain` requirement this mode calls.
    pub fn requirement(self) -> kestrel_hir::Builtin {
        match self {
            ChainMode::Borrow => kestrel_hir::Builtin::OptionalChainBorrowMethod,
            ChainMode::Mutate => kestrel_hir::Builtin::OptionalChainMutateMethod,
            ChainMode::Take => kestrel_hir::Builtin::OptionalChainTakeMethod,
        }
    }

    /// The mode a bind's provisional requirement (HIR lowering's pick) names.
    pub fn of_requirement(builtin: kestrel_hir::Builtin) -> Option<ChainMode> {
        [ChainMode::Borrow, ChainMode::Mutate, ChainMode::Take]
            .into_iter()
            .find(|m| m.requirement() == builtin)
    }
}

impl TypedBody {
    /// The requirement a `?.` bind really calls once inference settled its
    /// mode (`chainBorrow` may become `chainMutate`); `None` for any other
    /// expression.
    pub fn chain_requirement(&self, expr: HirExprId) -> Option<kestrel_hir::Builtin> {
        self.chain_modes.get(&expr).map(|m| m.requirement())
    }
}

/// How a value becomes an existential (existentials design §4).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ConversionKind {
    /// A sized `T` is boxed: `B[T].init(consuming:)`, then unsized.
    Box,
    /// `B[T]` widens to `B[rawany P]` in place; no allocation.
    Unsize,
    /// `B[rawany Q]` becomes `B[rawany P]` for a `P` that `Q` implies; the
    /// table pointer moves to the parent table.
    Upcast,
    /// An erased closure (`any (A) -> R`) lent as a frame view `(A) -> R`:
    /// a view closure whose one capture borrows the handle and calls
    /// through it. Here `to` is the function type, not an existential.
    View,
}

/// One accepted existential conversion, fully resolved.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExistentialConversion {
    pub kind: ConversionKind,
    /// The expression's own type.
    pub from: ResolvedTy,
    /// The existential it becomes (`B[rawany P]`).
    pub to: ResolvedTy,
}

/// One level of an `Indirection` member peel: the pointee accessors the
/// wrapper at this level lends through. `mut_method` is `None` when the wrapper
/// is `Indirection` but not `MutableIndirection` (read-only) — a write through
/// it is the `indirection_no_mutating_accessor` error.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct IndirectionPeel {
    /// `Indirection.value`'s `ref` requirement — yields `&Target` for reads,
    /// dispatched through the wrapper's witness.
    pub read_method: Entity,
    /// `MutableIndirection.value`'s `mutating ref` — yields `&mutating
    /// Target` for writes / RMW / mutating-method receivers; `None` if the
    /// wrapper is read-only.
    pub mut_method: Option<Entity>,
    /// The concrete pointee type (`Indirection.Target`) at this level. MIR
    /// builds the `&Target` / `&mutating Target` result type of the accessor
    /// call from this, and projects the member off it.
    pub target: ResolvedTy,
}

/// Manual Hash: hash each map as sorted (key, value) pairs for determinism.
///
/// This hash is `InferBody`'s whole change signal: hECS backdates the memo when
/// the fingerprint is unchanged, and dependents (including the query that
/// accumulates the diagnostics) then keep their cached results. So it must
/// cover **every** field — the destructuring below has no `..`, so adding a
/// field to `TypedBody` without hashing it is a compile error (audit F19).
impl Hash for TypedBody {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        let TypedBody {
            expr_types,
            local_types,
            resolutions,
            field_subscripts,
            promotions,
            type_args,
            errors,
            error_details,
            opaque_concrete_type,
            indirection_peels,
            arg_indirection_peels,
            kind_coercions,
            field_callee_types,
            direct_iterators,
            callable_calls,
            callable_ref_args,
            ref_slot_values,
            callable_ref_passthrough,
            mutating_lends,
            optional_ref_decays,
            ref_return_calls,
            existential_conversions,
            type_tests,
            literal_pat_types,
            implicit_variant_types,
            chain_modes,
        } = self;
        hash_sorted(expr_types, state);
        hash_sorted(local_types, state);
        hash_sorted(resolutions, state);
        hash_sorted(field_subscripts, state);
        hash_sorted(promotions, state);
        hash_sorted(type_args, state);
        errors.hash(state);
        error_details.hash(state);
        opaque_concrete_type.hash(state);
        hash_sorted(indirection_peels, state);
        hash_sorted(arg_indirection_peels, state);
        hash_sorted(kind_coercions, state);
        hash_sorted(field_callee_types, state);
        hash_sorted(callable_calls, state);
        hash_sorted(callable_ref_args, state);
        let mut passthrough: Vec<_> = callable_ref_passthrough.iter().map(|e| e.raw()).collect();
        passthrough.sort_unstable();
        passthrough.hash(state);
        let mut borrows: Vec<_> = ref_slot_values.iter().map(|e| e.raw()).collect();
        borrows.sort_unstable();
        borrows.hash(state);
        let mut direct: Vec<_> = direct_iterators.iter().map(|e| e.raw()).collect();
        direct.sort_unstable();
        direct.hash(state);
        let mut lends: Vec<_> = mutating_lends.iter().map(|e| e.raw()).collect();
        lends.sort_unstable();
        lends.hash(state);
        let mut decays: Vec<_> = optional_ref_decays.iter().map(|e| e.raw()).collect();
        decays.sort_unstable();
        decays.hash(state);
        hash_sorted(ref_return_calls, state);
        hash_sorted(existential_conversions, state);
        hash_sorted(type_tests, state);
        hash_sorted(literal_pat_types, state);
        hash_sorted(implicit_variant_types, state);
        hash_sorted(chain_modes, state);
    }
}

/// Hash an `Idx`-keyed map in key order (`Idx` has no `Ord`, so sort by raw
/// index). The length prefix keeps adjacent maps from aliasing.
fn hash_sorted<T, V: Hash, H: std::hash::Hasher>(map: &HashMap<Idx<T>, V>, state: &mut H) {
    let mut pairs: Vec<_> = map.iter().collect();
    pairs.sort_by_key(|(k, _)| k.raw());
    pairs.len().hash(state);
    for (k, v) in pairs {
        k.raw().hash(state);
        v.hash(state);
    }
}

/// A fully resolved type (no TyVars).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ResolvedTy {
    Named {
        entity: Entity,
        args: Vec<ResolvedTy>,
    },
    Param {
        entity: Entity,
    },
    /// Abstract `Self` inside `extend P` / `protocol P`. Preserved through
    /// inference output so MIR receives `MirTy::SelfType` and monomorphization
    /// substitutes it with the caller's concrete self type.
    SelfType {
        entity: Entity,
    },
    /// Abstract associated-type projection: `base.assoc` (e.g. `I.Item`).
    /// Preserved so MIR lowering can build `MirTy::AssociatedProjection`
    /// with the correct base instead of defaulting to `SelfType`.
    AssocProjection {
        base: Box<ResolvedTy>,
        assoc: Entity,
    },
    Tuple(Vec<ResolvedTy>),
    Function {
        /// The closure tier (`escaping (T) -> R`). Participates in the derived
        /// `Eq`/`Hash`, so witness/conformance signature matching is
        /// kind-EXACT: a `func f(cb: escaping () -> ())` requirement is not
        /// witnessed by a `func f(cb: () -> ())` impl.
        kind: kestrel_ast::FnTypeKind,
        params: Vec<ResolvedTy>,
        /// Parallel to `params`; carries the `mutating` convention to MIR.
        conventions: Vec<kestrel_ast::ParamConvention>,
        ret: Box<ResolvedTy>,
    },
    /// A closure literal's own type (see `TyKind::Closure`). `sig` is a
    /// `Function`; `args` are the owner's generic params as seen here (the
    /// identity inside the owner, substituted through an opaque return).
    Closure {
        owner: Entity,
        expr: kestrel_hir::body::HirExprId,
        sig: Box<ResolvedTy>,
        owned: bool,
        args: Vec<(Entity, ResolvedTy)>,
    },
    /// The raw existential `any P and Q` — a box's payload type. Bounds in
    /// canonical order with their type args; `bindings` pins associated types.
    RawExistential {
        bounds: Vec<(Entity, Vec<ResolvedTy>)>,
        bindings: Vec<(Entity, ResolvedTy)>,
    },
    /// Opaque return type from a call to a function with `some P` return.
    /// Preserved through inference output so MIR lowering can resolve it
    /// to the concrete type by querying InferBody on the origin.
    /// `not_copyable` mirrors an `and not Copyable` bound on the origin —
    /// the analyze move checker treats the value as move-only.
    Opaque {
        origin: Entity,
        bounds: Vec<(Entity, Vec<ResolvedTy>)>,
        /// Pinned associated types (`some (A) -> R` pins `Args` / `Result`).
        bindings: Vec<(Entity, ResolvedTy)>,
        origin_args: Vec<ResolvedTy>,
        index: u32,
        not_copyable: bool,
    },
    /// Second-class reference `&T` / `&mutating T` — a ret_borrow call
    /// result's expression type. MIR lowering PEELS it (a ref-typed value
    /// registers as a @guaranteed pointee value), so consumers must not key
    /// place-ness on this alone: the callee's `CallableRefReturn` is ground
    /// truth (solver ordering can pin a result var to the pointee first).
    Ref {
        pointee: Box<ResolvedTy>,
        mutating: bool,
    },
    Never,
    Error,
}

/// Resolved promotion info (no TyVars).
#[derive(Clone, Debug, Hash)]
pub struct ResolvedPromotion {
    pub method: Entity,
    pub target: ResolvedTy,
    /// A `DecaysFrom` conversion of an argument to a borrowed param
    /// (`see(x: String)` given a slice): the copy a `&View` param would
    /// avoid. The `view_conversion` lint reports it.
    pub borrowed_view: bool,
}

/// Resolve a TyVar into a fully concrete ResolvedTy.
/// Unresolved TyVars default to Error (shouldn't happen after solving).
/// Resolve each pending peel chain's pointee types for MIR.
fn resolve_peels(
    ctx: &InferCtx<'_>,
    peels: &HashMap<HirExprId, Vec<crate::ctx::PendingPeel>>,
) -> HashMap<HirExprId, Vec<IndirectionPeel>> {
    peels
        .iter()
        .map(|(&expr, chain)| {
            let resolved = chain
                .iter()
                .map(|p| IndirectionPeel {
                    read_method: p.read_method,
                    mut_method: p.mut_method,
                    target: resolve_to_concrete(ctx, p.target_tv),
                })
                .collect();
            (expr, resolved)
        })
        .collect()
}

fn resolve_to_concrete(ctx: &InferCtx<'_>, tv: TyVar) -> ResolvedTy {
    let resolved = ctx.resolve(tv);
    match &ctx.types[resolved.0 as usize] {
        TySlot::Resolved(kind) => kind_to_resolved(ctx, kind),
        TySlot::Unresolved { .. } => ResolvedTy::Error,
        TySlot::Redirect(_) => unreachable!("resolve() follows redirects"),
    }
}

/// Convert a TyKind to a ResolvedTy, recursively resolving any TyVar args.
///
/// ResolvedTy is what downstream consumers (MIR, codegen) see. It keeps a
/// single `Named` variant because downstream already dispatches via NodeKind.
/// A leftover `TypeAlias` or `AssocProjection` indicates inference couldn't
/// reduce/resolve it — those surface as Error so consumers don't see ambiguous types.
fn kind_to_resolved(ctx: &InferCtx<'_>, kind: &TyKind) -> ResolvedTy {
    match kind {
        TyKind::Closure {
            owner,
            expr,
            sig,
            owned,
        } => ResolvedTy::Closure {
            owner: *owner,
            expr: *expr,
            sig: Box::new(kind_to_resolved(ctx, sig)),
            owned: *owned,
            // Inside its owner the closure is generic over the owner's own
            // params; an opaque return substitutes them for each caller.
            args: crate::opaque::origin_type_params(ctx.query_ctx, *owner, ctx.root)
                .into_iter()
                .map(|entity| (entity, ResolvedTy::Param { entity }))
                .collect(),
        },
        TyKind::Struct { entity, args }
        | TyKind::Enum { entity, args }
        | TyKind::Protocol { entity, args } => ResolvedTy::Named {
            entity: *entity,
            args: args
                .iter()
                .map(|&tv| resolve_to_concrete(ctx, tv))
                .collect(),
        },
        TyKind::TypeAlias { entity, args } => ResolvedTy::Named {
            entity: *entity,
            args: args
                .iter()
                .map(|&tv| resolve_to_concrete(ctx, tv))
                .collect(),
        },
        TyKind::Param { entity } => ResolvedTy::Param { entity: *entity },
        TyKind::SelfType { entity } => ResolvedTy::SelfType { entity: *entity },
        TyKind::AssocProjection { base, assoc } => ResolvedTy::AssocProjection {
            base: Box::new(resolve_to_concrete(ctx, *base)),
            assoc: *assoc,
        },
        TyKind::Tuple(elems) => ResolvedTy::Tuple(
            elems
                .iter()
                .map(|&tv| resolve_to_concrete(ctx, tv))
                .collect(),
        ),
        TyKind::Function {
            kind,
            params,
            conventions,
            ret,
        } => ResolvedTy::Function {
            kind: *kind,
            params: params
                .iter()
                .map(|&tv| resolve_to_concrete(ctx, tv))
                .collect(),
            conventions: conventions.clone(),
            ret: Box::new(resolve_to_concrete(ctx, *ret)),
        },
        TyKind::Opaque {
            origin,
            bounds,
            bindings,
            origin_args,
            index,
            not_copyable,
        } => ResolvedTy::Opaque {
            origin: *origin,
            not_copyable: *not_copyable,
            bindings: bindings
                .iter()
                .map(|&(e, tv)| (e, resolve_to_concrete(ctx, tv)))
                .collect(),
            bounds: bounds
                .iter()
                .map(|(e, args)| {
                    (
                        *e,
                        args.iter()
                            .map(|&tv| resolve_to_concrete(ctx, tv))
                            .collect(),
                    )
                })
                .collect(),
            origin_args: origin_args
                .iter()
                .map(|&tv| resolve_to_concrete(ctx, tv))
                .collect(),
            index: *index,
        },
        TyKind::Ref { pointee, mutating } => ResolvedTy::Ref {
            pointee: Box::new(resolve_to_concrete(ctx, *pointee)),
            mutating: *mutating,
        },
        TyKind::RawExistential { bounds, bindings } => ResolvedTy::RawExistential {
            bounds: bounds
                .iter()
                .map(|(e, args)| {
                    (
                        *e,
                        args.iter()
                            .map(|&tv| resolve_to_concrete(ctx, tv))
                            .collect(),
                    )
                })
                .collect(),
            bindings: bindings
                .iter()
                .map(|&(assoc, tv)| (assoc, resolve_to_concrete(ctx, tv)))
                .collect(),
        },
        TyKind::Never => ResolvedTy::Never,
        TyKind::Error => ResolvedTy::Error,
    }
}

/// Build the final TypedBody from the completed InferCtx.
pub fn build_result(ctx: &InferCtx<'_>) -> TypedBody {
    let mut expr_types: HashMap<HirExprId, ResolvedTy> = ctx
        .expr_types
        .iter()
        .map(|(&id, &tv)| (id, resolve_to_concrete(ctx, tv)))
        .collect();
    // A converted view's expression whose type the conversion target pinned
    // (`let s: String = t.trimmed()` links the call's result to `String`
    // before its ref return is known) still yields the view's ref: the
    // conversion is applied on top of it, like any promotion.
    for (id, info) in &ctx.promotions {
        let Some(view) = info.view else { continue };
        let target = resolve_to_concrete(ctx, info.target_ty);
        if let Some(ty) = expr_types.get_mut(id)
            && *ty == target
        {
            *ty = ResolvedTy::Ref {
                pointee: Box::new(resolve_to_concrete(ctx, view)),
                mutating: false,
            };
        }
    }

    let local_types = ctx
        .local_types
        .iter()
        .map(|(&id, &tv)| (id, resolve_to_concrete(ctx, tv)))
        .collect();

    let resolutions = ctx.resolutions.clone();

    let promotions = ctx
        .promotions
        .iter()
        .map(|(&id, info)| {
            (
                id,
                ResolvedPromotion {
                    method: info.method,
                    target: resolve_to_concrete(ctx, info.target_ty),
                    borrowed_view: ctx.borrowed_decay_args.contains(&id),
                },
            )
        })
        .collect();

    let type_args = ctx
        .type_args
        .iter()
        .map(|(&id, tvs)| {
            (
                id,
                tvs.iter().map(|&tv| resolve_to_concrete(ctx, tv)).collect(),
            )
        })
        .collect();

    // If this body has an opaque return type, resolve the concrete TyVar
    let opaque_concrete_type = ctx
        .opaque_return
        .as_ref()
        .map(|info| resolve_to_concrete(ctx, info.concrete_tv));

    TypedBody {
        expr_types,
        local_types,
        resolutions,
        field_subscripts: ctx.field_subscripts.clone(),
        field_callee_types: ctx
            .field_callee_types
            .iter()
            .map(|(&id, &tv)| (id, resolve_to_concrete(ctx, tv)))
            .collect(),
        promotions,
        type_args,
        errors: ctx.errors.clone(),
        error_details: ctx.error_details.clone(),
        opaque_concrete_type,
        indirection_peels: resolve_peels(ctx, &ctx.indirection_peels),
        arg_indirection_peels: resolve_peels(ctx, &ctx.arg_indirection_peels),
        kind_coercions: ctx.kind_coercions.clone(),
        direct_iterators: ctx.direct_iterators.clone(),
        callable_calls: ctx.callable_calls.clone(),
        callable_ref_args: ctx.callable_ref_args.clone(),
        ref_slot_values: ctx.ref_slot_values.clone(),
        callable_ref_passthrough: ctx.callable_ref_passthrough.clone(),
        mutating_lends: ctx.mutating_lends.clone(),
        optional_ref_decays: ctx.optional_ref_decays.clone(),
        ref_return_calls: ctx
            .call_return_tvs
            .iter()
            .filter_map(|(&expr, &tv)| match resolve_to_concrete(ctx, tv) {
                ResolvedTy::Ref { mutating, .. } => Some((expr, mutating)),
                _ => None,
            })
            .collect(),
        existential_conversions: ctx
            .existential_conversions
            .iter()
            .map(|(&expr, c)| {
                (
                    expr,
                    ExistentialConversion {
                        kind: c.kind,
                        from: resolve_to_concrete(ctx, c.from),
                        to: resolve_to_concrete(ctx, c.to),
                    },
                )
            })
            .collect(),
        type_tests: ctx
            .type_tests
            .iter()
            .map(|(&pat, &tv)| (pat, resolve_to_concrete(ctx, tv)))
            .collect(),
        literal_pat_types: ctx
            .literal_pats
            .iter()
            .map(|(&pat, &tv)| (pat, resolve_to_concrete(ctx, tv)))
            .collect(),
        implicit_variant_types: ctx
            .implicit_variants
            .iter()
            .map(|(&pat, &tv)| (pat, resolve_to_concrete(ctx, tv)))
            .collect(),
        chain_modes: ctx.chain_modes.clone(),
    }
}

/// Describe a TyVar as a short type name string (for diagnostics).
pub(crate) fn describe_tyvar(ctx: &InferCtx<'_>, tv: TyVar) -> String {
    let resolved = ctx.resolve(tv);
    match &ctx.types[resolved.0 as usize] {
        TySlot::Resolved(kind) => describe_tykind(ctx, kind),
        TySlot::Unresolved { literal: Some(lit) } => literal_kind_name(*lit).into(),
        // An open var prints `_` — never `?` (bidi design §10).
        TySlot::Unresolved { literal: None } | TySlot::Redirect(_) => "_".into(),
    }
}

/// Human-readable name for a literal kind (used when the TyVar never got a concrete type).
fn literal_kind_name(lit: LiteralKind) -> &'static str {
    match lit {
        LiteralKind::Integer => "integer literal",
        LiteralKind::Float => "float literal",
        LiteralKind::String => "string literal",
        LiteralKind::Bool => "bool literal",
        LiteralKind::Char => "char literal",
        LiteralKind::Null => "null literal",
        LiteralKind::Array => "array literal",
        LiteralKind::Dictionary => "dictionary literal",
        LiteralKind::StringInterpolation => "string interpolation",
    }
}

/// Describe a TyKind as a short type name string.
fn describe_tykind(ctx: &InferCtx<'_>, kind: &TyKind) -> String {
    if let Some(existential) = describe_existential(ctx, kind) {
        return existential;
    }
    match kind {
        // Named by what it is called as: `some (Int64) -> Int64`.
        TyKind::Closure { sig, .. } => {
            let TyKind::Function {
                kind, params, ret, ..
            } = sig.as_ref()
            else {
                return "some ?".into();
            };
            let p: Vec<_> = params.iter().map(|&tv| describe_tyvar(ctx, tv)).collect();
            format!(
                "{}({}) -> {}",
                kind.some_prefix(),
                p.join(", "),
                describe_tyvar(ctx, *ret)
            )
        },
        TyKind::Struct { entity, args }
        | TyKind::Enum { entity, args }
        | TyKind::Protocol { entity, args }
        | TyKind::TypeAlias { entity, args } => {
            let name = ctx
                .query_ctx
                .get::<kestrel_ast_builder::Name>(*entity)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| {
                    // Show NodeKind + entity for unnamed entities
                    let kind = ctx
                        .query_ctx
                        .get::<kestrel_ast_builder::NodeKind>(*entity)
                        .map(|k| format!("{:?}", k))
                        .unwrap_or_else(|| "?".into());
                    format!("{}({:?})", kind, entity)
                });
            let shown = &args[..written_arg_count(ctx, *entity, args)];
            if shown.is_empty() {
                name
            } else {
                let arg_strs: Vec<_> = shown.iter().map(|&tv| describe_tyvar(ctx, tv)).collect();
                format!("{}[{}]", name, arg_strs.join(", "))
            }
        },
        TyKind::Param { entity } => ctx
            .query_ctx
            .get::<kestrel_ast_builder::Name>(*entity)
            .map(|n| n.0.clone())
            .unwrap_or("Param".into()),
        TyKind::SelfType { .. } => "Self".into(),
        TyKind::AssocProjection { base, assoc } => {
            let base_str = describe_tyvar(ctx, *base);
            let assoc_name = ctx
                .query_ctx
                .get::<kestrel_ast_builder::Name>(*assoc)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| format!("{:?}", assoc));
            format!("{}.{}", base_str, assoc_name)
        },
        TyKind::Ref { pointee, mutating } => {
            let prefix = if *mutating { "&mutating " } else { "&" };
            format!("{prefix}{}", describe_tyvar(ctx, *pointee))
        },
        TyKind::Tuple(elems) => {
            if elems.is_empty() {
                "()".into()
            } else {
                let strs: Vec<_> = elems.iter().map(|&tv| describe_tyvar(ctx, tv)).collect();
                format!("({})", strs.join(", "))
            }
        },
        TyKind::Function {
            kind, params, ret, ..
        } => {
            let p: Vec<_> = params.iter().map(|&tv| describe_tyvar(ctx, tv)).collect();
            // `FnTypeKind::prefix()` is the single source of truth for the
            // rendered keyword (empty for `Normal`).
            format!(
                "{}({}) -> {}",
                kind.prefix(),
                p.join(", "),
                describe_tyvar(ctx, *ret)
            )
        },
        TyKind::Opaque {
            bounds,
            not_copyable,
            ..
        } => {
            let suffix = if *not_copyable {
                " and not Copyable"
            } else {
                ""
            };
            if bounds.is_empty() {
                format!("some ?{suffix}")
            } else {
                let bound_names: Vec<String> = bounds
                    .iter()
                    .map(|(e, _)| {
                        ctx.query_ctx
                            .get::<kestrel_ast_builder::Name>(*e)
                            .map(|n| n.0.clone())
                            .unwrap_or_else(|| format!("{:?}", e))
                    })
                    .collect();
                format!("some {}{suffix}", bound_names.join(" and "))
            }
        },
        TyKind::RawExistential { bounds, bindings } => {
            format!(
                "rawany {}",
                describe_existential_bounds(ctx, bounds, bindings)
            )
        },
        TyKind::Never => "Never".into(),
        // The `Error` absorber is an internal placeholder, not a type the
        // user wrote: print it like an open var. It can't be suppressed
        // instead — `InferCtx::poison` makes `Error` without a diagnostic, so
        // an error mentioning it may be the only one (bidi design §10, P0c).
        TyKind::Error => "_".into(),
    }
}

/// How many of `entity`'s `args` a diagnostic shows: trailing args equal to
/// their param's declared default are left off, the way the user writes the
/// type (`String`, not `String[SystemAllocator]`). Defaults are trailing, so
/// trimming stops at the first arg that differs from its default.
fn written_arg_count(ctx: &InferCtx<'_>, entity: Entity, args: &[TyVar]) -> usize {
    let Some(params) = ctx.query_ctx.get::<TypeParams>(entity) else {
        return args.len();
    };
    let mut count = args.len();
    while count > 0 {
        let Some(&param) = params.0.get(count - 1) else {
            break;
        };
        let default = ctx.query_ctx.query(kestrel_hir_lower::LowerTypeAnnotation {
            entity: param,
            root: ctx.root,
        });
        if !default.is_some_and(|d| tyvar_is_hir_ty(ctx, args[count - 1], &d)) {
            break;
        }
        count -= 1;
    }
    count
}

/// Whether `tv` resolved to exactly the nominal type `hir` names. Only
/// concrete struct/enum defaults compare; anything else (a default naming an
/// earlier param, a function type) is conservatively "not equal".
fn tyvar_is_hir_ty(ctx: &InferCtx<'_>, tv: TyVar, hir: &HirTy) -> bool {
    let TySlot::Resolved(kind) = ctx.slot(ctx.resolve(tv)) else {
        return false;
    };
    let ((
        TyKind::Struct { entity, args },
        HirTy::Struct {
            entity: he,
            args: hargs,
            ..
        },
    )
    | (
        TyKind::Enum { entity, args },
        HirTy::Enum {
            entity: he,
            args: hargs,
            ..
        },
    )) = (kind, hir)
    else {
        return false;
    };
    entity == he
        && args.len() == hargs.len()
        && args
            .iter()
            .zip(hargs)
            .all(|(&a, h)| tyvar_is_hir_ty(ctx, a, h))
}

/// A box over a raw existential prints the way it is written: `any P` for
/// the default box, `any[B] P` otherwise.
fn describe_existential(ctx: &InferCtx<'_>, kind: &TyKind) -> Option<String> {
    let TyKind::Struct { entity, args } = kind else {
        return None;
    };
    let payload = args.first()?;
    let TySlot::Resolved(TyKind::RawExistential { bounds, bindings }) =
        &ctx.types[ctx.resolve(*payload).0 as usize]
    else {
        return None;
    };
    let bounds = describe_existential_bounds(ctx, bounds, bindings);
    if ctx.resolver.builtin(kestrel_hir::Builtin::AnyBox) == Some(*entity) {
        return Some(format!("any {bounds}"));
    }
    let name = ctx
        .query_ctx
        .get::<kestrel_ast_builder::Name>(*entity)
        .map_or_else(|| "?".to_string(), |n| n.0.clone());
    Some(format!("any[{name}] {bounds}"))
}

/// `P and Q[Item = Int64]`: each bound, with the associated types it pins.
pub(crate) fn describe_existential_bounds(
    ctx: &InferCtx<'_>,
    bounds: &[(Entity, Vec<TyVar>)],
    bindings: &[(Entity, TyVar)],
) -> String {
    let name_of = |e: Entity| {
        ctx.query_ctx
            .get::<kestrel_ast_builder::Name>(e)
            .map_or_else(|| format!("{e:?}"), |n| n.0.clone())
    };
    let parts: Vec<String> = bounds
        .iter()
        .map(|(protocol, args)| {
            let mut inner: Vec<String> = args.iter().map(|&tv| describe_tyvar(ctx, tv)).collect();
            inner.extend(
                bindings
                    .iter()
                    .filter(|(assoc, _)| ctx.query_ctx.parent_of(*assoc) == Some(*protocol))
                    .map(|&(assoc, tv)| {
                        format!("{} = {}", name_of(assoc), describe_tyvar(ctx, tv))
                    }),
            );
            if inner.is_empty() {
                name_of(*protocol)
            } else {
                format!("{}[{}]", name_of(*protocol), inner.join(", "))
            }
        })
        .collect();
    parts.join(" and ")
}

/// Build a human-readable error description with resolved types.
///
/// Callers must invoke this *at error-report time*, before cascade-suppression
/// poisoning rewrites any of the referenced TyVars to `TyKind::Error`. See
/// `InferCtx::report_error` for the standard entry point.
pub(crate) fn describe_error(ctx: &InferCtx<'_>, err: &InferError) -> String {
    match err {
        InferError::TypeMismatch { expected, got, .. } => {
            format!(
                "expected {} got {}",
                describe_tyvar(ctx, *expected),
                describe_tyvar(ctx, *got)
            )
        },
        InferError::OptionalChainNotConforming { ty, .. } => describe_tyvar(ctx, *ty),
        InferError::PipeFixIt { message, .. } => message.clone(),
        InferError::DoesNotConform {
            ty,
            protocol,
            protocol_args,
            ..
        } => {
            let ty_name = describe_tyvar(ctx, *ty);
            let mut proto_name = ctx
                .query_ctx
                .get::<kestrel_ast_builder::Name>(*protocol)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| format!("{:?}", protocol));
            // `Int8 !: Convertible[Int8]`, not the misleading `Int8 !:
            // Convertible` (Int8 does conform — just not with this arg).
            if !protocol_args.is_empty() {
                let args: Vec<String> = protocol_args
                    .iter()
                    .map(|&a| describe_tyvar(ctx, a))
                    .collect();
                proto_name = format!("{proto_name}[{}]", args.join(", "));
            }
            // Static failures get a "because" detail — deep in generic
            // instantiation chains the bare `T !: Static` is miserable.
            if let Some(hint) = describe_lossy_conversion(ctx, *ty, *protocol, protocol_args) {
                return format!("{} !: {} ({})", ty_name, proto_name, hint);
            }
            if let Some(hint) = describe_operator_hook(ctx, *ty, *protocol) {
                return format!("{} !: {} ({})", ty_name, proto_name, hint);
            }
            if let Some(why) = describe_static_failure(ctx, *ty, *protocol)
                .or_else(|| describe_unsized_value(ctx, *ty, *protocol))
                .or_else(|| describe_sized_failure(ctx, *ty, *protocol))
            {
                return format!("{} !: {} ({})", ty_name, proto_name, why);
            }
            // A ref TYPE ARGUMENT conforms to exactly what `extend &T: P`
            // declares — when none does, a bare `&T !: P` reads like the
            // pointee is at fault, so name the actual rule.
            if matches!(
                ctx.slot(ctx.resolve(*ty)),
                crate::ty::TySlot::Resolved(TyKind::Ref { .. })
            ) {
                return format!(
                    "{} !: {} (a reference satisfies only the protocols declared by an \
                     `extend &T:` / `extend &mutating T:` extension)",
                    ty_name, proto_name
                );
            }
            format!("{} !: {}", ty_name, proto_name)
        },
        InferError::NoMember {
            receiver,
            name,
            is_call,
            searched_pointee,
            ..
        } => {
            // Wording mirrors lib1: delegating-init misses say "no method
            // 'init' on type 'T'", while all other member misses (regular
            // method calls, field/property access) say "no member 'X' on
            // type 'T'". The init wording is special-cased because lib1's
            // `resolve_delegating_init` path produced its own diagnostic.
            if name == "subscript" {
                return format!(
                    "no matching subscript on type '{}'",
                    describe_tyvar(ctx, *receiver)
                );
            }
            let kind = if *is_call && name == "init" {
                "method"
            } else {
                "member"
            };
            let pointee = searched_pointee
                .map(|p| format!(" or its pointee '{}'", describe_tyvar(ctx, p)))
                .unwrap_or_default();
            format!(
                "no {} '{}' on type '{}'{}",
                kind,
                name,
                describe_tyvar(ctx, *receiver),
                pointee
            )
        },
        InferError::AmbiguousMember { receiver, name, .. } => match receiver {
            Some(recv) => format!("{}.{} ambiguous", describe_tyvar(ctx, *recv), name),
            // Receiver-less (overloaded free-function call): no receiver type to
            // name — rendering the synthetic placeholder produced "Error.f
            // ambiguous" (#210).
            None => format!("multiple candidates for '{}'", name),
        },
        InferError::MemberNotVisible { receiver, name, .. } => {
            format!("{}.{} not visible", describe_tyvar(ctx, *receiver), name)
        },
        InferError::SugarOnlyMember { receiver, name, .. } => {
            format!("{}.{} is sugar-only", describe_tyvar(ctx, *receiver), name)
        },
        InferError::MemberIsStatic { receiver, name, .. } => {
            format!(
                "'{}' is a static member of '{}' and cannot be used on an instance",
                name,
                describe_tyvar(ctx, *receiver)
            )
        },
        InferError::NoAssociatedType {
            container, name, ..
        } => {
            format!("{}.{} no assoc type", describe_tyvar(ctx, *container), name)
        },
        InferError::ImplicitMemberNotFound { expected, name, .. } => {
            format!(".{} not found on {}", name, describe_tyvar(ctx, *expected))
        },
        InferError::InfiniteType { .. } => "infinite type".into(),
        InferError::FromHir { .. } => "from-hir".into(),
        InferError::ArgCountMismatch { expected, got, .. } => {
            format!("expected {} argument(s), got {}", expected, got)
        },
        InferError::LabelMismatch { expected, got, .. } => match (expected, got) {
            (Some(e), Some(g)) => format!("expected label `{e}:`, got `{g}:`"),
            (Some(e), None) => format!("missing label `{e}:`"),
            (None, Some(g)) => format!("this argument takes no label; remove `{g}:`"),
            (None, None) => "wrong argument label".into(),
        },
        InferError::AmbiguousTrailingClosure { candidates, .. } => {
            let names: Vec<&str> = candidates
                .iter()
                .map(|l| l.as_deref().unwrap_or("_"))
                .collect();
            format!("ambiguous trailing closure: {}", names.join(", "))
        },
        InferError::InstanceMethodAsStatic { name, .. } => {
            format!("instance method '{}' cannot be called on a type", name)
        },
        InferError::TypeParamAsValue { .. } => "type parameter cannot be used as a value".into(),
        InferError::TypeMustBeKnown { member, .. } => {
            format!("type must be known to look up '{member}'")
        },
        InferError::NotDispatchable { message, .. }
        | InferError::ExistentialAccess { message, .. }
        | InferError::NotSelfConforming { message, .. } => message.clone(),
        InferError::ExistentialBoxMismatch { from, to, .. } => {
            format!("'{from}' and '{to}' use different boxes")
        },
        InferError::ExistentialBindingMismatch { assoc, actual, .. } => {
            format!("its '{assoc}' is '{actual}'")
        },
        InferError::TypeArgCountMismatch { expected, got, .. } => {
            if *got < *expected {
                format!("too few type arguments: expected {}, got {}", expected, got)
            } else {
                format!(
                    "too many type arguments: expected {}, got {}",
                    expected, got
                )
            }
        },
        InferError::NoMatchingOverload { name, .. } => {
            format!("no matching overload for '{}'", name)
        },
        InferError::MemberwiseInitArity {
            struct_name,
            expected,
            got,
            ..
        } => format!(
            "struct '{}' has {} field(s), but {} argument(s) were provided",
            struct_name, expected, got
        ),
        InferError::MemberwiseInitLabel {
            struct_name,
            expected,
            got,
            ..
        } => {
            let got_desc = got
                .as_deref()
                .map(|s| format!("'{}'", s))
                .unwrap_or_else(|| "unlabeled".into());
            format!(
                "argument for struct '{}' has {} label, but expected '{}'",
                struct_name, got_desc, expected
            )
        },
        InferError::MemberwiseInitMissing {
            struct_name, field, ..
        } => format!("missing argument for field '{field}' of struct '{struct_name}'"),
        InferError::MemberwiseInitUnexpected {
            struct_name, label, ..
        } => format!("unexpected argument {label:?} for struct '{struct_name}'"),
        InferError::ItWrongArity { expected, .. } => {
            format!(
                "implicit 'it' parameter used in {}-parameter context",
                expected
            )
        },
        InferError::LiteralNotAccepted { ty, literal, .. } => {
            format!(
                "type '{}' does not accept {}",
                describe_tyvar(ctx, *ty),
                literal_kind_name(*literal)
            )
        },
        InferError::UnresolvedTypeParam { param, .. } => {
            let Some(param) = *param else {
                return "cannot infer a type parameter of this call".into();
            };
            let name = ctx
                .query_ctx
                .get::<kestrel_ast_builder::Name>(param)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| "_".into());
            format!("cannot infer type parameter '{}'", name)
        },
        InferError::CannotInferType { .. } => "could not infer type".into(),
        InferError::TupleIndexOnNonTuple {
            receiver, index, ..
        } => format!(
            "cannot index into non-tuple type '{}' with .{}",
            describe_tyvar(ctx, *receiver),
            index
        ),
        InferError::TupleIndexOutOfBounds { arity, index, .. } => format!(
            "tuple index {} out of bounds for {}-element tuple",
            index, arity
        ),
        InferError::MemberAccessOnPrimitive { receiver, name, .. } => format!(
            "cannot access member '{}' on type '{}'",
            name,
            describe_tyvar(ctx, *receiver)
        ),
        InferError::MethodNotCalled {
            receiver, method, ..
        } => format!(
            "method '{}' on '{}' must be called",
            method,
            describe_tyvar(ctx, *receiver)
        ),
        InferError::CircularOpaqueReturn { .. } => "circular opaque return type".into(),
        InferError::OpaqueUnderlierNotCopyable { concrete, .. } => format!(
            "opaque return type hides non-Copyable type '{}'; add 'and not Copyable' to the return type",
            describe_tyvar(ctx, *concrete)
        ),
        InferError::RefFunctionAsValue { .. } => {
            "a reference-returning function is not a value".into()
        },
        InferError::RefInTypeArgument { .. } => {
            "a reference cannot be a generic type argument".into()
        },
        InferError::UnsizedAssign { .. } => "a slice cannot be assigned as a whole".into(),
        InferError::ConventionMismatch {
            expected_mutating: false,
            ..
        } => "cannot pass a mutating closure where a non-mutating parameter is expected".into(),
        InferError::ConventionMismatch {
            expected_mutating: true,
            ..
        } => "cannot pass a function with a by-value parameter where a mutating parameter is expected"
            .into(),
        InferError::KindMismatch {
            expected, actual, ..
        } => format!(
            "expected {}, found {}",
            crate::error::describe_fn_kind(*expected),
            crate::error::describe_fn_kind(*actual)
        ),
    }
}

/// Hint for a failed operator hook protocol (`Equal`, `Less`, `BitwiseNot`,
/// `Coalesce`, `FromResidual`): the hook's name means nothing to the user, so
/// say what to write instead.
fn describe_operator_hook(ctx: &InferCtx<'_>, ty: TyVar, protocol: Entity) -> Option<String> {
    use kestrel_hir::builtin::Builtin;
    let is = |b: Builtin| ctx.resolver.builtin(b) == Some(protocol);
    let is_param = matches!(
        ctx.slot(ctx.resolve(ty)),
        TySlot::Resolved(TyKind::Param { .. })
    );
    if is_param && (is(Builtin::EqualsOperatorProtocol) || is(Builtin::NotEqualsOperatorProtocol)) {
        return Some("'==' and '!=' need 'where T: Equatable'".into());
    }
    if is_param
        && (is(Builtin::LessThanOperatorProtocol)
            || is(Builtin::LessOrEqualOperatorProtocol)
            || is(Builtin::GreaterThanOperatorProtocol)
            || is(Builtin::GreaterOrEqualOperatorProtocol))
    {
        return Some("'<', '<=', '>' and '>=' need 'where T: Comparable'".into());
    }
    if is(Builtin::BitwiseNotOperatorProtocol)
        && nominal_entity(ctx, ty).is_some_and(|e| ctx.resolver.builtin(Builtin::Bool) == Some(e))
    {
        return Some("'!' is bitwise not; negate a Bool with 'not'".into());
    }
    // `Set(from: xs.iter())`: an Iterator is deliberately not Iterable.
    if is(Builtin::IterableProtocol)
        && let Some(iterator) = ctx.resolver.builtin(Builtin::IteratorProtocol)
        && let TySlot::Resolved(kind) = ctx.slot(ctx.resolve(ty))
        && ctx.resolver.conforms_to(kind, iterator)
    {
        return Some(
            "an Iterator is not Iterable; pass the collection itself instead of its 'iter()'"
                .into(),
        );
    }
    if is(Builtin::CoalesceOperatorProtocol) {
        return Some("'??' needs an Optional or a Result on its left".into());
    }
    if is(Builtin::FromResidualProtocol) {
        return Some(
            "'try' passes the error up, so the enclosing function must return a Result or \
             Optional that can carry it; to fall back to a value instead, drop 'try' \
             and write 'f() ?? fallback'"
                .into(),
        );
    }
    None
}

/// "Because" detail for an unsized nominal (`StringSlice`, `Slice[T]`)
/// failing a generic param's implicit `Copyable` / `Sized` bound: it can only
/// be used in place, so point at the two ways to pass it.
fn describe_unsized_value(ctx: &InferCtx<'_>, ty: TyVar, protocol: Entity) -> Option<String> {
    let relevant = crate::solver::is_sized_builtin(ctx, protocol)
        || crate::solver::copyable_builtin_kind(ctx, protocol).is_some();
    if !relevant
        || !matches!(
            ctx.slot(ctx.resolve(ty)),
            TySlot::Resolved(TyKind::Struct { .. })
        )
    {
        return None;
    }
    if crate::solver::solver_ty_is_sized(ctx, ty, 0) {
        return None;
    }
    Some(
        "it is unsized, so a generic parameter takes it only when relaxed with 'not Sized' \
         (`x: &T where T: not Sized`); otherwise convert it to its owned type"
            .into(),
    )
}

/// "Because" detail for a failed `Sized` bound (existentials).
fn describe_sized_failure(ctx: &InferCtx<'_>, ty: TyVar, protocol: Entity) -> Option<String> {
    if !crate::solver::is_sized_builtin(ctx, protocol) {
        return None;
    }
    let TySlot::Resolved(kind) = ctx.slot(ctx.resolve(ty)) else {
        return None;
    };
    match kind {
        TyKind::Param { .. } => Some(
            "the type parameter is relaxed with 'not Sized'; use it behind a pointer, or in an \
             extension 'where T: Sized'"
                .into(),
        ),
        TyKind::RawExistential { .. } => {
            Some("a raw existential has no compile-time size; it only lives in a box".into())
        },
        TyKind::Struct { .. } => Some("its last stored field is unsized".into()),
        _ => None,
    }
}

/// Hint for a failed `T: Convertible[S]`: `init(from:)` is lossless only,
/// so when `T` instead narrows or rounds from `S`, name the spellings that
/// exist (`Int8(exactly:)` …) rather than leaving a bare `!: Convertible`.
fn describe_lossy_conversion(
    ctx: &InferCtx<'_>,
    ty: TyVar,
    protocol: Entity,
    protocol_args: &[TyVar],
) -> Option<String> {
    use kestrel_hir::builtin::Builtin;
    if ctx.resolver.builtin(Builtin::ConvertibleProtocol) != Some(protocol) {
        return None;
    }
    let [source] = protocol_args else { return None };
    let target = nominal_entity(ctx, ty)?;
    let source_entity = nominal_entity(ctx, *source)?;
    let (ty_name, source_name) = (describe_tyvar(ctx, ty), describe_tyvar(ctx, *source));
    match lossy_conversions(ctx.query_ctx, ctx.root, target, source_entity) {
        [first, second, third] => Some(format!(
            "not every '{source_name}' fits in '{ty_name}': use '{ty_name}({first}:)', \
             '{ty_name}({second}:)' or '{ty_name}({third}:)'"
        )),
        [only] => Some(format!(
            "'{source_name}' doesn't always convert exactly to '{ty_name}': use \
             '{ty_name}({only}:)'"
        )),
        _ => None,
    }
}

/// The labels of the initializers that convert a `source` to a `target` and
/// may lose something: those of the protocol `target` declares for it.
pub fn lossy_conversions(
    query_ctx: &QueryContext<'_>,
    root: Entity,
    target: Entity,
    source: Entity,
) -> &'static [&'static str] {
    use kestrel_hir::builtin::Builtin;
    let declares = |builtin: Builtin| {
        query_ctx
            .query(kestrel_name_res::ResolveBuiltin { builtin, root })
            .is_some_and(|p| declares_conformance_from(query_ctx, root, target, p, source))
    };
    if declares(Builtin::NarrowsFromProtocol) {
        return &["exactly", "truncating", "clamping"];
    }
    if declares(Builtin::RoundsFromProtocol) {
        return &["rounding"];
    }
    &[]
}

/// The struct/enum entity `ty` resolves to, if any.
fn nominal_entity(ctx: &InferCtx<'_>, ty: TyVar) -> Option<Entity> {
    match ctx.slot(ctx.resolve(ty)) {
        TySlot::Resolved(TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. }) => {
            Some(*entity)
        },
        _ => None,
    }
}

/// Whether `entity` declares `protocol[Source]` for the nominal `source`
/// (non-generic conformances only — enough for the numeric families).
fn declares_conformance_from(
    query_ctx: &QueryContext<'_>,
    root: Entity,
    entity: Entity,
    protocol: Entity,
    source: Entity,
) -> bool {
    use kestrel_hir::ty::HirTy;
    let insts =
        query_ctx.query(kestrel_name_res::ConformingProtocolInstantiations { entity, root });
    insts
        .iter()
        .filter(|(p, ..)| *p == protocol)
        .any(|(_, decl, ast_args)| {
            let args = kestrel_hir_lower::conformance_protocol_args(
                query_ctx, root, protocol, *decl, ast_args,
            );
            matches!(
                args.as_slice(),
                [HirTy::Struct { entity, .. } | HirTy::Enum { entity, .. }] if *entity == source
            )
        })
}

/// "Because" detail for a failed `Static` bound (references 2a): names the
/// declaration, the offending stored member, or the offending type argument.
/// `None` for non-Static protocols or shapes with nothing specific to say.
fn describe_static_failure(ctx: &InferCtx<'_>, ty: TyVar, protocol: Entity) -> Option<String> {
    use kestrel_semantics::{NominalStaticness, Staticness, StaticnessReason};

    if !crate::solver::is_static_builtin(ctx, protocol) {
        return None;
    }
    let resolved = ctx.resolve(ty);
    let TySlot::Resolved(kind) = ctx.slot(resolved) else {
        return None;
    };
    match kind.clone() {
        TyKind::Ref { .. } => Some("a reference is never Static".into()),
        TyKind::Param { .. } => Some(
            "the type parameter is relaxed with 'not Static', so it may hold references".into(),
        ),
        TyKind::Struct { entity, args } | TyKind::Enum { entity, args } => {
            let info = ctx.query_ctx.query(NominalStaticness {
                entity,
                root: ctx.root,
            });
            match info.reason {
                StaticnessReason::DeclaredNotStatic => Some("declared 'not Static'".into()),
                StaticnessReason::NonStaticChild(child) => {
                    let word = match ctx.query_ctx.get::<kestrel_ast_builder::NodeKind>(child) {
                        Some(kestrel_ast_builder::NodeKind::EnumCase) => "case",
                        _ => "field",
                    };
                    let name = ctx
                        .query_ctx
                        .get::<kestrel_ast_builder::Name>(child)
                        .map(|n| n.0.clone())
                        .unwrap_or_else(|| "<unnamed>".into());
                    Some(format!("{} '{}' is non-Static", word, name))
                },
                StaticnessReason::Default => {
                    // Conditional base: the failure came from a gating arg —
                    // re-fold to name the first offender.
                    let Staticness::ConditionalOn(positions) = info.staticness else {
                        return None;
                    };
                    let bad = positions
                        .iter()
                        .filter_map(|&i| args.get(i))
                        .find(|&&arg| !crate::solver::solver_ty_is_static(ctx, arg, 0))?;
                    Some(format!(
                        "type argument '{}' is non-Static",
                        describe_tyvar(ctx, *bad)
                    ))
                },
            }
        },
        // Element-wise tuple fold: name the first non-Static element so
        // `Array[(&T, Int64)]` failures say WHY.
        TyKind::Tuple(elems) => {
            let bad = elems
                .iter()
                .find(|&&e| !crate::solver::solver_ty_is_static(ctx, e, 0))?;
            Some(format!(
                "tuple element '{}' is non-Static",
                describe_tyvar(ctx, *bad)
            ))
        },
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use kestrel_ast::arena::Arena;
    use kestrel_hecs::{Fingerprint, World};
    use kestrel_hir::body::HirExpr;
    use kestrel_span::Span;

    use super::*;

    fn empty() -> TypedBody {
        TypedBody {
            expr_types: HashMap::default(),
            local_types: HashMap::default(),
            resolutions: HashMap::default(),
            field_subscripts: HashMap::default(),
            promotions: HashMap::default(),
            type_args: HashMap::default(),
            errors: Vec::new(),
            error_details: Vec::new(),
            opaque_concrete_type: None,
            indirection_peels: HashMap::default(),
            arg_indirection_peels: HashMap::default(),
            kind_coercions: HashMap::default(),
            field_callee_types: HashMap::default(),
            direct_iterators: HashSet::default(),
            callable_calls: HashMap::default(),
            callable_ref_args: HashMap::default(),
            ref_slot_values: HashSet::default(),
            callable_ref_passthrough: HashSet::default(),
            mutating_lends: HashSet::default(),
            optional_ref_decays: HashSet::default(),
            ref_return_calls: HashMap::default(),
            existential_conversions: HashMap::default(),
            type_tests: HashMap::default(),
            literal_pat_types: HashMap::default(),
            implicit_variant_types: HashMap::default(),
            chain_modes: HashMap::default(),
        }
    }

    /// Regression for audit F19: `TypedBody`'s fingerprint is `InferBody`'s
    /// whole change signal, so changing any one field must change it — the
    /// five fields below used to be skipped (`errors` by length only), which
    /// backdated a re-inferred body and left stale diagnostics on screen.
    #[test]
    fn fingerprint_covers_every_field() {
        let mut exprs = Arena::new();
        let e = exprs.alloc(HirExpr::Error {
            span: Span::synthetic(0),
        });
        let mut world = World::new();
        let (a, b) = (world.spawn(), world.spawn());
        let ty = |entity| ResolvedTy::Named {
            entity,
            args: Vec::new(),
        };
        let error = |span| InferError::FromHir { span };

        let mut base = empty();
        base.errors.push(error(Span::new(0, 0..1)));
        base.error_details.push("type 'A'".into());
        let base_fp = Fingerprint::of(&base);

        let variants: Vec<(&str, TypedBody)> = vec![
            (
                "field_subscripts",
                TypedBody {
                    field_subscripts: [(e, a)].into_iter().collect(),
                    ..base.clone()
                },
            ),
            (
                "promotions",
                TypedBody {
                    promotions: [(
                        e,
                        ResolvedPromotion {
                            method: a,
                            target: ty(b),
                            borrowed_view: false,
                        },
                    )]
                    .into_iter()
                    .collect(),
                    ..base.clone()
                },
            ),
            (
                "type_args",
                TypedBody {
                    type_args: [(e, vec![ty(a)])].into_iter().collect(),
                    ..base.clone()
                },
            ),
            (
                "errors (same length)",
                TypedBody {
                    errors: vec![error(Span::new(0, 4..9))],
                    ..base.clone()
                },
            ),
            (
                "error_details",
                TypedBody {
                    error_details: vec!["type 'B'".into()],
                    ..base.clone()
                },
            ),
            (
                "existential_conversions",
                TypedBody {
                    existential_conversions: [(
                        e,
                        ExistentialConversion {
                            kind: ConversionKind::Box,
                            from: ty(a),
                            to: ty(b),
                        },
                    )]
                    .into_iter()
                    .collect(),
                    ..base.clone()
                },
            ),
            (
                "ref_return_calls",
                TypedBody {
                    ref_return_calls: [(e, false)].into_iter().collect(),
                    ..base.clone()
                },
            ),
        ];
        for (field, body) in variants {
            assert_ne!(
                Fingerprint::of(&body),
                base_fp,
                "fingerprint ignores `{field}`"
            );
        }
    }
}
