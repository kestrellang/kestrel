//! Member lookup: `Member`, `.Case` (`Implicit`, `ImplicitPat`), tuple
//! projection, interpolation links.

use super::*;

/// Decide a `for` loop's iterator source (`Constraint::ForLoopIterator`).
/// Once the iterable resolves: an `Iterator` is consumed as the loop's
/// iterator (`result = iterable`, recorded in `direct_iterators`); any other
/// type takes the `Iterable.iter()` path — the poisoning conformance plus the
/// protocol member call the `ProtocolCall` arm would have emitted.
pub(super) fn solve_for_loop_iterator(
    ctx: &mut InferCtx<'_>,
    iterable: TyVar,
    result: TyVar,
    protocol: kestrel_hecs::Entity,
    expr: kestrel_hir::body::HirExprId,
    span: Span,
) -> SolveResult {
    let resolved = ctx.resolve(iterable);
    let is_iterator = match ctx.slot(resolved) {
        // A still-open literal (`for x in [1, 2]`, `for i in 0..<n`'s bound)
        // defaults to an Iterable collection, never an iterator: take the
        // `iter()` path now so the element type flows into the body.
        TySlot::Unresolved { literal: Some(_) } => false,
        TySlot::Unresolved { .. } | TySlot::Redirect(_) => {
            return SolveResult::Deferred(Constraint::ForLoopIterator {
                iterable,
                result,
                protocol,
                expr,
                span,
            });
        },
        // A reference iterates its pointee through `Iterable` (the Expr-origin
        // conformance rule judges a `&T` as its pointee); an iterator can't
        // be advanced through a shared borrow anyway.
        TySlot::Resolved(TyKind::Error | TyKind::Never | TyKind::Ref { .. }) => false,
        TySlot::Resolved(kind) => {
            let kind = kind.clone();
            // An `any Iterator` names the protocol it conforms to (`any P:
            // P`); the kernel below decides whether that holds.
            match ctx.resolver.builtin(Builtin::IteratorProtocol) {
                Some(iterator)
                    if ctx.resolver.conforms_to(&kind, iterator)
                        || crate::existential::names_protocol(ctx, resolved, iterator) =>
                {
                    match crate::solver_entail::conformance(ctx, resolved, iterator) {
                        kestrel_entail::Tri::Holds => true,
                        kestrel_entail::Tri::Fails => false,
                        kestrel_entail::Tri::Unknown => {
                            return SolveResult::Deferred(Constraint::ForLoopIterator {
                                iterable,
                                result,
                                protocol,
                                expr,
                                span,
                            });
                        },
                    }
                },
                _ => false,
            }
        },
    };
    kestrel_debug::ktrace!(
        "infer",
        "for-loop iterable {expr:?}: direct iterator = {is_iterator}"
    );
    if is_iterator {
        ctx.direct_iterators.insert(expr);
        ctx.equal(result, iterable, span);
        return SolveResult::Solved;
    }
    ctx.conforms_poisoning(
        iterable,
        protocol,
        span.clone(),
        crate::constraint::ConformsOrigin::Expr,
    );
    // `expr` is the desugared `Iterable.iter()` call: its tagged requirement is
    // recorded, so the member resolves through it; the name is its spelling.
    let Some(name) = ctx
        .protocol_call_requirements
        .get(&expr)
        .and_then(|&r| ctx.query_ctx.get::<kestrel_ast_builder::Name>(r))
        .map(|n| n.0.clone())
    else {
        ctx.poison(result);
        return SolveResult::Solved;
    };
    ctx.member(iterable, &name, Vec::new(), result, expr, true, span);
    SolveResult::Solved
}

/// Resolve a tuple index access (`t.N`). Defers until `tuple` is concrete,
/// then either extracts the N-th element type or emits a specific error.
pub(super) fn solve_tuple_index(
    ctx: &mut InferCtx<'_>,
    tuple: TyVar,
    index: usize,
    result: TyVar,
    span: Span,
) -> SolveResult {
    let slot = ctx.slot(tuple);
    // Literal-unresolved receivers (e.g. integer literal) are definitionally
    // not tuples — flag immediately instead of deferring indefinitely, which
    // otherwise silently drops the error when no literal default is available
    // (e.g. in a `stdlib: false` test).
    if let TySlot::Unresolved { literal: Some(_) } = slot {
        return SolveResult::Error(InferError::TupleIndexOnNonTuple {
            receiver: tuple,
            index,
            span,
        });
    }
    let TySlot::Resolved(kind) = slot else {
        return SolveResult::Deferred(Constraint::TupleIndex {
            tuple,
            index,
            result,
            span,
        });
    };
    // Silently absorb — upstream error will have been reported already.
    if matches!(kind, TyKind::Error) {
        return SolveResult::Solved;
    }
    // Index through a reference like field access does: `r.0` on
    // `r: &(A, B)` reads the pointee's element (the `?.` binder is a ref).
    if let TyKind::Ref { pointee, .. } = kind {
        let pointee = *pointee;
        return solve_tuple_index(ctx, pointee, index, result, span);
    }
    if let TyKind::Tuple(elems) = kind {
        if index < elems.len() {
            let elem = elems[index];
            ctx.equal(result, elem, span);
            return SolveResult::Solved;
        }
        return SolveResult::Error(InferError::TupleIndexOutOfBounds {
            arity: elems.len(),
            index,
            span,
        });
    }
    SolveResult::Error(InferError::TupleIndexOnNonTuple {
        receiver: tuple,
        index,
        span,
    })
}

/// Classify a receiver TyKind as a primitive intrinsic by its simple name.
/// Returns the primitive "family" suitable for looking up known method names.
pub(super) fn primitive_family(ctx: &InferCtx<'_>, kind: &TyKind) -> Option<PrimitiveFamily> {
    let TyKind::Struct { entity, .. } = kind else {
        return None;
    };
    ctx.query_ctx.get::<Intrinsic>(*entity)?;
    let name = ctx.query_ctx.get::<Name>(*entity)?;
    match name.0.as_str() {
        "i8" | "i16" | "i32" | "i64" | "u8" | "u16" | "u32" | "u64" => Some(PrimitiveFamily::Int),
        "f32" | "f64" => Some(PrimitiveFamily::Float),
        "i1" => Some(PrimitiveFamily::Bool),
        "str" => Some(PrimitiveFamily::String),
        _ => None,
    }
}

#[derive(Copy, Clone, PartialEq, Eq)]
pub(super) enum PrimitiveFamily {
    Int,
    Float,
    Bool,
    String,
}

/// Known primitive method names (mirrors lib1's `PrimitiveMethod` enum).
/// Used only to distinguish "user referenced a primitive method without
/// calling it" from "user accessed a nonexistent member on a primitive".
pub(super) fn is_known_primitive_method(family: PrimitiveFamily, name: &str) -> bool {
    match family {
        PrimitiveFamily::Int => matches!(
            name,
            "toString"
                | "abs"
                | "add"
                | "subtract"
                | "multiply"
                | "divide"
                | "remainder"
                | "negate"
                | "equal"
                | "notEqual"
                | "lessThan"
                | "lessThanOrEqual"
                | "greaterThan"
                | "greaterThanOrEqual"
                | "bitwiseAnd"
                | "bitwiseOr"
                | "bitwiseXor"
                | "bitwiseNot"
                | "shiftLeft"
                | "shiftRight"
        ),
        PrimitiveFamily::Float => matches!(
            name,
            "add"
                | "subtract"
                | "multiply"
                | "divide"
                | "negate"
                | "equal"
                | "notEqual"
                | "lessThan"
                | "lessThanOrEqual"
                | "greaterThan"
                | "greaterThanOrEqual"
        ),
        PrimitiveFamily::Bool => {
            matches!(
                name,
                "logicalAnd" | "logicalOr" | "logicalNot" | "equal" | "notEqual"
            )
        },
        PrimitiveFamily::String => {
            matches!(
                name,
                "length" | "isEmpty" | "equal" | "notEqual" | "unsafePtr"
            )
        },
    }
}

/// Pick the appropriate "member not found" diagnostic for `recv_kind`.
/// On primitive receivers, distinguish known-primitive-method (must-call) from
/// generic nonexistent-member so the user gets a targeted suggestion.
pub(super) fn member_not_found_error(
    ctx: &InferCtx<'_>,
    receiver: TyVar,
    recv_kind: &TyKind,
    name: &str,
    is_call: bool,
    span: Span,
    searched_pointee: Option<TyVar>,
) -> InferError {
    if let Some(family) = primitive_family(ctx, recv_kind) {
        if !is_call && is_known_primitive_method(family, name) {
            return InferError::MethodNotCalled {
                receiver,
                method: name.to_string(),
                span,
            };
        }
        if !is_call {
            return InferError::MemberAccessOnPrimitive {
                receiver,
                name: name.to_string(),
                span,
            };
        }
    }
    // When accessed without `()`, check if there's a method with this name.
    if !is_call && let TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. } = recv_kind {
        let has_callable = |parent: Entity| -> bool {
            ctx.query_ctx.children_of(parent).iter().any(|&child| {
                ctx.query_ctx
                    .get::<Name>(child)
                    .is_some_and(|n| n.0 == name)
                    && ctx.query_ctx.get::<Callable>(child).is_some()
            })
        };
        let mut found = has_callable(*entity);
        if !found {
            let extensions = ctx.query_ctx.query(kestrel_name_res::ExtensionsFor {
                target: *entity,
                root: ctx.root,
            });
            found = extensions.iter().any(|&ext| has_callable(ext));
        }
        if found {
            return InferError::MethodNotCalled {
                receiver,
                method: name.to_string(),
                span,
            };
        }
    }
    InferError::NoMember {
        receiver,
        name: name.to_string(),
        is_call,
        span,
        searched_pointee,
    }
}

/// Lazy `Indirection` member peel. When member `name` was not found on the
/// concrete nominal `recv_kind`, but its entity conforms to the `Indirection`
/// protocol, this:
///   1. records an `IndirectionPeel` for MIR with the `value` requirement's
///      `ref` / `mutating ref` accessors (appending → the outer→inner chain
///      for nested wrappers), and
///   2. emits an `Associated` constraint binding a fresh TyVar to the
///      wrapper's `Indirection.Target` (reusing `solve_associated`),
///
/// returning that pointee TyVar for the caller to requeue the member on.
/// Returns `None` (no peel) when the receiver isn't a nominal or doesn't
/// conform to `Indirection`.
pub(crate) fn try_indirection_peel(
    ctx: &mut InferCtx<'_>,
    recv_kind: &TyKind,
    receiver: TyVar,
    expr: kestrel_hir::body::HirExprId,
    span: &Span,
) -> Option<TyVar> {
    let peel = indirection_peel_step(ctx, recv_kind, receiver, span)?;
    let pointee_tv = peel.target_tv;
    ctx.peel_receivers.entry(expr).or_insert(receiver);
    // Record the peel for MIR — append so nested wrappers build a chain.
    // `target_tv` is resolved in `build_result`.
    ctx.indirection_peels.entry(expr).or_default().push(peel);
    Some(pointee_tv)
}

/// One `Indirection` level of `receiver` (of kind `recv_kind`): the `value`
/// accessors MIR replays and a TyVar bound to the wrapper's
/// `Indirection.Target`. `None` when the receiver isn't a nominal or doesn't
/// conform. Shared by member peels and argument peels (`solve_coerce`).
pub(crate) fn indirection_peel_step(
    ctx: &mut InferCtx<'_>,
    recv_kind: &TyKind,
    receiver: TyVar,
    span: &Span,
) -> Option<crate::ctx::PendingPeel> {
    // Only nominal wrappers peel.
    let _w_entity = match recv_kind {
        TyKind::Struct { entity, .. }
        | TyKind::Enum { entity, .. }
        | TyKind::Protocol { entity, .. } => *entity,
        _ => return None,
    };

    // Does the wrapper conform to `Indirection`? (bound-aware — a conditional
    // `extend CowBox[T]: MutableIndirection where T: Cloneable` is evaluated
    // here via `type_satisfies`.)
    let indirection = ctx.query_ctx.query(ResolveBuiltin {
        builtin: Builtin::Indirection,
        root: ctx.root,
    })?;
    let w_hir = reify_tv(ctx, receiver);
    if !crate::conformance::type_satisfies(ctx.query_ctx, &w_hir, indirection, ctx.root) {
        return None;
    }

    // The pointee accessors MIR replays: the wrapper's own `value` accessors
    // when it declares them (a direct call), else the protocol requirements'
    // (witness dispatch: a stored `value`). The write accessor exists only
    // for a `MutableIndirection` conformer (None ⇒ read-only ⇒ writes are D2).
    let place = ctx
        .resolver
        .resolve_member(recv_kind, kestrel_hir::INDIRECTION_PLACE, &[])
        .ok()
        .map(|r| r.entity);
    let accessor = |mutating: bool| {
        place
            .and_then(|p| {
                ctx.query_ctx.children_of(p).iter().copied().find(|&c| {
                    ctx.query_ctx.get::<kestrel_ast_builder::NodeKind>(c)
                        == Some(&kestrel_ast_builder::NodeKind::RefAccessor)
                        && ctx
                            .query_ctx
                            .has::<kestrel_ast_builder::MutatingAccessor>(c)
                            == mutating
                })
            })
            .or_else(|| crate::indirection_accessor(ctx.query_ctx, ctx.root, mutating))
    };
    let mutable = ctx
        .query_ctx
        .query(ResolveBuiltin {
            builtin: Builtin::MutableIndirection,
            root: ctx.root,
        })
        .is_some_and(|mutable| {
            crate::conformance::type_satisfies(ctx.query_ctx, &w_hir, mutable, ctx.root)
        });
    let read_method = accessor(false)?;
    let mut_method = if mutable { accessor(true) } else { None };

    // Pointee type = wrapper's `Indirection.Target`, keyed by the tagged
    // associated type so another conformance's `Target` can't answer.
    let target = ctx.resolver.builtin(Builtin::IndirectionTarget)?;
    let pointee_tv = ctx.fresh();
    ctx.associated_entity(receiver, target, pointee_tv, span.clone());

    Some(crate::ctx::PendingPeel {
        read_method,
        mut_method,
        target_tv: pointee_tv,
    })
}

pub(super) fn solve_member(
    ctx: &mut InferCtx<'_>,
    receiver: TyVar,
    name: &str,
    args: Vec<CallArg>,
    result: TyVar,
    expr: kestrel_hir::body::HirExprId,
    is_call: bool,
    is_static_context: bool,
    explicit_type_args: &[kestrel_hir::ty::HirTy],
    span: Span,
) -> SolveResult {
    let resolved = ctx.resolve(receiver);
    let recv_kind = if ctx.is_concrete(resolved) {
        if ctx.is_error(resolved) {
            // Poison result so downstream "could not infer type" is suppressed.
            ctx.poison(result);
            return SolveResult::Solved;
        }
        match ctx.slot(resolved) {
            TySlot::Resolved(k) => k.clone(),
            _ => unreachable!(),
        }
    } else {
        return SolveResult::Deferred(Constraint::Member {
            receiver,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            is_static_context,
            explicit_type_args: explicit_type_args.to_vec(),
            span,
        });
    };

    // A `Never` receiver is unreachable code: it conforms to every protocol,
    // so any member exists. Its result is never produced either, so it
    // coerces to whatever the context wants (`(return 1) + 2`).
    if matches!(recv_kind, TyKind::Never) {
        ctx.coerce(resolved, result, expr, span);
        return SolveResult::Solved;
    }

    // THE transparent-place peel: a ref-typed receiver requeues with the
    // POINTEE as the receiver, so nominal lookup, Self-substitution,
    // conformance and witness constraints all see `T`. One arm covers every
    // member-shaped form — field/method/paren-subscript/operators/for-in/
    // compound-assign/interpolation funnel through solve_member. The
    // receiver EXPRESSION's var is never rebound, so its recorded type
    // stays `&T`; mutability is policed in analyze (E207), like E203-E206.
    // Solved on the pointee right away: a re-queue is not fixpoint progress,
    // so it would wait for some unrelated constraint to move first.
    if let TyKind::Ref { pointee, .. } = &recv_kind {
        return solve_member(
            ctx,
            *pointee,
            name,
            args,
            result,
            expr,
            is_call,
            is_static_context,
            explicit_type_args,
            span,
        );
    }

    // An operator on a lent `Optional[&T]` (`xs.first() ?? 0`,
    // `b(checked: 1) == .Some(5)`) works on the copied-out `Optional[T]`, as
    // a binding would: the receiver expression decays (`optional_ref_decays`).
    if let Some(&recv_expr) = ctx.operator_receivers.get(&expr)
        && let Some((optional, pointee)) = super::equality::optional_ref_pointee(ctx, resolved)
    {
        match super::pointee_sizedness(ctx, pointee) {
            Some(true) => {
                ctx.optional_ref_decays.insert(recv_expr);
                let decayed = ctx.named(optional, vec![pointee]);
                return solve_member(
                    ctx,
                    decayed,
                    name,
                    args,
                    result,
                    expr,
                    is_call,
                    is_static_context,
                    explicit_type_args,
                    span,
                );
            },
            None => {
                return SolveResult::Deferred(Constraint::Member {
                    receiver,
                    name: name.to_string(),
                    args,
                    result,
                    expr,
                    is_call,
                    is_static_context,
                    explicit_type_args: explicit_type_args.to_vec(),
                    span,
                });
            },
            Some(false) => {},
        }
    }

    // Existential receiver (`B[rawany P]`): protocol members first, then
    // the box's own (existentials design §7). Operators and for-in go
    // through self-conformance instead, so they skip the peel.
    if !ctx.protocol_dispatch_members.contains(&expr)
        && let Some(peeled) = crate::existential::peel_for_member(
            ctx, receiver, &recv_kind, name, &args, is_call, expr, &span,
        )
    {
        return match peeled {
            Ok(payload) => solve_member(
                ctx,
                payload,
                name,
                args,
                result,
                expr,
                is_call,
                is_static_context,
                explicit_type_args,
                span,
            ),
            Err(err) => {
                ctx.poison(result);
                SolveResult::Error(err)
            },
        };
    }

    // If the receiver is an AssocProjection or a TypeAlias whose entity is
    // bound via a where-clause equality AND that bound resolves to a concrete
    // type, substitute the bound TyVar before member dispatch. If the bound is
    // itself unresolved (e.g. it's another abstract TypeAlias for the same
    // thing), fall through so resolve_member can do a protocol-bound search.
    // R5 — a projection receiver carries its base; a bare `TypeAlias` receiver
    // has already lost one, so the query is baseless there (G17 C1).
    let bound_entity = match &recv_kind {
        TyKind::AssocProjection { base, assoc } => Some((Some(*base), *assoc)),
        TyKind::TypeAlias { entity, args } if args.is_empty() => Some((None, *entity)),
        _ => None,
    };
    if let Some((base, entity)) = bound_entity
        && let Some(bound_tv) = ctx.assoc_sub("solver:solve_member", base, entity)
    {
        let bound_resolved = ctx.resolve(bound_tv);
        // Only substitute if bound_tv resolves to something other than the
        // same (or equivalent) TypeAlias — otherwise the substitution loses
        // information the bound-search path needs.
        let should_substitute = match ctx.slot(bound_resolved) {
            TySlot::Resolved(TyKind::TypeAlias { entity: e, .. }) if *e == entity => false,
            // AssocProjection whose assoc matches = same abstract type, don't substitute
            TySlot::Resolved(TyKind::AssocProjection { assoc: a, .. }) if *a == entity => false,
            TySlot::Resolved(_) => true,
            _ => false,
        };
        if should_substitute {
            return SolveResult::Deferred(Constraint::Member {
                receiver: bound_tv,
                name: name.to_string(),
                args,
                result,
                expr,
                is_call,
                is_static_context,
                explicit_type_args: explicit_type_args.to_vec(),
                span,
            });
        }
    }

    // If the receiver is a TypeAlias with a concrete TypeAnnotation, reduce it
    // before member dispatch. Abstract aliases (no annotation) fall through to
    // the resolver's bound-search path (handled in resolve_member).
    if let TyKind::TypeAlias { entity, .. } = &recv_kind
        && ctx
            .query_ctx
            .query(kestrel_hir_lower::LowerTypeAnnotation {
                entity: *entity,
                root: ctx.root,
            })
            .is_some()
    {
        let reduced = ctx.fresh();
        ctx.reduce(receiver, reduced, span.clone());
        return SolveResult::Deferred(Constraint::Member {
            receiver: reduced,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            is_static_context,
            explicit_type_args: explicit_type_args.to_vec(),
            span,
        });
    }

    // Tuple index access: "0", "1", etc. on a Tuple type
    if let TyKind::Tuple(ref elems) = recv_kind
        && let Ok(idx) = name.parse::<usize>()
        && idx < elems.len()
    {
        ctx.equal(result, elems[idx], span);
        return SolveResult::Solved;
    }

    // Resolve the member via the type resolver.
    // Try instance members first, fall back to static members for type-level calls
    // (e.g., Box.wrap() where wrap is a static method in an extension).
    // A projection receiver carries its base spine so the bound search sees
    // only bounds that name *this* receiver (G17 S4).
    let spine = projection_base_spine(ctx, &recv_kind);
    // On an existential, an extension method of its protocol (and anything
    // operators / for-in reach) resolves with the box itself as `Self`,
    // through `any P: P` (existentials design §6).
    let lookup = match crate::existential::self_conformance_member(
        ctx,
        receiver,
        &recv_kind,
        name,
        &args,
        ctx.protocol_dispatch_members.contains(&expr),
    ) {
        // The box stands in for `Self`, so it must self-conform to the
        // member's protocol — or the extension body could reach a static or
        // init requirement no payload-less box can answer. The obligation
        // goes to the solver, which reports E146 if `any P: P` fails.
        Some(res) => {
            if let Some(protocol) = ctx.declaring_protocol(res.entity) {
                ctx.conforms(receiver, protocol, span.clone());
            }
            Ok(res)
        },
        None => match requirement_member(ctx, expr, &recv_kind) {
            Some(res) => res,
            None => requirement_breaks_tie(
                ctx,
                expr,
                &recv_kind,
                ctx.resolver
                    .resolve_member_with_base(&recv_kind, spine.as_deref(), name, &args),
            ),
        },
    };
    let resolution = match lookup {
        Ok(res) => res,
        Err(crate::resolve::MemberError::NotFound) => {
            // Fall back to static member search
            match ctx
                .resolver
                .resolve_static_member(&recv_kind, name, &args, is_call, &|ext| {
                    extension_applies(ctx, ext, &recv_kind)
                }) {
                Ok(res) => res,
                Err(_) => {
                    // Lazy `Indirection` peel: the member is on neither the
                    // wrapper's instance nor static members, but if the wrapper
                    // conforms to `Indirection`, requeue the member on its
                    // pointee (`Target`). Skipped for protocol-dispatched
                    // members (operators/for-in) — those forward via `extend`,
                    // never the peel (R7). This is the LAZY twin of the eager
                    // `TyKind::Ref` arm above: same shape, fires only after the
                    // wrapper's own lookup misses (so the wrapper wins clashes).
                    if !ctx.protocol_dispatch_members.contains(&expr)
                        && let Some(pointee_tv) =
                            try_indirection_peel(ctx, &recv_kind, receiver, expr, &span)
                    {
                        return SolveResult::Deferred(Constraint::Member {
                            receiver: pointee_tv,
                            name: name.to_string(),
                            args,
                            result,
                            expr,
                            is_call,
                            is_static_context,
                            explicit_type_args: explicit_type_args.to_vec(),
                            span,
                        });
                    }
                    // An operator's hidden method (`subtract` for `-`) is never
                    // the user's word: its `Conforms` constraint already reports
                    // `S !: Subtractable`, so a second "no member 'subtract'"
                    // only leaks the hook name. Poison the result instead.
                    if ctx.operator_members.contains_key(&expr) {
                        ctx.poison(result);
                        return SolveResult::Solved;
                    }
                    // Name the receiver as written (`rc`), and the pointee
                    // the peel searched too.
                    let written = ctx.peel_receivers.get(&expr).copied();
                    return SolveResult::Error(member_not_found_error(
                        ctx,
                        written.unwrap_or(receiver),
                        &recv_kind,
                        name,
                        is_call,
                        span,
                        written.map(|_| receiver),
                    ));
                },
            }
        },
        Err(crate::resolve::MemberError::Ambiguous(ranked_candidates)) => {
            // Filter to candidates whose extension (if any) is compatible with
            // the receiver type. Direct members (ext=None) always pass.
            let compatible: Vec<(Entity, Option<Entity>, usize)> = ranked_candidates
                .iter()
                .copied()
                .filter(|(_, ext, _)| match ext {
                    Some(ext) => !applicability(
                        ctx,
                        crate::constraint::ApplicableSource::Extension(*ext),
                        &recv_kind,
                    )
                    .fails(),
                    None => true,
                })
                .collect();

            if compatible.is_empty() {
                return SolveResult::Error(InferError::NoMember {
                    receiver,
                    name: name.to_string(),
                    is_call,
                    span,
                    searched_pointee: None,
                });
            }

            // Keep only candidates at the highest specificity. A uniquely most-
            // specific extension wins; ties at the top (including all-direct-
            // member ties, which share specificity 0) are a real ambiguity.
            let max_spec = compatible.iter().map(|(_, _, s)| *s).max().unwrap();
            let top: Vec<(Entity, Option<Entity>)> = compatible
                .into_iter()
                .filter(|(_, _, s)| *s == max_spec)
                .map(|(c, e, _)| (c, e))
                .collect();

            // A pick that rests on an Unknown applicability (an open var in
            // the receiver) waits: once the var resolves, a more specific
            // candidate may turn out not to apply (bidi §5.1 step 6).
            let winner_unknown = top.iter().any(|(_, ext)| {
                ext.is_some_and(|e| {
                    applicability(
                        ctx,
                        crate::constraint::ApplicableSource::Extension(e),
                        &recv_kind,
                    ) == kestrel_entail::Tri::Unknown
                })
            });
            if winner_unknown && crate::solver_entail::has_open_var(ctx, receiver) {
                return SolveResult::Deferred(Constraint::Member {
                    receiver,
                    name: name.to_string(),
                    args,
                    result,
                    expr,
                    is_call,
                    is_static_context,
                    explicit_type_args: explicit_type_args.to_vec(),
                    span,
                });
            }

            // Same-label inits the protocol collapse couldn't merge (a
            // concrete `init(from: CString)` beside a generic
            // `init[I](from: I)`) are picked by their argument types; the
            // winner then resolves as a member below, so the receiver's own
            // type args (`String[A]`) bind like any other init's. Only a
            // concrete type has such inits; requirements reached through a
            // param's bounds (`T: F1, T: F2`) stay a plain ambiguity.
            let concrete = matches!(recv_kind, TyKind::Struct { .. } | TyKind::Enum { .. });
            let top = if name == "init" && is_call && concrete && top.len() > 1 {
                let candidates: Vec<Entity> = top.iter().map(|(c, _)| *c).collect();
                let picks = match super::call::narrow_overloads(ctx, &candidates, &args) {
                    super::call::Narrowed::Open(_) => {
                        return SolveResult::Deferred(Constraint::Member {
                            receiver,
                            name: name.to_string(),
                            args,
                            result,
                            expr,
                            is_call,
                            is_static_context,
                            explicit_type_args: explicit_type_args.to_vec(),
                            span,
                        });
                    },
                    super::call::Narrowed::ByLabels(picks) if picks.is_empty() => {
                        ctx.poison(result);
                        return SolveResult::Error(InferError::NoMatchingOverload {
                            name: name.to_string(),
                            span,
                        });
                    },
                    super::call::Narrowed::ByTypes(picks) if picks.is_empty() => {
                        return SolveResult::Error(InferError::NoMember {
                            receiver,
                            name: name.to_string(),
                            is_call,
                            span,
                            searched_pointee: None,
                        });
                    },
                    super::call::Narrowed::ByLabels(picks)
                    | super::call::Narrowed::ByTypes(picks) => picks,
                };
                top.into_iter().filter(|(c, _)| picks.contains(c)).collect()
            } else {
                top
            };

            if let [(winner, ext)] = top.as_slice() {
                match ctx.resolver.resolve_single_member(&recv_kind, *winner) {
                    Ok(mut res) => {
                        res.from_extension = *ext;
                        res
                    },
                    Err(_) => {
                        return SolveResult::Error(InferError::AmbiguousMember {
                            receiver: Some(receiver),
                            name: name.to_string(),
                            span,
                        });
                    },
                }
            } else {
                return SolveResult::Error(InferError::AmbiguousMember {
                    receiver: Some(receiver),
                    name: name.to_string(),
                    span,
                });
            }
        },
        Err(crate::resolve::MemberError::NotVisible { visibility, .. }) => {
            ctx.poison(result);
            return SolveResult::Error(InferError::MemberNotVisible {
                receiver,
                name: name.to_string(),
                visibility,
                span,
            });
        },
        Err(crate::resolve::MemberError::IsStatic { .. }) => {
            // The member exists but is static — fall back to static resolution.
            // Only error if static resolution also fails (the instance-on-static
            // diagnostic is for cases where no static call is possible).
            match ctx
                .resolver
                .resolve_static_member(&recv_kind, name, &args, is_call, &|ext| {
                    extension_applies(ctx, ext, &recv_kind)
                }) {
                Ok(res) => res,
                // Called on the type already (`L.bind(port: 0)`): the static
                // member exists, only no overload takes these labels.
                Err(_) if is_static_context => {
                    ctx.poison(result);
                    return SolveResult::Error(InferError::NoMatchingOverload {
                        name: name.to_string(),
                        span,
                    });
                },
                Err(_) => {
                    ctx.poison(result);
                    return SolveResult::Error(InferError::MemberIsStatic {
                        receiver,
                        name: name.to_string(),
                        span,
                    });
                },
            }
        },
    };

    // An enum case names a value of the enum TYPE (`E.b`); reaching one
    // through a value (`E.a.b`, `x.b`) is not member access (it used to
    // type-check as the case's constructor result).
    if ctx.query_ctx.get::<NodeKind>(resolution.entity) == Some(&NodeKind::EnumCase) {
        ctx.poison(result);
        return SolveResult::Error(InferError::MemberIsStatic {
            receiver,
            name: name.to_string(),
            span,
        });
    }

    // `@sugarOnly`: outside its protocol's module the requirement (and every
    // witness of it) is reached only through its syntax, which marks its
    // lookups as protocol dispatch.
    if !ctx.protocol_dispatch_members.contains(&expr)
        && let Some(requirement) = kestrel_name_res::sugar_only_hidden(
            ctx.query_ctx,
            resolution.entity,
            ctx.owner,
            ctx.root,
        )
    {
        ctx.poison(result);
        return SolveResult::Error(crate::error::sugar_only_error(
            ctx.query_ctx,
            requirement,
            name,
            receiver,
            &span,
        ));
    }

    // Applicability (bidi §5.1 steps 4 and 6): the declaring extension's
    // target pattern and where clauses — equality clauses included (N2) —
    // must hold for this receiver. A member resolved THROUGH a protocol (the
    // multi-match collapse in `try_resolve_through_protocol`) carries no
    // single `from_extension`; the receiver must then genuinely conform to
    // that protocol for THIS instantiation (`Box(0).show()` over
    // `extend Box[lang.i64]: Show` + `extend Box[lang.i32]: Show`).
    // `Fails` is "no member". `Unknown` (an open var in the receiver)
    // commits the member *tagged*: an `Applicable` obligation re-checks it
    // once the var resolves, and is never permitted on the guess (N1).
    let sources = resolution
        .from_extension
        .map(crate::constraint::ApplicableSource::Extension)
        .into_iter()
        .chain(
            resolution
                .via_protocol
                .map(crate::constraint::ApplicableSource::Protocol),
        );
    for source in sources {
        match applicability(ctx, source, &recv_kind) {
            kestrel_entail::Tri::Holds => {},
            // An operator hook (`subtract` for `-`) found on a protocol the
            // receiver doesn't conform to: the operator's `Conforms` already
            // reports `S !: Subtractable`, so poison instead of a second error.
            kestrel_entail::Tri::Fails if ctx.operator_members.contains_key(&expr) => {
                ctx.poison(result);
                return SolveResult::Solved;
            },
            kestrel_entail::Tri::Fails if !crate::solver_entail::has_open_var(ctx, receiver) => {
                return SolveResult::Error(InferError::NoMember {
                    receiver,
                    name: name.to_string(),
                    is_call,
                    span,
                    searched_pointee: None,
                });
            },
            kestrel_entail::Tri::Fails | kestrel_entail::Tri::Unknown => {
                ctx.constraints.push(Constraint::Applicable {
                    receiver,
                    source,
                    name: name.to_string(),
                    is_call,
                    span: span.clone(),
                })
            },
        }
    }

    // Field/property used as a call → field access + call on the field value.
    // Handles both function-typed fields (e.g., `self.transform(item)`, `self.separator()`)
    // and subscriptable fields (e.g., `self.data(unchecked: i)` where data is Array[T]).
    // The Call constraint dispatches correctly: Function → direct call, Named → subscript.
    // Triggers when: (a) args are provided, or (b) is_call=true (from MethodCall syntax).
    // Case (b) handles zero-arg function fields like `separator: () -> Item`.
    if matches!(
        resolution.kind,
        crate::resolve::MemberKind::Field { .. }
            | crate::resolve::MemberKind::ComputedProperty { .. }
    ) && (is_call || !args.is_empty())
    {
        ctx.resolutions.insert(expr, resolution.entity);
        ctx.field_subscripts.insert(expr, resolution.entity);
        // Get the field's type (with struct type param substitution)
        let (recv_entity, recv_type_args) = match ctx.resolver.entity_and_args(&recv_kind) {
            Some((e, args)) => (Some(e), args),
            None => (None, Vec::new()),
        };
        let mut field_subs: Vec<(kestrel_hecs::Entity, TyVar)> = Vec::new();
        if let Some(entity) = recv_entity {
            let struct_type_params: Vec<kestrel_hecs::Entity> = ctx
                .query_ctx
                .get::<TypeParams>(entity)
                .map(|tp| tp.0.clone())
                .unwrap_or_default();
            for (&param, &arg) in struct_type_params.iter().zip(recv_type_args.iter()) {
                field_subs.push((param, arg));
            }
        }
        let self_entity = resolution.self_type;
        let field_tv = lower_hir_ty_sub(
            ctx,
            &resolution.return_type,
            self_entity,
            receiver,
            &field_subs,
        );
        // Zero-arg call syntax on a field is only valid for a function-valued
        // field (e.g. `separator: () -> Item`). A method call on a name that
        // resolves to a non-callable field — `slice.len()` where `len: Int64` —
        // is really a missing method. Don't forward into solve_call, which would
        // misreport "no matching subscript on type '<field type>'" against the
        // field's type instead of "no member 'len' on type '<receiver>'".
        if is_call && args.is_empty() {
            let resolved = ctx.resolve(field_tv);
            if ctx.is_concrete(resolved)
                && !matches!(
                    ctx.slot(resolved),
                    TySlot::Resolved(TyKind::Function { .. })
                )
                && crate::existential::erased_closure_destination(ctx, resolved).is_none()
                && let TySlot::Resolved(kind) = ctx.slot(resolved)
                && super::call::surely_not_callable(ctx, &kind.clone())
            {
                return SolveResult::Error(InferError::NoMember {
                    receiver,
                    name: name.to_string(),
                    is_call,
                    span,
                    searched_pointee: None,
                });
            }
        }
        ctx.field_callee_types.insert(expr, field_tv);
        // Dispatch via solve_call — handles both function calls and subscript calls
        return solve_call(ctx, field_tv, args, result, expr, span);
    }

    // Record the resolved entity
    ctx.resolutions.insert(expr, resolution.entity);

    // Instantiate the member's type parameters.
    // Use explicit type args from the call site when they match the method's
    // type param count (e.g., `x.flatMap[Int](...)`). Otherwise create fresh vars.
    // A `some` parameter's desugared type param is never written, so the
    // explicit args may cover just the declared ones, in order.
    let declared = resolution
        .type_params
        .iter()
        .filter(|&&p| !ctx.query_ctx.has::<kestrel_ast_builder::OpaqueTypeParam>(p))
        .count();
    let fresh_params: Vec<TyVar> = if !explicit_type_args.is_empty()
        && explicit_type_args.len() == resolution.type_params.len()
    {
        explicit_type_args
            .iter()
            .map(|t| crate::generate::lower_hir_ty(ctx, t))
            .collect()
    } else if !explicit_type_args.is_empty() && explicit_type_args.len() == declared {
        let mut written = explicit_type_args.iter();
        let params = resolution.type_params.clone();
        params
            .iter()
            .map(|&p| {
                if ctx.query_ctx.has::<kestrel_ast_builder::OpaqueTypeParam>(p) {
                    return ctx.fresh();
                }
                let t = written.next().expect("one written arg per declared param");
                crate::generate::lower_hir_ty(ctx, t)
            })
            .collect()
    } else {
        resolution.type_params.iter().map(|_| ctx.fresh()).collect()
    };

    // Note: record_type_args is moved after subs is fully populated (below)
    // so we can prepend protocol type args from the where clause / receiver
    // — the MIR witness dispatch reads these as the leading type_args.

    // Build type param substitution map:
    // 1. Struct type params → receiver type args
    // 2. Method's own type params → fresh vars
    let mut subs: Vec<(kestrel_hecs::Entity, TyVar)> = Vec::new();

    // Map struct type params to the receiver's actual type args.
    // SelfType has no args, so for protocol extension bodies we synthesize
    // them from the owner's parent (the extension or protocol whose type
    // params are positionally equivalent to the protocol's).
    // Entity and args come from ONE answer (`entity_and_args`), so a
    // structural receiver (`(A, B)` → `lang.(,)[A, B]`) binds the params of
    // the entity its member was found on.
    let recv_view = ctx.resolver.entity_and_args(&recv_kind);
    let recv_type_args: Vec<TyVar> =
        if matches!(&recv_kind, TyKind::SelfType { .. }) && recv_kind.args().is_empty() {
            // Walk from the owner (function) to its parent (protocol, extension,
            // or struct). For extensions, type params live on the target type, not
            // the extension entity itself.
            // Use accessor_enclosing_container to skip through Subscript/Field
            // parents — a setter's direct parent is the subscript (which has its
            // own TypeParams [I]), not the extension. Without this, the protocol's
            // T gets mapped to the subscript's I.
            let parent = crate::accessor_enclosing_container(ctx.query_ctx, ctx.owner)
                .or_else(|| ctx.query_ctx.parent_of(ctx.owner));
            let params_source = parent.and_then(|p| {
                if ctx.query_ctx.get::<TypeParams>(p).is_some() {
                    Some(p)
                } else if ctx.query_ctx.get::<kestrel_ast_builder::NodeKind>(p)
                    == Some(&kestrel_ast_builder::NodeKind::Extension)
                {
                    ctx.query_ctx
                        .query(kestrel_name_res::ExtensionTargetEntity {
                            extension: p,
                            root: ctx.root,
                        })
                } else {
                    None
                }
            });
            params_source
                .and_then(|src| ctx.query_ctx.get::<TypeParams>(src))
                .map(|tp| tp.0.iter().map(|&p| ctx.param(p)).collect::<Vec<TyVar>>())
                .unwrap_or_default()
        } else {
            recv_view
                .as_ref()
                .map(|(_, args)| args.clone())
                .unwrap_or_default()
        };
    let recv_entity = recv_view.map(|(e, _)| e);
    if let Some(entity) = recv_entity {
        let struct_type_params: Vec<kestrel_hecs::Entity> = ctx
            .query_ctx
            .get::<TypeParams>(entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        for (&param, &arg) in struct_type_params.iter().zip(recv_type_args.iter()) {
            subs.push((param, arg));
        }
    }

    // An extension's declared params (`U` in `extend[U] Box[Bool]`) are never
    // the receiver's args: the target binds those through its own params and
    // pattern params below. Declared params get fresh vars with the method's
    // own (`resolve` appends them to `type_params`).

    // Pattern params (`X` in `extend Box[W[X]]`) bind by matching: equate
    // each receiver arg with the target arg written in that position, the
    // pattern params standing for fresh vars.
    // Static resolutions don't tag `from_extension`; the member's declaring
    // extension is the same answer.
    let declaring_ext = resolution.from_extension.or_else(|| {
        ctx.query_ctx
            .parent_of(resolution.entity)
            .filter(|&p| ctx.query_ctx.get::<NodeKind>(p) == Some(&NodeKind::Extension))
    });
    let pattern_tvs = crate::generate::bind_extension_pattern_params(
        ctx,
        declaring_ext,
        &recv_type_args,
        &mut subs,
        &span,
    );

    // Map method's own type params to fresh vars
    for (&param, &fresh) in resolution.type_params.iter().zip(&fresh_params) {
        subs.push((param, fresh));
    }

    // Map protocol type params when member comes from a protocol.
    // Only fires when `self_entity` is a Protocol — for inits and struct
    // members `self_type` is the struct itself, whose type params are already
    // mapped above via the recv_type_args loop. Prepending those again would
    // double the recorded type args (regression: init in generic extension).
    // If protocol_type_args are provided (from where clause, e.g., F: Factory[i64]),
    // use those. Otherwise default to receiver (e.g., Addable[Rhs = Self]).
    let mut proto_type_args_tvs: Vec<TyVar> = Vec::new();
    let mut proto_slot_params: Vec<kestrel_hecs::Entity> = Vec::new();
    let self_is_protocol = resolution
        .self_type
        .map(|e| ctx.query_ctx.get::<NodeKind>(e) == Some(&NodeKind::Protocol))
        .unwrap_or(false);
    if self_is_protocol && let Some(self_entity) = resolution.self_type {
        let proto_type_params: Vec<kestrel_hecs::Entity> = ctx
            .query_ctx
            .get::<TypeParams>(self_entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        proto_slot_params.clone_from(&proto_type_params);
        // When the method comes from a protocol extension, the extension has
        // its own type params that are positionally equivalent to the protocol's.
        // These already have TyVars from body inference. Use them instead of
        // falling back to `receiver` (which would collapse T → Self).
        let ext_type_params: Vec<kestrel_hecs::Entity> = resolution
            .from_extension
            .and_then(|ext| ctx.query_ctx.get::<TypeParams>(ext).map(|tp| tp.0.clone()))
            .unwrap_or_default();
        for (i, &param) in proto_type_params.iter().enumerate() {
            let tv = if let Some(&(_, existing)) = subs.iter().find(|(e, _)| *e == param) {
                existing
            } else if let Some(hir_ty) = resolution.protocol_type_args.get(i) {
                // Use the explicit type arg from the where clause bound
                let tv = lower_hir_ty_sub(ctx, hir_ty, None, TyVar(0), &subs);
                subs.push((param, tv));
                tv
            } else if let Some(&ext_param) = ext_type_params.get(i) {
                // Protocol extension with RHS free type params: map the protocol's
                // type param through the extension's positionally-corresponding
                // type param. If the extension param was already substituted to
                // a concrete TyVar (e.g. recv `Array[Int64]` mapped SliceExt's
                // T → Int64), use *that* — otherwise the abstract
                // `ctx.param(ext_param)` would collapse `T` to a free Param.
                //
                // Outside that extension the param is not in scope: it is
                // the call's own choice (`Sq.twin()` through `extend[T]
                // Shape: Describe[T]` picks a `T`), so a fresh var that the
                // arguments or context solve — or that is reported E105
                // when nothing does. A free `Param` there reached
                // monomorphization as an `Error` type arg (an ICE).
                let in_scope = ext_param_in_scope(ctx, ext_param);
                let tv = subs
                    .iter()
                    .find(|(e, _)| *e == ext_param)
                    .map(|&(_, tv)| tv)
                    .unwrap_or_else(|| {
                        if in_scope {
                            ctx.param(ext_param)
                        } else {
                            ctx.fresh()
                        }
                    });
                subs.push((param, tv));
                tv
            } else if recv_entity
                .map(|r| receiver_conformance_count(ctx, r, self_entity) >= 2)
                .unwrap_or(false)
            {
                // The receiver conforms to this protocol multiple times with
                // different args (`S: Producer[Int64]` + `S: Producer[Int32]`).
                // Pinning the proto param to the first conformance mis-dispatches
                // every call; leave it a fresh var so the call's expected return
                // type (unified at `ctx.equal(result, ret_tv)`) — or an
                // argument's type — selects the instantiation. The resolved type
                // is recorded via `record_type_args` for witness dispatch.
                let tv = ctx.fresh();
                subs.push((param, tv));
                tv
            } else if let Some(tv) = resolve_proto_param_via_conformance(
                ctx,
                recv_entity,
                self_entity,
                i,
                proto_type_params.len(),
                &subs,
            ) {
                // Protocol-default extension (e.g. `extend Slice[T]`): the
                // extension's `T` resolves to the protocol's T entity itself,
                // so `ext_type_params` is empty. Recover the binding from the
                // receiver's conformance to the protocol — explicit type args
                // (`Dictionary[K,V]: Slice[V]`) lower through subs; positional
                // (`Array[T]: Slice`) maps proto-param i → recv struct param i.
                subs.push((param, tv));
                tv
            } else {
                // No written arg: the param's declared default (`LeftShift[Other
                // = Int64]` — not `Self`), with `Self` read as the receiver;
                // a param without a default is `Self` by convention.
                let tv = match ctx.query_ctx.query(kestrel_hir_lower::LowerTypeAnnotation {
                    entity: param,
                    root: ctx.root,
                }) {
                    Some(default) => {
                        lower_hir_ty_sub(ctx, &default, Some(self_entity), receiver, &subs)
                    },
                    None => receiver,
                };
                subs.push((param, tv));
                tv
            };
            proto_type_args_tvs.push(tv);
        }
    }

    // Record type args for the MIR witness dispatch: protocol-level args come
    // first (the dispatcher slices `method_type_args[..proto_count]` out as
    // `expected_proto_args`), then the method's own fresh params. Without
    // the proto args here, dispatch through `extend Type: Proto[FreeParams]`
    // can't recover the extension's free TypeParams from the witness.
    // Pattern params follow: MIR's signature orders the extension's own
    // params (`ExtensionOwnTypeParams`) after the receiver's.
    let mut recorded_type_args = proto_type_args_tvs.clone();
    // The param each slot stands for, so an uninferred one is reported by
    // name: the protocol's params, then (unnamed) receiver and pattern
    // slots, then the method's own.
    let mut slot_params: Vec<Option<kestrel_hecs::Entity>> =
        proto_slot_params.iter().map(|&p| Some(p)).collect();
    // A type's own init (`String[A].init[I](from:)`, reached here when
    // several inits share the call's labels) leads with the type's args,
    // the same full list `gen_struct_init` records for a lone match: the
    // init function inherits its type's params ahead of its own.
    if is_concrete_type_init(ctx, resolution.entity) {
        recorded_type_args.extend(recv_type_args.iter().copied());
    }
    recorded_type_args.extend(pattern_tvs);
    slot_params.resize(recorded_type_args.len(), None);
    recorded_type_args.extend(fresh_params.iter().copied());
    slot_params.extend(resolution.type_params.iter().map(|&p| Some(p)));
    if !recorded_type_args.is_empty() {
        ctx.record_type_args(expr, recorded_type_args, span.clone());
        ctx.type_arg_params.insert(expr, slot_params);
    }

    // Emit where clause constraints.
    // Where clauses may reference the method's own type params OR the
    // receiver/extension type params (e.g. `flatten[U]() where T = Optional[U]`
    // has T from Optional). We check method type params first, then fall back
    // to the full subs map which includes struct/extension type params.
    // `self_entity`/`receiver` must be threaded into RHS lowering so that
    // `HirTy::SelfType` (e.g. bare `Item` in `extend Iterator`'s where clause
    // lowers to `AssocProjection { base: SelfType(Iterator), .. }`) resolves
    // against the concrete receiver rather than becoming a fresh unresolved
    // TyVar — which would leave the Associated constraint permanently deferred.
    let self_entity = resolution.self_type;
    for clause in &resolution.where_clauses {
        match clause {
            // `T: not P` emits nothing here: negative bounds gate member
            // applicability (the kernel) and copy semantics, not body solving.
            crate::resolve::WhereClause::NotBound { .. } => {},
            crate::resolve::WhereClause::Bound {
                subject,
                protocol,
                protocol_type_args,
            } => {
                let bound_tv = match subject.as_param() {
                    // Bare `T: P`. This loop runs on every member resolution
                    // (~12k times compiling a 50-line program), so the common
                    // shape keeps its allocation-free two-stage lookup: the
                    // method's own type params first, then the receiver's.
                    Some(param) => resolution
                        .type_params
                        .iter()
                        .position(|&p| p == param)
                        .map(|idx| fresh_params[idx])
                        .or_else(|| subs.iter().find(|(e, _)| *e == param).map(|&(_, tv)| tv)),
                    // G17 C11: `T.Assoc: P` — the member/method call-site
                    // obligation, previously skipped outright. `SubjectRoot`
                    // models one substitution, not two, so flatten them: `find`
                    // is first-wins, which *is* the two-stage semantics above.
                    // Built only for a projection (or `Self`) subject, so the
                    // hot path above never allocates.
                    //
                    // `Reduce`, not `Opaque`: the base is a concrete call
                    // type-arg here, so at `h.render(StrSrc(…))` the obligation
                    // is really about `String`. An unreduced `StrSrc.Item` would
                    // be judged by `solve_conforms` as an opaque projection,
                    // which permits. `lower_subject` still returns `None` when
                    // the root maps to nothing — the conservative permit for an
                    // abstract position.
                    None => {
                        let merged: Vec<(Entity, TyVar)> = resolution
                            .type_params
                            .iter()
                            .copied()
                            .zip(fresh_params.iter().copied())
                            .chain(subs.iter().copied())
                            .collect();
                        crate::generate::lower_subject(
                            ctx,
                            subject,
                            SubjectRoot::Subs(&merged),
                            crate::generate::ProjectionPolicy::Reduce(&span),
                        )
                    },
                };
                if let Some(tv) = bound_tv {
                    let arg_tvs: Vec<TyVar> = protocol_type_args
                        .iter()
                        .map(|hir_ty| lower_hir_ty_sub(ctx, hir_ty, self_entity, receiver, &subs))
                        .collect();
                    ctx.bound_typearg(tv, *protocol, arg_tvs, span.clone());
                }
            },
            crate::resolve::WhereClause::Equality { subject, rhs } => {
                match subject.equality_lhs() {
                    Some(EqualityLhs::Assoc { root, assoc }) => {
                        let param = &root;
                        let param_tv = if let Some(idx) =
                            resolution.type_params.iter().position(|&p| p == *param)
                        {
                            Some(fresh_params[idx])
                        } else {
                            subs.iter().find(|(e, _)| e == param).map(|&(_, tv)| tv)
                        };
                        if let Some(tv) = param_tv {
                            let assoc_result = ctx.fresh();
                            ctx.associated_entity(tv, assoc, assoc_result, span.clone());
                            let rhs_tv = lower_hir_ty_sub(ctx, rhs, self_entity, receiver, &subs);
                            ctx.equal(assoc_result, rhs_tv, span.clone());
                        }
                    },
                    Some(EqualityLhs::Direct(param)) => {
                        let param = &param;
                        let rhs_tv = lower_hir_ty_sub(ctx, rhs, self_entity, receiver, &subs);
                        if let Some(idx) = resolution.type_params.iter().position(|&p| p == *param)
                        {
                            // Method's own type param — redirect directly
                            ctx.types[fresh_params[idx].0 as usize] =
                                crate::ty::TySlot::Redirect(rhs_tv);
                        } else if let Some(&(_, tv)) = subs.iter().find(|(e, _)| e == param) {
                            // Struct/extension type param — equate with RHS
                            ctx.equal(tv, rhs_tv, span.clone());
                        } else if ctx.query_ctx.get::<kestrel_ast_builder::NodeKind>(*param)
                            == Some(&kestrel_ast_builder::NodeKind::TypeAlias)
                        {
                            // Associated type (e.g. `Item` in `where Item = (A, B)`) —
                            // resolve on receiver and equate with RHS
                            let assoc_tv = ctx.fresh();
                            ctx.associated_entity(receiver, *param, assoc_tv, span.clone());
                            ctx.equal(assoc_tv, rhs_tv, span.clone());
                        }
                    },
                    None => {},
                }
            },
        }
    }

    // For protocol methods, Self in param/return types needs substitution
    // with the actual receiver type. `self_entity` is bound above the
    // where-clause loop so RHS lowering can see it too.

    // When resolved through a protocol conformance, emit a Conforms constraint
    // to verify the receiver conforms to this protocol with the inferred type args.
    // The protocol's args ride along: `Int8(from: x)` resolves through
    // `Convertible[From]`, and `Int8: Convertible` alone holds for ANY
    // declared `From` — the obligation is `Int8: Convertible[typeof x]`.
    // Emitted after the arguments bind (below), so a lone applicable
    // conformance (`Int8: Convertible[Int8]`) can't pin the protocol args
    // ahead of the call's real argument: `Int8(from: someInt64)` then fails
    // as `Int8 !: Convertible[Int64]`, not as a bare argument mismatch.
    let via_protocol_obligation = resolution.via_protocol.map(|p| (p, proto_type_args_tvs));

    // Bind arguments to parameters in declaration order, allowing defaulted
    // params to be skipped anywhere. Single source of truth: `arg_binding`.
    let bind_params: Vec<BindParam> = resolution
        .param_types
        .iter()
        .map(|p| BindParam {
            label: p.label.as_deref(),
            has_default: p.has_default,
            takes_closure: p.takes_closure,
        })
        .collect();
    let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
    // An UNAPPLIED static method (`let f = Box[Int64].make`) binds nothing:
    // it becomes a function value below.
    let is_unapplied_static = !is_call
        && resolution.kind == crate::resolve::MemberKind::Method
        && ctx
            .query_ctx
            .has::<kestrel_ast_builder::Static>(resolution.entity);
    let bound = if is_unapplied_static {
        Ok(Vec::new())
    } else {
        bind_arguments(&bind_params, &arg_labels)
    };
    let plan = match bound {
        Ok(plan) => plan,
        Err(BindError::LabelMismatch {
            arg_index,
            expected,
            ..
        }) => {
            let got = args[arg_index].label.clone();
            let got_is_param_name = names_unlabeled_param(
                resolution
                    .param_types
                    .iter()
                    .map(|p| (p.label.as_deref(), p.name.as_str())),
                got.as_deref(),
            );
            return SolveResult::Error(InferError::LabelMismatch {
                expected,
                got,
                got_is_param_name,
                span,
            });
        },
        Err(BindError::AmbiguousTrailingClosure { candidates, .. }) => {
            return SolveResult::Error(InferError::AmbiguousTrailingClosure { candidates, span });
        },
        Err(BindError::MissingArgument { .. } | BindError::TooManyArguments { .. }) => {
            let required_count = bind_params.iter().filter(|p| !p.has_default).count();
            return SolveResult::Error(InferError::ArgCountMismatch {
                expected: required_count,
                got: args.len(),
                span,
            });
        },
    };

    // Check static/instance mismatch: instance methods can't be called in static context
    if is_static_context
        && !ctx
            .query_ctx
            .has::<kestrel_ast_builder::Static>(resolution.entity)
    {
        // Allow inits (they don't have Static marker but are valid in static context)
        let is_init = ctx
            .query_ctx
            .get::<kestrel_ast_builder::NodeKind>(resolution.entity)
            == Some(&kestrel_ast_builder::NodeKind::Initializer);
        if !is_init {
            return SolveResult::Error(InferError::InstanceMethodAsStatic {
                name: name.to_string(),
                span,
            });
        }
    }

    // Equate each explicitly-provided argument's type with the type of the
    // parameter it bound to (per `plan`). Skipped params take their defaults,
    // which are checked at their definition site.
    // Operators, `for` and `try` dispatch by conformance, never by peeling
    // (R7): their arguments don't peel either, or `a == rc` would work
    // while `rc == a` doesn't.
    let protocol_dispatch = ctx.protocol_dispatch_members.contains(&expr);
    for (param_idx, binding) in plan.iter().enumerate() {
        if let Binding::Arg(ai) = binding {
            let param_info = &resolution.param_types[param_idx];
            let param_tv = lower_hir_ty_sub(ctx, &param_info.ty, self_entity, receiver, &subs);
            let arg = &args[*ai];
            let view = param_info.view.filter(|_| !protocol_dispatch);
            ctx.coerce_arg(arg.ty, param_tv, arg.value, view, span.clone());
        }
    }
    let param_hir_tys: Vec<Option<kestrel_hir::HirTy>> = resolution
        .param_types
        .iter()
        .map(|p| Some(p.ty.clone()))
        .collect();
    for (param_ty, default_ty) in
        super::call::skipped_default_types(ctx, resolution.entity, &plan, &param_hir_tys)
    {
        let param_tv = lower_hir_ty_sub(ctx, &param_ty, self_entity, receiver, &subs);
        let default_tv = lower_hir_ty_sub(ctx, &default_ty, self_entity, receiver, &subs);
        ctx.equal(param_tv, default_tv, span.clone());
    }

    // An UNAPPLIED static method (`let f = T.zero`) is a function value:
    // its type is `(params) -> ret`, not its call result. `Box.stat` reaches
    // the same type through name resolution; a static requirement named
    // through a type parameter or projection (`T.zero`, `B.Item.zero`)
    // arrives here as a field access (G26).
    if is_unapplied_static {
        let params: Vec<TyVar> = resolution
            .param_types
            .iter()
            .map(|p| lower_hir_ty_sub(ctx, &p.ty, self_entity, receiver, &subs))
            .collect();
        let ret = lower_opaque_aware(
            ctx,
            &resolution.return_type,
            resolution.entity,
            self_entity,
            receiver,
            &subs,
        );
        // A BARE callable, like a named free function: capture-free, so it
        // adopts whatever kind it's checked against (`escaping` included).
        let fn_tv = ctx.function(params, ret);
        crate::generate::mark_declared_mutating_params(ctx, fn_tv, resolution.entity);
        ctx.equal(result, fn_tv, span);
        return SolveResult::Solved;
    }

    // Equate result with return type (ref-aware: scrutinee decay / pinned
    // result — see bind_call_result)
    let ret_tv = lower_opaque_aware(
        ctx,
        &resolution.return_type,
        resolution.entity,
        self_entity,
        receiver,
        &subs,
    );

    // Stage 1.5 read-provider typing: when a subscript/computed property
    // declares a `ref { … }` accessor, READS of the member produce `&T` —
    // wrap the declared type so all stage-1 decay machinery (binding/
    // scrutinee/assign-target/arm decay, E492 validation, E497) applies
    // unchanged. The wrap is read-only: RMW receivers are never typed
    // `&mutating T` — analyze and mir-lower route writes and RMW by ENTITY
    // (the PlaceAccessors query), not by this expression type.
    //
    // A FAILABLE member (`var first?: T`) is annotated `T?`, and its ref
    // accessor lends `Optional[&T]` — the accessor's own synthesized
    // annotation is the read type, not `&` of the member's. A THROWING one
    // (`T throws E`) lends `Result[&T, E]` the same way.
    // Computed properties resolve as `MemberKind::Field` (the resolver
    // classifies by NodeKind), so the failable lookup keys on the entity.
    let place_accessors = ctx.query_ctx.query(kestrel_hir_lower::PlaceAccessors {
        entity: resolution.entity,
    });
    let failable = kestrel_ast_builder::is_effectful_place(ctx.query_ctx, resolution.entity);
    let wraps_ref = matches!(
        resolution.kind,
        crate::resolve::MemberKind::Subscript | crate::resolve::MemberKind::ComputedProperty { .. }
    );
    // A failable read that a `&mutating` binder writes through lends
    // `Optional[&mutating T]` from the `mutating ref` instead.
    let mutating_read = ctx.mutating_place_reads.contains(&expr);
    // A read in a mutable-place context (returned as `&mutating T`) takes
    // the `mutating ref` when there is one, and is typed `&mutating T`.
    let lends_mutating =
        mutating_read && place_accessors.is_some_and(|info| info.mutating_ref_accessor.is_some());
    let read_accessor = place_accessors.and_then(|info| match failable {
        true => info.failable_read_accessor(mutating_read),
        false if lends_mutating => info.mutating_ref_accessor,
        false => info.ref_accessor,
    });
    let ret_tv = match read_accessor {
        Some(accessor) if failable => {
            let accessor_ty = ctx
                .query_ctx
                .query(kestrel_hir_lower::LowerCallableReturnType {
                    entity: accessor,
                    root: ctx.root,
                });
            lower_opaque_aware(
                ctx,
                &accessor_ty,
                resolution.entity,
                self_entity,
                receiver,
                &subs,
            )
        },
        // A computed property resolves as `Field` and reads as plain `T`,
        // except in a mutable-place context, where it lends `&mutating T`.
        Some(_) if wraps_ref || lends_mutating => {
            if lends_mutating {
                ctx.mutating_lends.insert(expr);
            }
            ctx.ref_ty(ret_tv, lends_mutating)
        },
        _ => ret_tv,
    };
    if let Some((protocol, args)) = via_protocol_obligation {
        ctx.conforms_with_args(receiver, protocol, args, span.clone());
    }
    // An init called on its type produces the receiver, wrapped by its
    // effect (`Self?` for a failable `init(exactly:)?`, `Self throws E`) —
    // not its declared `()`. Same-label inits picked here by argument type
    // rely on it. A delegating `self.init(...)` (instance context) stays `()`.
    let ret_tv = if is_static_context && matches!(resolution.kind, crate::resolve::MemberKind::Init)
    {
        super::call::wrap_init_call_result(ctx, resolution.entity, receiver, &subs, &span)
    } else {
        ret_tv
    };
    let args_decay = !matches!(resolution.kind, crate::resolve::MemberKind::Field { .. });
    bind_call_result(ctx, result, ret_tv, expr, span.clone(), args_decay);

    SolveResult::Solved
}

/// Whether `kind` is an enum with a case named `name`.
/// Is `entity` an init declared on a struct or enum (directly or in one of
/// its extensions), not a protocol requirement or protocol default?
fn is_concrete_type_init(ctx: &InferCtx<'_>, entity: Entity) -> bool {
    use kestrel_ast_builder::NodeKind;
    let qctx = ctx.query_ctx;
    if qctx.get::<NodeKind>(entity) != Some(&NodeKind::Initializer) {
        return false;
    }
    let Some(parent) = qctx.parent_of(entity) else {
        return false;
    };
    let owner = match qctx.get::<NodeKind>(parent) {
        Some(NodeKind::Extension) => qctx.query(kestrel_name_res::ExtensionTargetEntity {
            extension: parent,
            root: ctx.root,
        }),
        _ => Some(parent),
    };
    owner.is_some_and(|o| {
        matches!(
            qctx.get::<NodeKind>(o),
            Some(NodeKind::Struct | NodeKind::Enum)
        )
    })
}

/// Does `ext`'s target admit `recv`? Unknown (an open var in the receiver)
/// admits — the same rule the instance path's ambiguity filter uses.
pub(crate) fn extension_applies(ctx: &InferCtx<'_>, ext: Entity, recv: &TyKind) -> bool {
    !applicability(
        ctx,
        crate::constraint::ApplicableSource::Extension(ext),
        recv,
    )
    .fails()
}

fn has_enum_case(ctx: &InferCtx<'_>, kind: &TyKind, name: &str) -> bool {
    let Some(entity) = kind.entity() else {
        return false;
    };
    ctx.query_ctx.children_of(entity).iter().any(|&child| {
        ctx.query_ctx.get::<NodeKind>(child) == Some(&NodeKind::EnumCase)
            && ctx
                .query_ctx
                .get::<Name>(child)
                .is_some_and(|n| n.0 == name)
    })
}

/// Resolve `.name` / `.name(args)` on the type expected of it: an enum case, or
/// a static member or init of that type.
pub(super) fn solve_implicit(
    ctx: &mut InferCtx<'_>,
    expected: TyVar,
    name: &str,
    args: Vec<CallArg>,
    result: TyVar,
    expr: kestrel_hir::body::HirExprId,
    is_call: bool,
    span: Span,
) -> SolveResult {
    let resolved = ctx.resolve(expected);
    if !ctx.is_concrete(resolved) {
        return SolveResult::Deferred(Constraint::Implicit {
            expected,
            name: name.to_string(),
            args,
            result,
            expr,
            is_call,
            span,
        });
    }

    if ctx.is_error(resolved) {
        return SolveResult::Solved;
    }

    // Get the concrete TyKind, clone to avoid borrow issues
    let kind = match ctx.slot(resolved) {
        TySlot::Resolved(k) => k.clone(),
        _ => unreachable!(),
    };

    // Resolve the member on the expected type.
    // First try instance members (enum cases, etc.), then fall back to static
    // members (e.g., .fromResidual for try operator desugaring).
    let resolution = match ctx.resolver.resolve_member(&kind, name, &args) {
        Ok(res) => res,
        Err(_) => {
            // Fall back to static member search (e.g., Result.fromResidual
            // is a static method defined in a FromResidual extension)
            match ctx
                .resolver
                .resolve_static_member(&kind, name, &args, is_call, &|ext| {
                    extension_applies(ctx, ext, &kind)
                }) {
                Ok(res) => res,
                // The case exists but its labels/arity don't fit the args
                // (`Shape.Rectangle(width: 5.0)`): an overload mismatch, not
                // a missing member.
                Err(_) if has_enum_case(ctx, &kind, name) => {
                    return SolveResult::Error(InferError::NoMatchingOverload {
                        name: name.to_string(),
                        span,
                    });
                },
                Err(_) => {
                    return SolveResult::Error(InferError::ImplicitMemberNotFound {
                        expected,
                        name: name.to_string(),
                        span,
                    });
                },
            }
        },
    };

    // `.name` has no receiver, so it can only name a static member, an enum
    // case or an initializer. An instance method/field has nothing to bind
    // `self` to (it used to be called with no `self` argument).
    let is_instance_member = matches!(
        ctx.query_ctx.get::<NodeKind>(resolution.entity),
        Some(NodeKind::Function | NodeKind::Field)
    ) && ctx
        .query_ctx
        .get::<kestrel_ast_builder::Static>(resolution.entity)
        .is_none();
    if is_instance_member {
        return SolveResult::Error(InferError::InstanceMethodAsStatic {
            name: name.to_string(),
            span,
        });
    }

    // A static member or init is `Type.name(...)` with the type left out, so
    // it is checked as one: labels, defaults, bounds and the return type,
    // which must be the expected type.
    if ctx.query_ctx.get::<NodeKind>(resolution.entity) != Some(&NodeKind::EnumCase) {
        return solve_member(
            ctx,
            expected,
            name,
            args,
            result,
            expr,
            is_call,
            true,
            &[],
            span,
        );
    }

    // Check labels match for enum case calls (e.g., .Circle(radius: 5.0))
    if let Some(callable) = ctx.query_ctx.get::<Callable>(resolution.entity) {
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        if !crate::constraint::labels_match(&callable.params, &arg_labels) {
            let case_name = ctx
                .query_ctx
                .get::<Name>(resolution.entity)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| name.to_string());
            return SolveResult::Error(InferError::NoMatchingOverload {
                name: case_name,
                span,
            });
        }
    }

    ctx.resolutions.insert(expr, resolution.entity);

    // Build substitution map: enum type params → expected type args
    let mut subs: Vec<(Entity, TyVar)> = Vec::new();
    let recv_type_args: Vec<TyVar> = kind.args().to_vec();
    let recv_entity = kind.entity();
    if let Some(ent) = recv_entity {
        let struct_type_params: Vec<Entity> = ctx
            .query_ctx
            .get::<TypeParams>(ent)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        for (&param, &arg) in struct_type_params.iter().zip(recv_type_args.iter()) {
            subs.push((param, arg));
        }
    }

    // Instantiate method's own type params as fresh vars
    let fresh_params: Vec<TyVar> = resolution.type_params.iter().map(|_| ctx.fresh()).collect();
    for (&param, &fresh) in resolution.type_params.iter().zip(&fresh_params) {
        subs.push((param, fresh));
    }
    if !fresh_params.is_empty() {
        ctx.record_type_args(expr, fresh_params.clone(), span.clone());
    }

    // Coerce argument types against parameter types
    let self_entity = resolution.self_type;
    for (arg, param_info) in args.iter().zip(&resolution.param_types) {
        let param_tv = lower_hir_ty_sub(ctx, &param_info.ty, self_entity, expected, &subs);
        ctx.coerce_arg(arg.ty, param_tv, arg.value, param_info.view, span.clone());
    }

    // Equate result with the expected type
    ctx.equal(result, expected, span);
    SolveResult::Solved
}

/// A protocol call that names its requirement, on a CONCRETE receiver: the
/// member is that requirement, resolved through the protocol (`via_protocol`
/// → the `Receiver: Protocol[args]` obligation, protocol args recorded first
/// for witness dispatch). Abstract receivers (`T`, `A.Item`, `Self`, boxes)
/// keep the bound search — it lands on blanket-extension implementations
/// whose associated bindings the bare requirement lacks (`T: Comparable`'s
/// `<` is `extend Comparable: Less[Self]`'s, `Output = Bool`) — and the
/// requirement only breaks its ties (`requirement_breaks_tie`).
fn requirement_member(
    ctx: &InferCtx<'_>,
    expr: kestrel_hir::body::HirExprId,
    recv_kind: &TyKind,
) -> Option<Result<crate::resolve::MemberResolution, crate::resolve::MemberError>> {
    let &requirement = ctx.protocol_call_requirements.get(&expr)?;
    let protocol = ctx.query_ctx.parent_of(requirement)?;
    if !matches!(
        recv_kind,
        TyKind::Struct { .. } | TyKind::Enum { .. } | TyKind::Tuple(_) | TyKind::Function { .. }
    ) {
        return None;
    }
    Some(
        ctx.resolver
            .resolve_single_member(recv_kind, requirement)
            .map(|mut res| {
                res.self_type = Some(protocol);
                res.via_protocol = Some(protocol);
                res
            }),
    )
}

/// A by-name bound search that found several same-label members (`T: Walk,
/// Iterable` has `Walk.iter()` and `Iterable.iter()`) is no ambiguity for a
/// desugaring that names its requirement: that requirement is the member.
fn requirement_breaks_tie(
    ctx: &InferCtx<'_>,
    expr: kestrel_hir::body::HirExprId,
    recv_kind: &TyKind,
    lookup: Result<crate::resolve::MemberResolution, crate::resolve::MemberError>,
) -> Result<crate::resolve::MemberResolution, crate::resolve::MemberError> {
    let Err(crate::resolve::MemberError::Ambiguous(candidates)) = &lookup else {
        return lookup;
    };
    let Some(&requirement) = ctx.protocol_call_requirements.get(&expr) else {
        return lookup;
    };
    if !candidates.iter().any(|(c, ..)| *c == requirement) {
        return lookup;
    }
    ctx.resolver.resolve_single_member(recv_kind, requirement)
}

/// `.requirement(args)` with `Self` = `self_tv`: a desugaring's call to ONE
/// protocol requirement (`try`'s `FromResidual.fromResidual` against the
/// return type). Typed from the requirement's own signature — never a by-name
/// member lookup, which sees every same-named static of every extension and
/// fails (or picks wrongly) once a type has two conformances. The protocol's
/// type params become fresh vars pinned by the arguments; the obligation is
/// `Self: Protocol[those args]`, and they are recorded first in the call's type
/// args so mono selects that conformance's witness.
pub(crate) fn requirement_call(
    ctx: &mut InferCtx<'_>,
    requirement: Entity,
    self_tv: TyVar,
    args: &[CallArg],
    result: TyVar,
    expr: kestrel_hir::body::HirExprId,
    span: Span,
) {
    let Some(protocol) = ctx.query_ctx.parent_of(requirement) else {
        ctx.poison(result);
        return;
    };
    // The receiver kind is unused when the member is already known.
    let Ok(resolution) = ctx
        .resolver
        .resolve_single_member(&TyKind::Error, requirement)
    else {
        ctx.poison(result);
        return;
    };
    let proto_params: Vec<Entity> = ctx
        .query_ctx
        .get::<TypeParams>(protocol)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let proto_args: Vec<TyVar> = proto_params.iter().map(|_| ctx.fresh()).collect();
    let own_args: Vec<TyVar> = resolution.type_params.iter().map(|_| ctx.fresh()).collect();
    let subs: Vec<(Entity, TyVar)> = proto_params
        .iter()
        .copied()
        .zip(proto_args.iter().copied())
        .chain(
            resolution
                .type_params
                .iter()
                .copied()
                .zip(own_args.iter().copied()),
        )
        .collect();

    ctx.resolutions.insert(expr, requirement);
    let mut recorded = proto_args.clone();
    recorded.extend(own_args.iter().copied());
    if !recorded.is_empty() {
        ctx.record_type_args(expr, recorded, span.clone());
    }
    for (arg, param) in args.iter().zip(&resolution.param_types) {
        let param_tv = lower_hir_ty_sub(ctx, &param.ty, Some(protocol), self_tv, &subs);
        ctx.coerce(arg.ty, param_tv, arg.value, span.clone());
    }
    // An init requirement (interpolation's `Interpolatable.init`) declares
    // no return type: it produces `Self`.
    let ret_tv = if matches!(resolution.kind, crate::resolve::MemberKind::Init) {
        self_tv
    } else {
        lower_hir_ty_sub(ctx, &resolution.return_type, Some(protocol), self_tv, &subs)
    };
    ctx.equal(result, ret_tv, span.clone());
    ctx.conforms_with_args(self_tv, protocol, proto_args, span);
}

/// Solve an implicit variant pattern: `.CaseName(bindings)` in pattern position.
/// Deferred until the scrutinee type is concrete, then looks up the enum case
/// by name and equates each binding TyVar with the substituted payload type.
pub(super) fn solve_implicit_pat(
    ctx: &mut InferCtx<'_>,
    scrutinee: TyVar,
    name: &str,
    case: Option<Entity>,
    arg_tys: Vec<TyVar>,
    labels: Vec<Option<String>>,
    span: Span,
) -> SolveResult {
    let resolved = ctx.resolve(scrutinee);
    if !ctx.is_concrete(resolved) {
        return SolveResult::Deferred(Constraint::ImplicitPat {
            scrutinee,
            name: name.to_string(),
            case,
            arg_tys,
            labels,
            span,
        });
    }

    if ctx.is_error(resolved) {
        // Poison any bound arg TyVars so pattern bindings don't cascade
        // into "could not infer type".
        for tv in &arg_tys {
            if matches!(ctx.slot(ctx.resolve(*tv)), TySlot::Unresolved { .. }) {
                ctx.poison(*tv);
            }
        }
        return SolveResult::Solved;
    }

    let kind = match ctx.slot(resolved) {
        TySlot::Resolved(k) => k.clone(),
        _ => unreachable!(),
    };

    // Find the enum entity and its type args from the scrutinee
    let (enum_entity, type_args) = match &kind {
        TyKind::Enum { entity, args } => (*entity, args.clone()),
        _ => {
            // Scrutinee isn't an enum — poison arg TyVars to suppress cascades.
            for tv in &arg_tys {
                if matches!(ctx.slot(ctx.resolve(*tv)), TySlot::Unresolved { .. }) {
                    ctx.poison(*tv);
                }
            }
            return SolveResult::Solved;
        },
    };

    // A pinned case is matched by identity (a scrutinee of another enum
    // already failed the pattern's `Equal`); an implicit `.Name` searches the
    // scrutinee's cases for that name.
    let children = ctx.query_ctx.children_of(enum_entity).to_vec();
    let case_entity = match case {
        Some(case) => children.contains(&case).then_some(case),
        None => children.iter().copied().find(|&child| {
            ctx.query_ctx.get::<NodeKind>(child) == Some(&NodeKind::EnumCase)
                && ctx
                    .query_ctx
                    .get::<Name>(child)
                    .is_some_and(|n| n.0 == name)
        }),
    };

    let Some(case_entity) = case_entity else {
        // No matching case found — poison arg TyVars to suppress cascades.
        for tv in &arg_tys {
            if matches!(ctx.slot(ctx.resolve(*tv)), TySlot::Unresolved { .. }) {
                ctx.poison(*tv);
            }
        }
        return SolveResult::Solved;
    };

    crate::generate::check_variant_pattern_labels(ctx, case_entity, &labels, &span);

    // Build substitution map: enum type params → scrutinee type args
    let type_params: Vec<Entity> = ctx
        .query_ctx
        .get::<TypeParams>(enum_entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let subs: Vec<(Entity, TyVar)> = type_params
        .iter()
        .zip(type_args.iter())
        .map(|(&e, &tv)| (e, tv))
        .collect();

    // Get the case's payload types and substitute with the scrutinee's type args
    let root = ctx.root;
    if let Some(payload_hir_tys) = ctx.query_ctx.query(LowerCallableTypes {
        entity: case_entity,
        root,
    }) {
        for (arg_tv, param_ty) in arg_tys.iter().zip(payload_hir_tys.iter()) {
            if let Some(hir_ty) = param_ty {
                let payload_tv = crate::generate::lower_hir_ty_with_subs(ctx, hir_ty, &subs);
                // Solve inline, not via ctx.equal: the binding's TyVar must
                // be resolved in this same round, before any Equal constraints
                // from enclosing branches merge it with other TyVars.
                match solve_equal(ctx, *arg_tv, payload_tv, span.clone()) {
                    SolveResult::Solved => {},
                    SolveResult::Deferred(c) => ctx.constraints.push(c),
                    SolveResult::Error(err) => {
                        ctx.report_error(err);
                    },
                }
            }
        }
    }

    SolveResult::Solved
}

/// Solve a tuple rest pattern: `(prefix.., suffix..)`.
/// Deferred until scrutinee resolves to a concrete tuple, then equates
/// prefix TyVars against the first N elements, suffix against the last M.
pub(super) fn solve_tuple_rest_pat(
    ctx: &mut InferCtx<'_>,
    scrutinee: TyVar,
    prefix_tys: Vec<TyVar>,
    suffix_tys: Vec<TyVar>,
    span: Span,
) -> SolveResult {
    let resolved = ctx.resolve(scrutinee);
    if !ctx.is_concrete(resolved) {
        return SolveResult::Deferred(Constraint::TupleRestPat {
            scrutinee,
            prefix_tys,
            suffix_tys,
            span,
        });
    }

    if ctx.is_error(resolved) {
        return SolveResult::Solved;
    }

    let kind = match ctx.slot(resolved) {
        TySlot::Resolved(k) => k.clone(),
        _ => return SolveResult::Solved,
    };

    let elems = match &kind {
        TyKind::Tuple(elems) => elems.clone(),
        _ => return SolveResult::Solved,
    };

    let min_needed = prefix_tys.len() + suffix_tys.len();
    if elems.len() < min_needed {
        // Pattern has more fixed elements than the tuple — type mismatch
        return SolveResult::Error(InferError::TypeMismatch {
            expected: scrutinee,
            got: scrutinee,
            span,
            reason: Reason::Unspecified,
        });
    }

    // Equate prefix elements against the first N tuple elements
    for (pat_tv, &elem_tv) in prefix_tys.iter().zip(elems.iter()) {
        ctx.equal(*pat_tv, elem_tv, span.clone());
    }

    // Equate suffix elements against the last M tuple elements
    let suffix_start = elems.len() - suffix_tys.len();
    for (pat_tv, &elem_tv) in suffix_tys.iter().zip(elems[suffix_start..].iter()) {
        ctx.equal(*pat_tv, elem_tv, span.clone());
    }

    SolveResult::Solved
}

/// Recover the protocol entity from an extension's first positive
/// conformance. `extend Slot: Indexable[T]` returns Indexable's entity.
/// Used by `solve_associated` to look up the witness's protocol args
/// (cached by `(container, protocol)` key) when projecting through a
/// binding declared inside an extension block.
pub(super) fn find_extension_conformance_protocol(
    ctx: &kestrel_hecs::QueryContext<'_>,
    extension: Entity,
    root: Entity,
) -> Option<Entity> {
    let confs = ctx.get::<kestrel_ast_builder::Conformances>(extension)?;
    for item in &confs.0 {
        let kestrel_ast_builder::ConformanceItem::Positive(ast_ty, ..) = item else {
            continue;
        };
        let kestrel_ast_builder::AstType::Named { segments, .. } = ast_ty else {
            continue;
        };
        let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
        if let kestrel_name_res::TypeResolution::Found(proto) =
            ctx.query(kestrel_name_res::ResolveTypePath {
                segments: seg_names,
                context: extension,
                root,
            })
            && matches!(ctx.get::<NodeKind>(proto), Some(NodeKind::Protocol))
        {
            return Some(proto);
        }
    }
    None
}

/// Recover the protocol's `i`-th type-param binding from the receiver's
/// conformance to that protocol. Returns `None` when no positive conformance
/// from `recv_entity` (or its extensions) to `protocol` is found.
///
/// Two shapes:
/// - Implicit-positional (`extend Array[T]: Slice` / `struct Array[T]: Slice`):
///   the conformance has no AST type args. Maps proto param i → recv struct
///   param i, looked up via `subs`. Falls back to `recv_type_args` indexing
///   if the struct param entity isn't in `subs` (shouldn't happen in practice).
/// - Explicit (`extend Dictionary[K, V]: Slice[V]`): lowers the i-th AST type
///   arg through `subs` so identifiers like `V` resolve to whatever K/V map to.
///
/// Used when the protocol-default extension (`extend Slice[T] { ... }`) doesn't
/// register its own TypeParams — its `T` IS the protocol's T entity, so the
/// extension-positional fallback finds nothing.
pub(super) fn resolve_proto_param_via_conformance(
    ctx: &mut InferCtx<'_>,
    recv_entity: Option<kestrel_hecs::Entity>,
    protocol: kestrel_hecs::Entity,
    proto_param_idx: usize,
    proto_param_count: usize,
    subs: &[(kestrel_hecs::Entity, TyVar)],
) -> Option<TyVar> {
    let recv = recv_entity?;
    // The first positive conformance to `protocol` wins.
    let (source, ast_ty) = positive_conformances_to(ctx, recv, protocol)
        .into_iter()
        .next()?;
    // Unwritten protocol params take their declared defaults first
    // (`: Addable` is `: Addable[Self]`); only a param without one falls
    // back to the implicit-positional mapping below.
    let type_args = kestrel_name_res::conformance_args_with_defaults(
        ctx.query_ctx,
        protocol,
        kestrel_name_res::extract_ast_type_args(&ast_ty),
    );

    // Implicit-positional: empty args means "match struct params positionally".
    if type_args.is_empty() {
        let struct_params = ctx
            .query_ctx
            .get::<TypeParams>(recv)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        if struct_params.len() != proto_param_count {
            return None;
        }
        let struct_param = struct_params.get(proto_param_idx).copied()?;
        return subs
            .iter()
            .find(|(e, _)| *e == struct_param)
            .map(|&(_, tv)| tv);
    }

    // Explicit: lower the i-th conformance type arg through subs so
    // Param references (`V`) resolve to the receiver's TyVar.
    let arg_ast = type_args.get(proto_param_idx)?;
    let hir_ty = kestrel_hir_lower::lower_ast_type(ctx.query_ctx, source, ctx.root, arg_ast);
    let subs_vec = subs.to_vec();
    Some(lower_hir_ty_sub(ctx, &hir_ty, None, TyVar(0), &subs_vec))
}

/// Every positive conformance of `recv` (its own declaration, then its
/// extensions) to `protocol`, as `(declaring entity, written conformance type)`.
/// The one walk behind the multi-conformance questions below.
pub(super) fn positive_conformances_to(
    ctx: &InferCtx<'_>,
    recv: kestrel_hecs::Entity,
    protocol: kestrel_hecs::Entity,
) -> Vec<(kestrel_hecs::Entity, kestrel_ast_builder::AstType)> {
    use kestrel_ast_builder::{ConformanceItem, Conformances};
    if ctx.query_ctx.get::<NodeKind>(recv) != Some(&NodeKind::Struct)
        && ctx.query_ctx.get::<NodeKind>(recv) != Some(&NodeKind::Enum)
    {
        return Vec::new();
    }
    let mut sources: Vec<kestrel_hecs::Entity> = vec![recv];
    sources.extend(
        ctx.query_ctx
            .query(kestrel_name_res::ExtensionsFor {
                target: recv,
                root: ctx.root,
            })
            .iter()
            .copied(),
    );
    let mut out = Vec::new();
    for source in sources {
        let Some(confs) = ctx.query_ctx.get::<Conformances>(source) else {
            continue;
        };
        for item in &confs.0 {
            let ConformanceItem::Positive(ast_ty, ..) = item else {
                continue;
            };
            let kestrel_ast_builder::AstType::Named { segments, .. } = ast_ty else {
                continue;
            };
            let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
            if let kestrel_name_res::TypeResolution::Found(resolved) =
                ctx.query_ctx.query(kestrel_name_res::ResolveTypePath {
                    segments: seg_names,
                    context: source,
                    root: ctx.root,
                })
                && resolved == protocol
            {
                out.push((source, ast_ty.clone()));
            }
        }
    }
    out
}

/// Count `recv`'s positive conformances to `protocol` (direct + extensions).
///
/// Used to detect the ambiguous same-protocol multi-conformance case
/// (`S: Producer[Int64]` + `S: Producer[Int32]`): when ≥2, the protocol's type
/// param must be left to unification rather than pinned to the first
/// conformance by `resolve_proto_param_via_conformance`.
pub(super) fn receiver_conformance_count(
    ctx: &InferCtx<'_>,
    recv: kestrel_hecs::Entity,
    protocol: kestrel_hecs::Entity,
) -> usize {
    positive_conformances_to(ctx, recv, protocol).len()
}

/// Whether an extension's own param is in scope in the body being inferred:
/// the body lies inside that extension.
fn ext_param_in_scope(ctx: &InferCtx<'_>, param: kestrel_hecs::Entity) -> bool {
    let Some(ext) = ctx.query_ctx.parent_of(param) else {
        return false;
    };
    let mut current = Some(ctx.owner);
    while let Some(entity) = current {
        if entity == ext {
            return true;
        }
        current = ctx.query_ctx.parent_of(entity);
    }
    false
}
