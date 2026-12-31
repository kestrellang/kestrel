//! Constraint generation: walk HirBody once, emitting constraints for every node.
//!
//! This is a one-pass walk that creates TyVars for every expression,
//! statement binding, and local variable, then emits constraints
//! capturing the type relationships between them.

use kestrel_ast_builder::arg_binding::{
    BindArg, BindError, BindParam, Binding, bind_arguments, names_unlabeled_param,
};
use kestrel_ast_builder::{Callable, InitEffect, Name, NodeKind, TypeParams};
use kestrel_hecs::Entity;
use kestrel_hir::Builtin;
use kestrel_hir::body::*;
use kestrel_hir::res::LocalId;
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::{LowerCallableReturnType, LowerCallableTypes, LowerTypeAnnotation};
use kestrel_name_res::ResolveBuiltin;
use kestrel_span::Span;

use crate::collections::{HashMap, HashSet};
use crate::constraint::{CallArg, Constraint, Reason, labels_match};
use crate::ctx::InferCtx;
use crate::error::{InferError, sugar_only_error};
use crate::ty::{LiteralKind, TyKind, TySlot, TyVar};
use crate::unify;

// ===== Entry point =====

/// Generate constraints for an entire HirBody.
/// Creates TyVars for params and return type, walks all statements and tail expr.
pub fn generate(ctx: &mut InferCtx<'_>, hir: &HirBody, param_types: &[TyVar], return_ty: TyVar) {
    // Bind param locals to their TyVars
    for (&param_local, &param_tv) in hir.params.iter().zip(param_types.iter()) {
        ctx.local_types.insert(param_local, param_tv);
    }

    // Set return type
    ctx.return_ty = return_ty;

    // A borrowed param's default value (`aad: &Slice[UInt8] = Array()`) is
    // an argument too, so it may peel through `Indirection` the same way.
    if let (Some(tail), Some(mutating)) = (hir.tail_expr, default_value_view(ctx)) {
        ctx.view_args.insert(tail, mutating);
    }

    // Walk statements
    for &stmt_id in &hir.statements {
        gen_stmt(ctx, hir, stmt_id);
    }

    // Tail expression flows to return type. Skip the coerce when the tail
    // is a control-flow construct that may fall through to unit — the
    // exhaustive_return analyzer (E001) reports that more precisely, and
    // the redundant E100 here would mask it at diagnostic-match time.
    if let Some(tail) = hir.tail_expr {
        // The tail is checked against the return type (bidi §2.1): arms and
        // block tails inside it are leaves and may promote (`T` → `T?`,
        // `T` → `Result[T, E]`).
        // Registered before the tail is generated: a member solved during
        // generation reads the decay registries (`bind_call_result`).
        if tail_is_exhaustive(hir, tail) {
            mark_return_value(ctx, hir, tail);
        }
        // A closure literal returned as `some (A) -> R` is checked against
        // the opaque return so it gets its own (owned) closure type.
        let closure_return =
            is_closure_literal(hir, tail) && closure_destination(ctx, ctx.return_ty).is_some();
        if tail_is_exhaustive(hir, tail)
            && (expectation_known(ctx, ctx.return_ty) || closure_return)
        {
            let reason = return_reason(ctx);
            let (tail_tv, pushed) = check_expr(ctx, hir, tail, ctx.return_ty, reason);
            if !pushed {
                mark_synth_pending(ctx, hir, tail, tail_tv);
                finish_tail(ctx, hir, tail, tail_tv);
            }
            emit_type_param_value_errors(ctx);
            return;
        }
        let tail_tv = gen_expr(ctx, hir, tail);
        if tail_is_exhaustive(hir, tail) {
            let span = expr_span(hir, tail);
            let reason = return_reason(ctx);
            ctx.coerce_because(tail_tv, ctx.return_ty, tail, span, reason);
        }
    }
    emit_type_param_value_errors(ctx);
}

/// When this body is a parameter's default value, the param's view (see
/// `AstParam::view`): the default entity is the param, its parent the callee.
fn default_value_view(ctx: &InferCtx<'_>) -> Option<bool> {
    let callee = ctx.query_ctx.parent_of(ctx.owner)?;
    let callable = ctx.query_ctx.get::<Callable>(callee)?;
    callable
        .params
        .iter()
        .find(|p| p.default_entity == Some(ctx.owner))?
        .view()
}

/// A returned value (tail or `return e`) is a value position: a
/// ref-returning call decays to the pointee when the declared return type is
/// non-ref (#194). When the return type IS `&T` the ref stays — the
/// return-position borrow / ref-to-ref pass-through in `solve_coerce`
/// handles it. Call before generating `value`.
fn mark_return_value(ctx: &mut InferCtx<'_>, hir: &HirBody, value: HirExprId) {
    match ctx.slot(ctx.resolve(ctx.return_ty)) {
        TySlot::Resolved(TyKind::Ref { mutating: true, .. }) => {
            mark_mutating_place_read(ctx, hir, value)
        },
        TySlot::Resolved(TyKind::Ref { .. }) => {},
        _ => mark_arm_value(ctx, hir, value),
    }
}

/// A value returned as `&mutating T` lends a mutable place: a subscript or
/// computed-property read there (`self.v(0)`, `xs(0)`) goes through its
/// `mutating ref` (see `mutating_place_reads`). Walks block tails and
/// `if`/`match` branches, the value's leaves.
fn mark_mutating_place_read(ctx: &mut InferCtx<'_>, hir: &HirBody, id: HirExprId) {
    match &hir.exprs[id] {
        HirExpr::Block { body, .. } => {
            if let Some(tail) = body.tail_expr {
                mark_mutating_place_read(ctx, hir, tail);
            }
        },
        HirExpr::If {
            then_body,
            else_body,
            ..
        } => {
            let tails = [Some(then_body), else_body.as_ref()];
            for tail in tails.into_iter().flatten().filter_map(|b| b.tail_expr) {
                mark_mutating_place_read(ctx, hir, tail);
            }
        },
        HirExpr::Match { arms, .. } => {
            for arm in arms {
                mark_mutating_place_read(ctx, hir, arm.body);
            }
        },
        _ => {
            ctx.mutating_place_reads.insert(id);
        },
    }
}

/// The return-tail coerce for a tail `check_expr` could not push into.
fn finish_tail(ctx: &mut InferCtx<'_>, hir: &HirBody, tail: HirExprId, tail_tv: TyVar) {
    let span = expr_span(hir, tail);
    let reason = return_reason(ctx);
    ctx.coerce_because(tail_tv, ctx.return_ty, tail, span, reason);
}

/// Report type parameters used as standalone values (not consumed by
/// MethodCall/Call).
fn emit_type_param_value_errors(ctx: &mut InferCtx<'_>) {
    let stale_defs: Vec<Span> = ctx.type_param_defs.drain().map(|(_, s)| s).collect();
    for span in stale_defs {
        ctx.report_error(InferError::TypeParamAsValue { span });
    }
}

/// `check(e, E@r)` (bidi design §2.1). Introduction forms (`if`/`match`/
/// block/array/dictionary) push `E` inward and coerce at their leaves; the
/// result's `.1` is then `true` and the caller must not coerce `e` again.
/// Otherwise `e` is synthesized (`.1` is `false`) and the caller coerces as
/// before. `E` is pushed only when its head is already known — an open var
/// gives the leaves nothing to promote against, and pushing it would only
/// change which arm fixes the type.
fn check_expr(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    id: HirExprId,
    expected: TyVar,
    reason: Reason,
) -> (TyVar, bool) {
    // Pushed into every check leaf whose expected head is known (maintainer
    // ruling 2026-10-23 approved the resulting diagnostic rewording, §14
    // risk 7). A ref expectation keeps the synth path: ref decay and the
    // return-position borrow rules live in `solve_coerce`.
    // An unknown expectation is still read by a closure literal headed for
    // a `some` holder (`closure_destination`).
    let closure_holder =
        is_closure_literal(hir, id) && closure_destination(ctx, expected).is_some();
    if (!expectation_known(ctx, expected) && !closure_holder) || expected_is_ref(ctx, expected) {
        return (gen_expr(ctx, hir, id), false);
    }
    ctx.expectation = Some((expected, reason));
    ctx.expectation_pushed = false;
    let tv = gen_expr(ctx, hir, id);
    // A form that does not consume the expectation leaves it unread only if
    // `gen_expr` never ran; it always takes it on entry.
    ctx.expectation = None;
    let pushed = std::mem::take(&mut ctx.expectation_pushed);
    (tv, pushed)
}

/// Check a leaf against `expected`: push into a nested introduction form,
/// or synthesize and coerce (the one place `FromValue` promotion may fire).
fn check_leaf(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    id: HirExprId,
    expected: TyVar,
    reason: Reason,
) {
    let (tv, pushed) = check_expr(ctx, hir, id, expected, reason.clone());
    if !pushed {
        mark_synth_pending(ctx, hir, id, tv);
        let span = expr_span(hir, id);
        ctx.coerce_because(tv, expected, id, span, reason);
    }
}

/// Record a leaf whose type its own call/method/operator constraint will
/// produce (see `InferCtx::synth_pending_exprs`).
fn mark_synth_pending(ctx: &mut InferCtx<'_>, hir: &HirBody, id: HirExprId, tv: TyVar) {
    // A field or tuple index is typed by its member resolution, so it waits
    // too: `let x: Int64? = s.count` must not unify `count` with the target.
    // Sugar is transparent: `a?.n += 1` checks `Sugar(CompoundAssign,
    // addAssign(…))`, whose type is the protocol call's.
    let mut leaf = id;
    while let HirExpr::Sugar { inner, .. } = hir.exprs[leaf] {
        leaf = inner;
    }
    let computed = matches!(
        hir.exprs[leaf],
        HirExpr::Call { .. }
            | HirExpr::MethodCall { .. }
            | HirExpr::ProtocolCall { .. }
            | HirExpr::Field { .. }
            | HirExpr::TupleIndex { .. }
    );
    if computed
        && matches!(
            ctx.slot(ctx.resolve(tv)),
            TySlot::Unresolved { literal: None }
        )
    {
        ctx.synth_pending_exprs.insert(id);
    }
}

/// `check` for a block: its statements, then its tail as a leaf.
fn check_block(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    block: &HirBlock,
    expected: TyVar,
    reason: Reason,
) {
    for &stmt_id in &block.stmts {
        gen_stmt(ctx, hir, stmt_id);
    }
    match block.tail_expr {
        Some(tail) => {
            mark_arm_value(ctx, hir, tail);
            check_leaf(ctx, hir, tail, expected, reason);
        },
        None => {
            // No tail: unit, or `!` when the block diverges — both flow
            // into the expectation like any other value.
            let tv = if block_diverges(hir, &block.stmts) {
                ctx.never()
            } else {
                ctx.tuple(vec![])
            };
            let span = block
                .stmts
                .last()
                .map(|&s| stmt_span(hir, s))
                .unwrap_or_else(|| Span::synthetic(0));
            ctx.equal_because(expected, tv, span, reason);
        },
    }
}

/// Is `tv`'s head known at generation time (so check mode has something to
/// push)?
fn expectation_known(ctx: &InferCtx<'_>, tv: TyVar) -> bool {
    matches!(
        ctx.slot(ctx.resolve(tv)),
        TySlot::Resolved(kind) if !matches!(kind, TyKind::Error)
    )
}

/// A ref expectation (`-> &T`) keeps the synth path: ref decay and the
/// return-position borrow rules live in `solve_coerce` / `EqualDecayed`.
fn expected_is_ref(ctx: &InferCtx<'_>, tv: TyVar) -> bool {
    matches!(
        ctx.slot(ctx.resolve(tv)),
        TySlot::Resolved(TyKind::Ref { .. })
    )
}

// ===== Expression generation =====

/// Generate constraints for an expression, returning its TyVar.
fn gen_expr(ctx: &mut InferCtx<'_>, hir: &HirBody, id: HirExprId) -> TyVar {
    // Only this expression may use a `check_expr` expectation, never a child.
    let expect = ctx.expectation.take();
    let tv = match &hir.exprs[id] {
        // === Literals ===
        HirExpr::Literal { value, .. } => match value {
            HirLiteral::Integer(_) => ctx.fresh_literal(LiteralKind::Integer),
            HirLiteral::Float(_) => ctx.fresh_literal(LiteralKind::Float),
            HirLiteral::String { .. } => ctx.fresh_literal(LiteralKind::String),
            HirLiteral::Char { .. } => ctx.fresh_literal(LiteralKind::Char),
            HirLiteral::Bool(_) => ctx.fresh_literal(LiteralKind::Bool),
            HirLiteral::Null => ctx.fresh_literal(LiteralKind::Null),
        },

        // === References ===
        // `&expr` / `&mutating expr` (named-ref-binding initializer): the
        // result var is a structurally-resolved `Ref { pointee }` from the
        // start — later reads of the binding always see a resolved Ref
        // slot — and BorrowPointee fills the pointee once `inner` resolves.
        HirExpr::Borrow {
            inner,
            mutating,
            span,
        } => {
            let inner_tv = gen_expr(ctx, hir, *inner);
            let pointee = ctx.fresh();
            ctx.borrow_pointee(inner_tv, pointee, span.clone());
            ctx.ref_ty(pointee, *mutating)
        },

        HirExpr::Local(local_id, _) => {
            // Return the TyVar assigned when this local was declared
            ctx.local_types.get(local_id).copied().unwrap_or_else(|| {
                let local = &hir.locals[*local_id];
                kestrel_debug::ktrace!(
                    "hir-lower",
                    "missing local type for {:?} (local_id {:?})",
                    local.name,
                    local_id
                );
                ctx.report_error(InferError::FromHir {
                    span: expr_span(hir, id),
                })
            })
        },

        HirExpr::Def(entity, explicit_type_args, span) => {
            // Read the entity's type from the world via the resolver.
            // For generic entities, this will instantiate fresh TyVars.
            // If explicit type args are provided (e.g., Pointer[UInt8]),
            // use them instead of fresh inference variables.
            let (tv, type_arg_vars) =
                instantiate_entity_with_args(ctx, *entity, explicit_type_args, span);
            // Record type arg vars so MIR lowering can retrieve the resolved types
            if !type_arg_vars.is_empty() {
                // Name the slots by the entity's own params, so an
                // uninferred one is E105 (`f()` for `func f[T]()`). Slots
                // that aren't the entity's own (a type param's `A.make()`)
                // stay unnamed and unreported, as before.
                if let Some(tp) = ctx.query_ctx.get::<TypeParams>(*entity)
                    && tp.0.len() == type_arg_vars.len()
                {
                    let params = tp.0.iter().map(|&p| Some(p)).collect();
                    ctx.type_arg_params.insert(id, params);
                }
                ctx.record_type_args(id, type_arg_vars, span.clone());
            }
            // Track type parameter references — invalid unless consumed by MethodCall/Call
            if ctx.query_ctx.get::<NodeKind>(*entity) == Some(&NodeKind::TypeParameter) {
                ctx.type_param_defs.insert(id, span.clone());
            }
            tv
        },

        // A type in expression position (`B.Item` in `B.Item.zero()`), typed
        // exactly as the annotation `-> B.Item` is, so a projection keeps its
        // base and S4's base-aware member lookup can judge it (G17 S5). MIR
        // lowers it to unit, so — like a `Def(TypeParameter)` — it is only
        // valid when consumed as a receiver, callee or field base; tracked in
        // the same set so a bare `let x = Item.Sub;` is reported (G26). A
        // type that already failed to resolve carries its own diagnostic.
        HirExpr::TypeRef { ty, span } => {
            if !matches!(ty, HirTy::Error(_)) {
                ctx.type_param_defs.insert(id, span.clone());
            }
            lower_hir_ty(ctx, ty)
        },

        // Overloaded function reference — can only appear as callee of Call
        HirExpr::OverloadSet { span, .. } => {
            // A receiver-less overload reference used as a bare value.
            ctx.report_error(InferError::AmbiguousMember {
                receiver: None,
                name: "<overloaded function>".into(),
                span: span.clone(),
            })
        },

        // === Calls ===
        HirExpr::Call { callee, args, span } => {
            // A direct callee may carry a ref-returning function type;
            // exempt it from the E491 fn-as-value check.
            ctx.direct_callee_exprs.insert(*callee);
            // Overloaded free function call: emit OverloadedCall constraint
            if let HirExpr::OverloadSet {
                candidates,
                type_args,
                ..
            } = &hir.exprs[*callee]
            {
                let candidates = candidates.clone();
                let type_args = type_args.clone();
                let arg_tvs = gen_call_args(ctx, hir, args);
                let result_tv = ctx.fresh();
                ctx.overloaded_call(candidates, type_args, arg_tvs, result_tv, id, span.clone());
                ctx.expr_types.insert(id, result_tv);
                return result_tv;
            }

            // Struct construction: Def(struct) used as callee. Free-standing
            // type aliases are already dereferenced by name resolution, so
            // `type C = Counter; C(42)` reaches here with Def(Counter).
            // An enum's initializers (`Mode()`, from a derived `Defaultable`
            // or written by hand) resolve the same way, minus memberwise.
            if let HirExpr::Def(entity, explicit_type_args, _) = &hir.exprs[*callee]
                && matches!(
                    ctx.query_ctx.get::<NodeKind>(*entity),
                    Some(NodeKind::Struct | NodeKind::Enum)
                )
            {
                let (arg_tvs, postponed) = gen_call_args_phased(ctx, hir, args);
                let result_tv =
                    gen_struct_init(ctx, *entity, explicit_type_args, &arg_tvs, id, span);
                finish_postponed(ctx, hir, postponed);
                return result_tv;
            }

            // Enum case construction: route through OverloadedCall for label checking
            if let HirExpr::Def(entity, _, _) = &hir.exprs[*callee]
                && ctx.query_ctx.get::<NodeKind>(*entity) == Some(&NodeKind::EnumCase)
                && ctx.query_ctx.get::<Callable>(*entity).is_some()
            {
                let arg_tvs = gen_call_args(ctx, hir, args);
                let result_tv = ctx.fresh();
                ctx.overloaded_call(vec![*entity], vec![], arg_tvs, result_tv, id, span.clone());
                // Early return bypasses the generic insert at the end of gen_expr,
                // so record the expression type here — otherwise MIR lowering finds
                // no type for the enum-case construction and falls back to Error.
                ctx.expr_types.insert(id, result_tv);
                return result_tv;
            }

            // Free-function call with a single Def callee: pre-check labels +
            // arity so mismatches surface as NoMatchingOverload (richer phrasing
            // the tests expect) instead of the generic "wrong number of arguments"
            // / "wrong label" from solve_call. Matching calls fall through to the
            // regular ctx.call path, which handles parent-entity type-param
            // substitution for path-qualified callees (e.g., Pointer[UInt8].nullPointer()).
            if let HirExpr::Def(entity, _, _) = &hir.exprs[*callee]
                && ctx.query_ctx.get::<NodeKind>(*entity) == Some(&NodeKind::Function)
                && let Some(callable) = ctx.query_ctx.get::<Callable>(*entity)
            {
                let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
                let params: Vec<BindParam> = callable.params.iter().map(BindParam::of).collect();
                if let Err(e) = bind_arguments(&params, &arg_labels) {
                    let span = span.clone();
                    let err = match e {
                        BindError::AmbiguousTrailingClosure { candidates, .. } => {
                            InferError::AmbiguousTrailingClosure { candidates, span }
                        },
                        // `greet(name: x)` against `func greet(name: String)`:
                        // say the label is the param's name, not "no overload".
                        BindError::LabelMismatch {
                            arg_label,
                            expected,
                            ..
                        } if names_unlabeled_param(
                            callable
                                .params
                                .iter()
                                .map(|p| (p.label.as_deref(), p.name.as_str())),
                            arg_label.as_deref(),
                        ) =>
                        {
                            InferError::LabelMismatch {
                                expected,
                                got: arg_label,
                                got_is_param_name: true,
                                span,
                            }
                        },
                        _ => InferError::NoMatchingOverload {
                            name: ctx
                                .query_ctx
                                .get::<Name>(*entity)
                                .map(|n| n.0.clone())
                                .unwrap_or_else(|| "<fn>".into()),
                            candidates: Vec::new(),
                            span,
                        },
                    };
                    ctx.type_param_defs.remove(callee);
                    let _ = gen_call_args(ctx, hir, args);
                    return ctx.report_error(err);
                }
            }

            // Emit Call constraint — solver dispatches based on callee type:
            // Function → unify params/return, Named → subscript resolution
            let callee_tv = gen_expr(ctx, hir, *callee);
            // Consuming a Def(TypeParameter) as a Call callee is valid (T() = init)
            ctx.type_param_defs.remove(callee);
            if callee_names_type(ctx, hir, *callee) {
                ctx.type_callee_calls.insert(id);
            }
            let (arg_tvs, postponed) = gen_call_args_phased(ctx, hir, args);
            record_call_arg_slots(ctx, hir, *callee, &arg_tvs, id);
            bind_skipped_default_type_params(ctx, hir, *callee, &arg_tvs, span);

            // If the callee is a known function returning Never (e.g., lang.panic),
            // use Never directly so divergence propagates through control flow.
            let result_tv = if let HirExpr::Def(entity, _, _) = &hir.exprs[*callee] {
                if let Some(HirTy::Never(_)) =
                    ctx.query_ctx.query(kestrel_hir_lower::LowerTypeAnnotation {
                        entity: *entity,
                        root: ctx.root,
                    })
                {
                    ctx.never()
                } else {
                    ctx.fresh()
                }
            } else {
                ctx.fresh()
            };

            ctx.call(callee_tv, arg_tvs, result_tv, id, span.clone());
            finish_postponed(ctx, hir, postponed);
            result_tv
        },

        HirExpr::MethodCall {
            receiver,
            method,
            type_args: explicit_targs,
            args,
            span,
        } => {
            ctx.method_receiver_exprs.insert(*receiver);
            let recv_tv = gen_expr(ctx, hir, *receiver);
            let (arg_tvs, postponed) = gen_call_args_phased(ctx, hir, args);
            let result_tv = ctx.fresh();

            // A MethodCall whose receiver is a type-level reference (struct,
            // enum, protocol, type alias, type parameter) is a static call —
            // e.g. `Counter.getValue()`, `T.staticFn()`, `Pointer[UInt8].nullPointer()`.
            // solve_member uses this to reject instance methods called as static.
            // A `TypeRef` (a projection like `B.Item`, G17 S5) is always one.
            let is_static_ctx = match &hir.exprs[*receiver] {
                HirExpr::TypeRef { .. } => true,
                HirExpr::Def(entity, _, _) => matches!(
                    ctx.query_ctx.get::<NodeKind>(*entity),
                    Some(&NodeKind::Struct)
                        | Some(&NodeKind::Enum)
                        | Some(&NodeKind::Protocol)
                        | Some(&NodeKind::TypeAlias)
                        | Some(&NodeKind::TypeParameter)
                ),
                _ => false,
            };

            let has_explicit = explicit_targs.as_ref().is_some_and(|a| !a.is_empty());

            // Consuming a Def(TypeParameter) as a MethodCall receiver is valid
            if is_static_ctx {
                ctx.type_param_defs.remove(receiver);
            }

            let Some(method_str) = method.as_str() else {
                // Parser already reported "expected identifier after `.`";
                // short-circuit to Error so downstream constraints absorb.
                ctx.poison(result_tv);
                finish_postponed(ctx, hir, postponed);
                return result_tv;
            };

            if !is_static_ctx {
                require_known_receiver(ctx, recv_tv, method_str, span);
            }

            if is_static_ctx {
                let ext_args = if has_explicit {
                    explicit_targs.clone().unwrap()
                } else {
                    Vec::new()
                };
                ctx.member_static(
                    recv_tv,
                    method_str,
                    arg_tvs,
                    result_tv,
                    id,
                    true,
                    ext_args,
                    span.clone(),
                );
            } else if has_explicit {
                ctx.member_with_type_args(
                    recv_tv,
                    method_str,
                    arg_tvs,
                    result_tv,
                    id,
                    true,
                    explicit_targs.clone().unwrap(),
                    span.clone(),
                );
            } else {
                ctx.member(
                    recv_tv,
                    method_str,
                    arg_tvs,
                    result_tv,
                    id,
                    true,
                    span.clone(),
                );
            }
            finish_postponed(ctx, hir, postponed);
            result_tv
        },

        HirExpr::ProtocolCall {
            receiver,
            protocol,
            method,
            requirement,
            args,
            from_operator,
            span,
            ..
        } => {
            if let Some(requirement) = requirement {
                ctx.protocol_call_requirements.insert(id, *requirement);
            }
            // `.Case == x`: a bare implicit-member left operand has no type of
            // its own, so type the right operand first and check `.Case`
            // against it, as `x == .Case` already is through the parameter.
            let (recv_tv, arg_tvs) = if *from_operator
                && is_bare_implicit_member(hir, *receiver)
                && is_homogeneous_comparison(ctx, *protocol)
            {
                let arg_tvs = gen_call_args(ctx, hir, args);
                let recv_tv = match arg_tvs.as_slice() {
                    [arg] => check_expr(ctx, hir, *receiver, arg.ty, Reason::Unspecified).0,
                    _ => gen_expr(ctx, hir, *receiver),
                };
                (recv_tv, arg_tvs)
            } else {
                let recv_tv = gen_expr(ctx, hir, *receiver);
                (recv_tv, gen_call_args(ctx, hir, args))
            };
            let result_tv = ctx.fresh();

            // A `for` loop's `iter()`: whether it is called at all depends on
            // the iterable's type (an Iterator is used as-is).
            // (No early `return`: the arm's value must reach the
            // `expr_types` record at the end of `gen_expr`.)
            if ctx.for_loop_iter_calls.contains(&id) {
                ctx.protocol_dispatch_members.insert(id);
                ctx.for_loop_iterator(recv_tv, result_tv, *protocol, id, span.clone());
                result_tv
            } else {
                // Receiver must conform to the protocol. When this ProtocolCall
                // sits inside a Sugar wrapper (the desugaring's primary call),
                // emit a poisoning Conforms so a non-conforming receiver poisons
                // recv_tv. The downstream Member constraint then sees an Error
                // receiver and absorbs without emitting "no member" cascades.
                if ctx.poison_protocol_call_recv_on_failure.contains(&id) {
                    let origin = match ctx.compound_place_calls.contains(&id) {
                        true => crate::constraint::ConformsOrigin::CompoundPlace(*receiver),
                        false => crate::constraint::ConformsOrigin::Expr,
                    };
                    ctx.conforms_poisoning(recv_tv, *protocol, span.clone(), origin);
                } else {
                    ctx.conforms(recv_tv, *protocol, span.clone());
                }
                let Some(method_str) = method.as_str() else {
                    ctx.poison(result_tv);
                    return result_tv;
                };
                // Operators / for-in / try desugar to ProtocolCall. Their method
                // lookup must NOT trigger the lazy Indirection peel — a wrapper's
                // `==` forwards via `extend W: Equatable`, never by peeling the
                // member to the pointee (which would coerce the argument; R7).
                ctx.protocol_dispatch_members.insert(id);
                if *from_operator {
                    ctx.operator_members.insert(id, *protocol);
                    ctx.operator_receivers.insert(id, *receiver);
                    unify_literal_operands(ctx, *protocol, recv_tv, &arg_tvs);
                    type_literal_operator(
                        ctx,
                        *protocol,
                        method,
                        recv_tv,
                        &arg_tvs,
                        expect.as_ref(),
                    );
                }
                // An operator over a still-open literal gets its result's shape
                // now (`100..=200` → `ClosedRange[ℓ]`), so a later bound or
                // annotation on the result can pin the literal (bidi P5: the
                // walker, not the end of the body).
                if *from_operator && open_literal(ctx, recv_tv).is_some() {
                    crate::solver::project_operator_shape(
                        ctx, recv_tv, result_tv, method_str, &arg_tvs,
                    );
                }
                // Resolve method on the protocol
                ctx.member(
                    recv_tv,
                    method_str,
                    arg_tvs,
                    result_tv,
                    id,
                    true,
                    span.clone(),
                );
                result_tv
            }
        },

        // === Member access ===
        HirExpr::Field {
            base, name, span, ..
        } => {
            let base_tv = gen_expr(ctx, hir, *base);
            let result_tv = ctx.fresh();

            // Field access through a type-param ref (T.staticProp) or a
            // projection (`B.Item.staticProp`) is a static protocol-property
            // access — analogous to T.method() in MethodCall. Consume the base
            // so it isn't flagged as a stray type-as-value at end of inference.
            if matches!(&hir.exprs[*base], HirExpr::TypeRef { .. })
                || matches!(
                    &hir.exprs[*base],
                    HirExpr::Def(entity, _, _) if ctx.query_ctx.get::<NodeKind>(*entity)
                        == Some(&NodeKind::TypeParameter)
                )
            {
                ctx.type_param_defs.remove(base);
            }

            match name {
                HirName::Name(name_str) => {
                    if !is_type_level(ctx, hir, *base) {
                        require_known_receiver(ctx, base_tv, name_str, span);
                    }
                    // Member constraint with no args (field/property access)
                    ctx.member(
                        base_tv,
                        name_str,
                        vec![],
                        result_tv,
                        id,
                        false,
                        span.clone(),
                    );
                },
                HirName::Missing => {
                    // Parser already reported "expected identifier after `.`".
                    // Silently bind the result to Error so downstream constraints
                    // absorb without cascading "name not found" diagnostics.
                    ctx.poison(result_tv);
                },
            }
            result_tv
        },

        HirExpr::TupleIndex {
            base, index, span, ..
        } => {
            let base_tv = gen_expr(ctx, hir, *base);
            let result_tv = ctx.fresh();
            ctx.constraints
                .push(crate::constraint::Constraint::TupleIndex {
                    tuple: base_tv,
                    index: *index as usize,
                    result: result_tv,
                    span: span.clone(),
                });
            result_tv
        },

        // === Implicit member (.CaseName) ===
        HirExpr::ImplicitMember {
            owner,
            name,
            args,
            requirement,
            span,
        } => {
            // A written owner (`Opt[Int64].Some(1)`, `Opt.None`, `Self.Some`)
            // is a type-level receiver: typed like any other (bare `Opt` gets
            // fresh args, `Self` the enclosing instantiation) and consumed here.
            let owner_tv = owner.map(|o| {
                let tv = gen_expr(ctx, hir, o);
                ctx.type_param_defs.remove(&o);
                tv
            });
            let arg_tvs = args
                .as_ref()
                .map(|a| gen_call_args(ctx, hir, a))
                .unwrap_or_default();
            // An interpolation's `init(interpolation:)` is the literal itself:
            // its type comes from context, else the default (`String`).
            let result_tv = if ctx.interpolation_results.remove(&id) {
                ctx.fresh_literal(LiteralKind::StringInterpolation)
            } else {
                ctx.fresh()
            };

            // A desugaring's requirement call (`try`'s `fromResidual`): `Self`
            // is the expected type, i.e. the value's own type. (No early
            // `return`: the value must reach the `expr_types` record at the
            // end of `gen_expr`, which MIR lowering reads as the call's Self.)
            // A desugaring's lang-item case (`.Some(x)` from `lazy`, `?.`,
            // `throw`): the case entity is pinned, so its home is the case's
            // own enum — never a lookup of its spelling on the expected type.
            let pinned_case = requirement
                .filter(|&r| ctx.query_ctx.get::<NodeKind>(r) == Some(&NodeKind::EnumCase));
            if let Some(case) = pinned_case {
                let Some((home_enum, name_str)) = ctx.query_ctx.parent_of(case).zip(name.as_str())
                else {
                    ctx.poison(result_tv);
                    return result_tv;
                };
                // Check mode: an expected type that IS the case's enum is the
                // home (so the payload is checked against it in place);
                // otherwise the enum with fresh args.
                let expected_home = expect.as_ref().map(|(e, _)| *e).filter(|&e| {
                    matches!(
                        ctx.slot(ctx.resolve(e)),
                        TySlot::Resolved(TyKind::Enum { entity, .. }) if *entity == home_enum
                    )
                });
                let home = match expected_home {
                    Some(home) => home,
                    None => {
                        let params: Vec<Entity> = ctx
                            .query_ctx
                            .get::<TypeParams>(home_enum)
                            .map(|tp| tp.0.clone())
                            .unwrap_or_default();
                        let args: Vec<TyVar> = params.iter().map(|_| ctx.fresh()).collect();
                        ctx.named(home_enum, args)
                    },
                };
                ctx.equal(result_tv, home, span.clone());
                ctx.implicit(result_tv, name_str, arg_tvs, result_tv, id, span.clone());
                result_tv
            } else if let Some(requirement) = requirement {
                crate::solver::requirement_call(
                    ctx,
                    *requirement,
                    result_tv,
                    &arg_tvs,
                    result_tv,
                    id,
                    span.clone(),
                );
                result_tv
            } else if let Some(name_str) = name.as_str() {
                // Check mode (bidi §2.1): look `.Case` up on the expected type,
                // or on its promotion target (`.Red` against `Color?` is a
                // `Color`, then promoted by the caller's coercion).
                // With a written owner, that type is the home — the context only
                // checks the result afterwards.
                let home = owner_tv.or_else(|| {
                    expect
                        .as_ref()
                        .and_then(|(e, _)| implicit_case_home(ctx, *e, name_str))
                });
                if let Some(home) = home {
                    ctx.equal(result_tv, home, span.clone());
                }
                // Implicit constraint: decided here against the home just
                // equated (or queued while the expected type is still open).
                ctx.implicit(result_tv, name_str, arg_tvs, result_tv, id, span.clone());
                result_tv
            } else {
                // `.` with no name yet, which the parser reported. It takes
                // the type expected here, so that an editor can list that
                // type's cases.
                match expect {
                    Some((expected, _)) => ctx.equal(result_tv, expected, span.clone()),
                    None => ctx.poison(result_tv),
                }
                result_tv
            }
        },

        // === Control flow ===
        HirExpr::If {
            condition,
            then_body,
            else_body,
            span,
        } => {
            // Condition type is not constrained during inference.
            // Like lib1, validation of BooleanConditional conformance
            // happens in a later pass. This avoids i1/Bool mismatches
            // when stdlib code uses lang intrinsics directly in conditions.
            // A condition is read by value, so a ref-returning call
            // (`flags(i)` on an `Array[Bool]`) decays to its pointee.
            mark_arm_value(ctx, hir, *condition);
            let _cond_tv = gen_expr(ctx, hir, *condition);

            // Check mode: every arm is checked against the expectation, so a
            // bare arm value promotes at its own leaf (D7).
            if let (Some((expected, reason)), Some(else_block)) = (expect.clone(), else_body)
                && !is_guard_if(hir, id)
            {
                check_block(ctx, hir, then_body, expected, reason.clone());
                check_block(ctx, hir, else_block, expected, reason);
                ctx.expectation_pushed = true;
                ctx.expr_types.insert(id, expected);
                return expected;
            }

            // Arm values are value positions (decay registries are read when
            // a member solves, so register before generating).
            if else_body.is_some() {
                mark_arm_value_block(ctx, hir, then_body);
            }
            if let Some(else_block) = else_body.as_ref().filter(|_| !is_guard_if(hir, id)) {
                mark_arm_value_block(ctx, hir, else_block);
            }
            let then_tv = gen_block(ctx, hir, then_body);

            if let Some(else_block) = else_body {
                let else_tv = gen_block(ctx, hir, else_block);
                let result_tv = ctx.fresh();
                // Both branches must agree — use block value spans so
                // errors point at the mismatched expression, not the if keyword
                let then_span = block_value_span(hir, then_body).unwrap_or_else(|| span.clone());
                // Decayed equate (stage 2b): a ref-binding arm decays to its
                // pointee UNLESS the result position is itself a ref —
                // deferred for local reads (pattern-payload ref bindings
                // resolve after generation), eager-peel otherwise.
                match then_body.tail_expr {
                    Some(tail) => equate_decaying_value(
                        ctx,
                        hir,
                        tail,
                        then_tv,
                        result_tv,
                        then_span.clone(),
                        Reason::Unspecified,
                    ),
                    None => ctx.equal(then_tv, result_tv, then_span.clone()),
                }
                // Guard desugars to `if cond {} else { body }` where the
                // else block is required to diverge. Don't equate its value
                // type with the empty then branch — the guard divergence
                // analyzer is responsible for enforcing divergence.
                if !is_guard_if(hir, id) {
                    let else_span =
                        block_value_span(hir, else_block).unwrap_or_else(|| span.clone());
                    match else_block.tail_expr {
                        Some(tail) => equate_decaying_value(
                            ctx,
                            hir,
                            tail,
                            else_tv,
                            result_tv,
                            else_span,
                            Reason::FirstArm(then_span),
                        ),
                        None => ctx.equal_because(
                            else_tv,
                            result_tv,
                            else_span,
                            Reason::FirstArm(then_span),
                        ),
                    }
                }
                result_tv
            } else {
                // No else: expression has unit type
                ctx.tuple(vec![])
            }
        },

        HirExpr::Match {
            scrutinee,
            arms,
            source,
            span,
        } => {
            ctx.scrutinee_exprs.insert(*scrutinee);
            if hir.arms_borrow_mode(arms) == Some(true) {
                ctx.mutating_place_reads.insert(*scrutinee);
            }
            let scrut_tv = gen_expr(ctx, hir, *scrutinee);
            // Stage-1 transparent place: a scrutinee is a VALUE context, so a
            // ref-returning call used as a scrutinee must bind its result var
            // to the POINTEE (decay) — recorded here, enacted by
            // `bind_call_result` when the member resolves. Patterns stay
            // wired directly to the scrutinee var (an earlier fresh-var
            // indirection broke array/tuple pattern generation, which
            // inspects the scrutinee's resolution). Registered above, before
            // generation.
            // A ref-binding scrutinee (`match r`) matches its POINTEE —
            // patterns never see a ref (the MIR scrutinee decay copies).
            let scrut_tv = peel_ref_tv(ctx, scrut_tv);
            // Patterns are checked against a synthesized scrutinee (bidi
            // §6.1 / P3f): settle it first, so binders get their types here
            // rather than from a deferred ImplicitPat.
            settle_open_value(ctx, scrut_tv);
            let result_tv = ctx.fresh();
            // An optional-chain bind is always checked against `Optional[α]`
            // (wrap-or-flatten at the tail leaf); an outer expectation pins α.
            let had_expect = expect.is_some();
            let expect = match source {
                MatchSource::OptionalChain => optional_chain_expectation(ctx, expect, span),
                _ => expect,
            };

            // Empty match has no arms to pin the result type. An analyzer
            // reports the `empty match` diagnostic — poison the result so a
            // cascading "could not infer type" doesn't obscure the real error.
            if arms.is_empty() {
                ctx.poison(result_tv);
            }

            // The first arm's value fixes the result type; it is the reason
            // for a later arm's mismatch.
            let mut first_arm_span: Option<Span> = None;
            for arm in arms {
                // Pattern constrains scrutinee type
                gen_pat(ctx, hir, arm.pattern, scrut_tv, *source);

                // Guard must be bool
                if let Some(guard) = arm.guard {
                    // Guard type validated later (same as if-condition)
                    mark_arm_value(ctx, hir, guard);
                    let _guard_tv = gen_expr(ctx, hir, guard);
                }

                // Body must match result type — use the arm body's span so
                // mismatch diagnostics point at the offending arm, not the
                // match keyword. Never-arms don't pin the result (see the
                // `Never` branch in `unify`); if every arm turns out to be
                // Never, `default_never_fallback` settles it.
                // Arm-value decay applies only where the arm value is the
                // user's expression. GuardLet is CPS-desugared — its pattern
                // arm is the CONTINUATION, and marking it would decay a legal
                // ref return at the tail of a `-> &T` function containing a
                // `guard let`. The remaining sources have synthetic arm
                // values (unit/Never/ControlFlow).
                if matches!(
                    *source,
                    MatchSource::UserMatch | MatchSource::IfLet | MatchSource::OptionalChain
                ) {
                    mark_arm_value(ctx, hir, arm.body);
                }
                if let Some((expected, reason)) = expect.clone() {
                    if *source == MatchSource::OptionalChain {
                        // Wrap vs flatten is decided by the tail's own
                        // type: never by unifying it early (Q4).
                        ctx.optional_chain_leaves.insert(arm.body);
                    }
                    check_leaf(ctx, hir, arm.body, expected, reason);
                    continue;
                }
                let body_tv = gen_expr(ctx, hir, arm.body);
                let body_span = expr_span(hir, arm.body);
                // Arm values decay to the pointee UNLESS the result position
                // is a ref (stage 2b): deferred for local reads, eager-peel
                // otherwise.
                let reason = first_arm_span
                    .clone()
                    .map_or(Reason::Unspecified, Reason::FirstArm);
                first_arm_span.get_or_insert_with(|| body_span.clone());
                equate_decaying_value(ctx, hir, arm.body, body_tv, result_tv, body_span, reason);
            }
            if let Some((expected, _)) = expect.filter(|_| !arms.is_empty()) {
                ctx.equal(result_tv, expected, span.clone());
                // Only an expectation the caller pushed was consumed here.
                ctx.expectation_pushed |= had_expect;
            }
            result_tv
        },

        HirExpr::Loop { label, body, .. } => {
            let break_tv = ctx.fresh();
            ctx.loop_break_tys.push((label.clone(), break_tv));
            gen_block(ctx, hir, body);
            ctx.loop_break_tys.pop();
            // If no break reached this loop, break_tv stays Unresolved
            // and never-fallback defaults it to Never.
            ctx.never_fallback_targets.insert(break_tv);
            break_tv
        },

        HirExpr::Break { label, .. } => {
            let unit_tv = ctx.tuple(vec![]);
            if let Some((_lbl, break_tv)) = label
                .as_ref()
                .and_then(|l| {
                    ctx.loop_break_tys
                        .iter()
                        .rev()
                        .find(|(k, _)| k.as_deref() == Some(l))
                })
                .or_else(|| ctx.loop_break_tys.last())
                .cloned()
            {
                let _ = unify::unify(ctx, unit_tv, break_tv);
            }
            ctx.never()
        },

        HirExpr::Continue { .. } => ctx.never(),

        HirExpr::Return { value, span } => {
            if let Some(val) = value {
                // A `return e;` statement is a value position, identical to
                // the return-tail. Checked against the return type like the
                // tail (bidi §2.1), so introduction forms see it — a tuple
                // literal needs it to keep refs its `(&T, U)` slots pin.
                mark_return_value(ctx, hir, *val);
                let reason = return_reason(ctx);
                let (val_tv, pushed) = if expectation_known(ctx, ctx.return_ty) {
                    check_expr(ctx, hir, *val, ctx.return_ty, reason.clone())
                } else {
                    (gen_expr(ctx, hir, *val), false)
                };
                if !pushed {
                    mark_synth_pending(ctx, hir, *val, val_tv);
                    ctx.coerce_because(val_tv, ctx.return_ty, *val, span.clone(), reason);
                }
            } else {
                // Bare return — coerce unit against return type so
                // `return` in a non-void function is a type mismatch
                let unit_tv = ctx.tuple(vec![]);
                let reason = return_reason(ctx);
                ctx.coerce_because(unit_tv, ctx.return_ty, id, span.clone(), reason);
            }
            ctx.never()
        },

        // === Assignment ===
        HirExpr::Assign {
            target,
            value,
            span,
        } => {
            // A `&mutating T`-returning target types as the pointee
            // (bind_call_result decay) so the value Coerce is `T -> T`.
            ctx.assign_target_exprs.insert(*target);
            // The RHS is a copy-out value position: a ref-returning call decays
            // to the pointee, whether the target is a plain place (`x = b.peek()`)
            // or a ref place written through (`arr.mutableAt(0) = arr.at(1)`).
            // Without this, `bind_call_result` binds the call result to the raw
            // `&T` before the assignment coerce can decay it, manufacturing a
            // bogus "expected T got &T" (#194). A non-call RHS (e.g. `&x`) is
            // inert to the decay set, so rebind-style stores are unaffected.
            mark_arm_value(ctx, hir, *value);
            let target_tv = gen_expr(ctx, hir, *target);
            // A collection literal is checked against a target whose type is
            // already known (`shapes = [Sq(), Rc()]` into `[any Shape]`), as
            // in a `let` with an annotation; the store below still coerces.
            // A closure literal is checked against the target too, so its
            // parameters are typed (`handlers(k) = { it.count }`). A
            // subscript target's place type is bound by its member
            // resolution, so solve that first, as for a postponed argument.
            let value_tv = if is_closure_literal(hir, *value) {
                // Solve the target first: a subscript place is typed by its
                // member resolution, as for a postponed closure argument,
                // which a literal index (`list(0) = { … }`) must not hold up.
                settle_open_value(ctx, target_tv);
                check_expr(
                    ctx,
                    hir,
                    *value,
                    target_tv,
                    Reason::Assign(expr_span(hir, *target)),
                )
                .0
            } else if is_collection_literal(hir, *value) {
                check_expr(
                    ctx,
                    hir,
                    *value,
                    target_tv,
                    Reason::Assign(expr_span(hir, *target)),
                )
                .0
            } else {
                gen_expr(ctx, hir, *value)
            };
            // Route through AssignTarget, which picks store-through vs plain
            // coerce once the target resolves — and crucially DEFERS while the
            // target is still unresolved. A LOCAL target may resolve late
            // (pattern-payload bindings); a subscript/accessor CALL target's
            // result var is bound asynchronously by `solve_member` to the
            // setter's place type (e.g. a Dictionary subscript's `V?`), so an
            // eager coerce would pin it to the RHS type first and then hard-fail
            // when the place type arrives (#179). Deferral lets the place type
            // win, so `d("a") = 3` coerces `Int64 -> Optional[Int64]`.
            // A ref-returning call target is already decayed to its pointee by
            // bind_call_result, so it takes the plain-coerce branch unchanged (#194).
            let route_via_assign_target = matches!(
                hir.exprs[*target],
                HirExpr::Local(..) | HirExpr::Call { .. } | HirExpr::MethodCall { .. }
            );
            if route_via_assign_target {
                match hir.exprs[*target] {
                    HirExpr::Local(local, _) if hir.locals[local].is_mut => {
                        ctx.rebind_values.insert(*value);
                    },
                    HirExpr::Local(..) => {},
                    _ => {
                        ctx.place_assign_values.insert(*value);
                    },
                }
                ctx.assign_target(value_tv, target_tv, *value, span.clone());
            } else {
                let reason = Reason::Assign(expr_span(hir, *target));
                ctx.coerce_because(value_tv, target_tv, *value, span.clone(), reason);
            }
            ctx.tuple(vec![]) // assignment returns unit
        },

        // === Closures ===
        HirExpr::Closure { params, body, .. } => {
            // Mark this expr as a closure *literal* so `solve_call` may upgrade
            // its inferred param convention (the no-annotation `MutBorrow`
            // inference applies to literals only, not named function values).
            ctx.closure_literal_exprs.insert(id);
            let expected_fn = expect.map(|(e, _)| e);
            match expected_fn.and_then(|e| closure_destination(ctx, e)) {
                Some(mut dest) => {
                    // Only a borrowed or `mutating` argument (a view arg)
                    // is sure not to outlive the caller's frame. A literal
                    // handed over to keep (a `consuming` parameter the
                    // callee may store, like an iterator adapter) owns its
                    // captures, as an `any` closure does.
                    dest.owned |= !ctx.view_args.contains_key(&id);
                    gen_concrete_closure(ctx, hir, id, params, body, dest)
                },
                None => {
                    let tv = gen_closure(ctx, hir, id, params, body, expected_fn);
                    let root = ctx.resolve(tv);
                    ctx.closure_literal_tvs.insert(root, id);
                    tv
                },
            }
        },

        // === Aggregates ===
        HirExpr::Array { elements, span } => {
            // Tie elements to `target.Element` via an Associated constraint, so
            // when the array literal is coerced into a custom target type (e.g.
            // `MyList` with `type Element = Int64`) the element type flows back
            // to each literal element. Falls back to fresh on the default path.
            let arr_tv = ctx.fresh_literal(LiteralKind::Array);
            ctx.literal_spans.insert(arr_tv, span.clone());
            let conformer =
                adopt_conformer_expectation(ctx, arr_tv, &expect, LiteralKind::Array, span);
            let elem_tv = ctx.fresh();
            associated_builtin(ctx, arr_tv, Builtin::ArrayLiteralElement, elem_tv, span);
            // Bidirectional hint: if the enclosing `let` annotated this array
            // with `Array[E]`, pre-seed `elem_tv` with `E` before element
            // constraints run — or, for a conformer target (`let v: J = [...]`),
            // `elem_tv` is already `J.Element`. This way each element is
            // compared against the target element type, not against whatever
            // literal kind the first element happens to have.
            let hint = expect
                .as_ref()
                .and_then(|(expected, _)| extract_array_elem_hint(ctx, *expected))
                .or_else(|| (conformer && expectation_known(ctx, elem_tv)).then_some(elem_tv));
            let hinted = match hint {
                Some(hint_elem) => {
                    if hint_elem != elem_tv {
                        ctx.equal(elem_tv, hint_elem, span.clone());
                    }
                    true
                },
                None => false,
            };
            // Without an annotation's hint, the first element fixes the
            // element type and is the reason for every later mismatch.
            let first_span = elements.first().map(|&e| expr_span(hir, e));
            for (i, &e) in elements.iter().enumerate() {
                // Literal elements always decay refs to owned (stage 1.5).
                mark_arm_value(ctx, hir, e);
                ctx.collection_elements.insert(e);
                // Check mode: an element is a leaf checked against the
                // expected element type, so it may promote (D7).
                if let Some(h) = hint
                    && expectation_known(ctx, h)
                {
                    check_leaf(ctx, hir, e, elem_tv, Reason::Unspecified);
                    continue;
                }
                let e_tv = gen_expr(ctx, hir, e);
                let e_span = expr_span(hir, e);
                // A slice element stays the pointee: a collection's element
                // must be Static, which a ref never is, and the unsized
                // pointee fails with the clearer "it is unsized" detail.
                let e_tv = peel_ref_tv(ctx, e_tv);
                let reason = match &first_span {
                    Some(first) if i > 0 && !hinted => Reason::Element(first.clone()),
                    _ => Reason::Unspecified,
                };
                // Order (elem_tv, e_tv) so diagnostics read "expected <target>
                // got <element>" rather than the reverse.
                ctx.equal_because(elem_tv, e_tv, e_span, reason);
            }
            arr_tv
        },

        HirExpr::Dict { entries, span } => {
            let dict_tv = ctx.fresh_literal(LiteralKind::Dictionary);
            ctx.literal_spans.insert(dict_tv, span.clone());
            let conformer =
                adopt_conformer_expectation(ctx, dict_tv, &expect, LiteralKind::Dictionary, span);
            let key_tv = ctx.fresh();
            let val_tv = ctx.fresh();
            associated_builtin(ctx, dict_tv, Builtin::DictionaryLiteralKey, key_tv, span);
            associated_builtin(ctx, dict_tv, Builtin::DictionaryLiteralValue, val_tv, span);
            let expected_entry = expect
                .as_ref()
                .and_then(|(expected, _)| extract_dict_entry_hint(ctx, *expected));
            if let Some((hint_key, hint_val)) = expected_entry {
                ctx.equal(key_tv, hint_key, span.clone());
                ctx.equal(val_tv, hint_val, span.clone());
            }
            // A conformer target (`let v: J = ["k": 1, "n": null]`) already
            // knows its `Key`/`Value`: each entry is checked against them, so
            // mixed values each build the target's `Value` and nested literals
            // / implicit members (`.Str(s)`) see it as their expected type.
            let checked_entry =
                (conformer && expectation_known(ctx, key_tv) && expectation_known(ctx, val_tv))
                    .then_some((key_tv, val_tv));
            for entry in entries {
                // Literal entries always decay refs to owned (stage 1.5).
                mark_arm_value(ctx, hir, entry.key);
                mark_arm_value(ctx, hir, entry.value);
                ctx.collection_elements.insert(entry.key);
                ctx.collection_elements.insert(entry.value);
                if let Some((key, value)) = checked_entry {
                    check_leaf(ctx, hir, entry.key, key, Reason::Unspecified);
                    check_leaf(ctx, hir, entry.value, value, Reason::Unspecified);
                    continue;
                }
                // A known value type checks each non-literal value, so
                // `[String: any Shape]` boxes `Sq()` as an array literal does.
                // Literal values keep the acceptance check below.
                let checked_value =
                    expected_entry
                        .map(|(_, hint_val)| hint_val)
                        .filter(|&hint_val| {
                            expectation_known(ctx, hint_val)
                                && literal_kind_for_expr(hir, entry.value).is_none()
                        });
                let k = gen_expr(ctx, hir, entry.key);
                let k = peel_ref_tv(ctx, k);
                let key_span = expr_span(hir, entry.key);
                let value_span = expr_span(hir, entry.value);
                let expected_key = expected_entry
                    .map(|(hint_key, _)| hint_key)
                    .unwrap_or(key_tv);
                let expected_value = expected_entry
                    .map(|(_, hint_value)| hint_value)
                    .unwrap_or(val_tv);
                if !emit_dict_literal_acceptance_error(
                    ctx,
                    hir,
                    expected_key,
                    entry.key,
                    key_span.clone(),
                ) {
                    ctx.equal(key_tv, k, key_span);
                }
                if let Some(hint_val) = checked_value {
                    check_leaf(ctx, hir, entry.value, hint_val, Reason::Unspecified);
                    continue;
                }
                let v = gen_expr(ctx, hir, entry.value);
                let v = peel_ref_tv(ctx, v);
                if !emit_dict_literal_acceptance_error(
                    ctx,
                    hir,
                    expected_value,
                    entry.value,
                    value_span.clone(),
                ) {
                    ctx.equal(val_tv, v, value_span);
                }
            }
            dict_tv
        },

        HirExpr::Tuple { elements, span: _ } => {
            // Local-read elements flow through a decayed equate into a
            // FRESH slot var: an annotation pinning the slot to `&T`
            // (stage 2b ref tuples) keeps the ref; unpinned ref elements
            // decay to owned (the stage-1.5 behavior). Non-local elements
            // keep the eager peel — unless the expected type already pins
            // that slot to a ref (`-> (&Slice[T], &Slice[T])`): then the
            // element keeps its ref and the outer Coerce checks it.
            let ref_slots = expected_tuple_ref_slots(ctx, expect.as_ref(), elements.len());
            let elem_tvs: Vec<TyVar> = elements
                .iter()
                .zip(ref_slots)
                .map(|(&e, ref_slot)| {
                    if ref_slot {
                        return gen_expr(ctx, hir, e);
                    }
                    mark_arm_value(ctx, hir, e);
                    let tv = gen_expr(ctx, hir, e);
                    if value_expr_is_local(hir, e) {
                        let slot = ctx.fresh();
                        ctx.equal_decayed(tv, slot, expr_span(hir, e));
                        slot
                    } else {
                        peel_value_ref_tv(ctx, tv)
                    }
                })
                .collect();
            ctx.tuple(elem_tvs)
        },

        // Block expression: execute stmts, result is the tail expr
        HirExpr::Block { body, .. } => {
            if let (Some((expected, reason)), Some(_)) = (expect.clone(), body.tail_expr) {
                check_block(ctx, hir, body, expected, reason);
                ctx.expectation_pushed = true;
                ctx.expr_types.insert(id, expected);
                return expected;
            }
            let tv = gen_block(ctx, hir, body);
            if let Some(tail) = body.tail_expr {
                propagate_closure_literal(ctx, tail, id);
            }
            tv
        },

        HirExpr::Error { span } => ctx.report_error(InferError::FromHir { span: span.clone() }),

        // `consuming x as? T`'s hit arm: the box is consumed and its payload,
        // a `T`, comes out (the analyzer checks the box can give it up).
        HirExpr::TakePayload { expr, target, .. } => {
            gen_expr(ctx, hir, *expr);
            lower_hir_ty(ctx, target)
        },

        // Sugar wrapper: kind-aware primary-constraint emission for cascade
        // suppression. The relevant inner ProtocolCall expr_id is recorded in
        // `poison_protocol_call_recv_on_failure` BEFORE recursing, so when
        // `gen_expr` reaches that ProtocolCall it emits a poisoning Conforms.
        // Type-of(Sugar) == type-of(inner) (structurally transparent).
        HirExpr::Sugar { kind, inner, .. } => {
            mark_sugar_primary(ctx, hir, *kind, *inner);
            // An interpolation is one literal checked in place (bidi §6.1):
            // its desugared accumulator calls are not user receivers.
            let interp = matches!(kind, kestrel_hir::body::SugarKind::StringInterpolation);
            ctx.interpolation_depth += interp as u32;
            // A placeholder closure (`map(_.name)`) is the closure literal it
            // stands for: the expected function type types its parameter.
            if matches!(kind, kestrel_hir::body::SugarKind::Placeholder) {
                ctx.expectation = expect;
            }
            let result_tv = gen_expr(ctx, hir, *inner);
            ctx.interpolation_depth -= interp as u32;

            propagate_closure_literal(ctx, *inner, id);
            result_tv
        },
    };

    // Record the type for this expression
    ctx.expr_types.insert(id, tv);
    tv
}

/// Carry the closure-*literal* marker outward through a transparent wrapper
/// (`HirExpr::Block`, `HirExpr::Sugar`) — both share the inner expression's
/// TyVar, so the wrapper denotes the same literal.
///
/// The marker gates both retrofits the expected type performs on a literal:
/// the param-convention upgrade (#106) and the closure-kind rewrite (D3). The
/// `Coerce` those read carries the id of whatever expression sits in the
/// argument / initializer slot, which for a wrapped literal is the WRAPPER —
/// without this the retrofit silently misses and the site fails with a
/// spurious E624 / E603.
fn propagate_closure_literal(ctx: &mut InferCtx<'_>, inner: HirExprId, outer: HirExprId) {
    if ctx.closure_literal_exprs.contains(&inner) {
        ctx.closure_literal_exprs.insert(outer);
    }
}

/// Record which inner `ProtocolCall` expr_id is the "primary" for a Sugar
/// wrapper, so the ProtocolCall arm of `gen_expr` emits a poisoning
/// `Conforms` constraint (cascade suppression). Walks the inner shape
/// per-kind; bails silently if the shape doesn't match (defensive — desugar
/// should always produce the canonical shape, but a malformed inner from
/// error recovery shouldn't crash inference).
fn mark_sugar_primary(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    kind: kestrel_hir::body::SugarKind,
    inner: HirExprId,
) {
    use kestrel_hir::body::SugarKind;
    match kind {
        SugarKind::ForLoop => {
            // inner is `Block { stmts: [.., Let { $iter = iter_pcall }], tail_expr: Some(loop) }`
            // — the `$iter` let is the LAST statement (a hidden `$seq` let
            // keeping a temporary iterable alive may precede it). The
            // iter_pcall is poisoned on failure, and resolved by
            // `ForLoopIterator` (iterator used directly vs `iter()`).
            let HirExpr::Block { body, .. } = &hir.exprs[inner] else {
                return;
            };
            let Some(last_stmt) = body.stmts.last() else {
                return;
            };
            let HirStmt::Let {
                value: Some(pcall_id),
                ..
            } = &hir.stmts[*last_stmt]
            else {
                return;
            };
            if !matches!(hir.exprs[*pcall_id], HirExpr::ProtocolCall { .. }) {
                return;
            }
            ctx.poison_protocol_call_recv_on_failure.insert(*pcall_id);
            ctx.for_loop_iter_calls.insert(*pcall_id);
        },
        SugarKind::Try => {
            // inner is `Match { scrutinee: tryExtract_pcall, ..., source: TryOp }`.
            let HirExpr::Match { scrutinee, .. } = &hir.exprs[inner] else {
                return;
            };
            ctx.poison_protocol_call_recv_on_failure.insert(*scrutinee);
        },
        // No protocol call to poison: the type-test match carries the errors.
        SugarKind::TypeTest | SugarKind::Cast | SugarKind::ConsumingCast => {},
        // Plain calls and closures: their own constraints report errors.
        SugarKind::Pipe | SugarKind::Placeholder => {},
        // `throw`'s `Return` carries its own `.Err` member resolution.
        SugarKind::Throw => {},
        SugarKind::OptionalChain => {
            // inner is `Match { scrutinee: chainBorrow/chainTake pcall, source: OptionalChain }`,
            // later binds nested in the `.Some` arm. Poison every bind's call so a
            // non-conforming base reports E157 once instead of cascading.
            let mut cur = inner;
            while let HirExpr::Match {
                scrutinee,
                arms,
                source: kestrel_hir::body::MatchSource::OptionalChain,
                ..
            } = &hir.exprs[cur]
            {
                ctx.poison_protocol_call_recv_on_failure.insert(*scrutinee);
                let Some(some_arm) = arms.first() else {
                    break;
                };
                cur = some_arm.body;
            }
        },
        SugarKind::CompoundAssign => {
            // inner is the addAssign ProtocolCall (or HirExpr::Error if the
            // AST place check rejected the LHS at desugar time).
            ctx.poison_protocol_call_recv_on_failure.insert(inner);
            // A member place may be a failable read (`d(k) += 1`):
            // the analyzer's E214 owns that error, not a Conforms E107.
            if let HirExpr::ProtocolCall { receiver, .. } = &hir.exprs[inner]
                && matches!(
                    hir.exprs[*receiver],
                    HirExpr::Field { .. } | HirExpr::Call { .. } | HirExpr::MethodCall { .. }
                )
            {
                ctx.compound_place_calls.insert(inner);
            }
        },
        SugarKind::StringInterpolation => {
            // inner is Block { stmts: [Let($dsi, .init(...)), appends...],
            // tail_expr: .init(interpolation: $dsi) }. The tail is the literal.
            if let HirExpr::Block { body, .. } = &hir.exprs[inner]
                && let Some(tail) = body.tail_expr
            {
                ctx.interpolation_results.insert(tail);
            }
        },
    }
}

/// Is a binding initializer an unsized NON-reference value — a borrowed
/// `&Slice[T]` / `&StringSlice` parameter, whose local is typed as the
/// pointee? (A ref-returning call's unsized result is already a `Ref`.)
fn init_is_unsized_view(ctx: &InferCtx<'_>, val_tv: TyVar) -> bool {
    matches!(
        ctx.slot(ctx.resolve(val_tv)),
        TySlot::Resolved(TyKind::Struct { .. })
    ) && !crate::solver::solver_ty_is_sized(ctx, val_tv, 0)
}

// ===== Statement generation =====

fn gen_stmt(ctx: &mut InferCtx<'_>, hir: &HirBody, id: HirStmtId) {
    match &hir.stmts[id] {
        HirStmt::Let {
            local,
            ty,
            value,
            span,
        } => {
            let local_tv = if let Some(ty) = ty {
                // Annotated: convert HirTy -> TyVar
                lower_hir_ty(ctx, ty)
            } else {
                // Unannotated: fresh TyVar, inferred from value
                ctx.fresh()
            };

            ctx.local_types.insert(*local, local_tv);

            if let Some(val) = value {
                let named_ref = matches!(&hir.exprs[*val], HirExpr::Borrow { .. });
                // Stage-1 binding decay: a binding is a VALUE context —
                // record the init expr so bind_call_result binds the
                // POINTEE directly. Registered before generation: a member
                // may solve while its initializer is being generated.
                if !named_ref {
                    ctx.binding_init_exprs.insert(*val);
                    if ty.is_some() {
                        ctx.annotated_init_exprs.insert(*val);
                    }
                }
                // An annotated binding is a check: the annotation is pushed
                // into introduction forms (arms, elements, block tails).
                let reason = ty
                    .as_ref()
                    .map_or(Reason::Unspecified, |t| Reason::Annotation(hir_ty_span(t)));
                let (val_tv, pushed) = if ty.is_some() {
                    check_expr(ctx, hir, *val, local_tv, reason.clone())
                } else {
                    (gen_expr(ctx, hir, *val), false)
                };
                if pushed {
                    // The leaves already coerced into the annotation.
                } else if ty.is_none() && init_is_unsized_view(ctx, val_tv) {
                    // A slice parameter re-bound (`let t = s` for
                    // `s: &Slice[T]`, whose local is typed as its pointee):
                    // an unsized value only lives behind a reference, so the
                    // binding re-lends it, like a named ref binding.
                    let lent = ctx.ref_ty(val_tv, false);
                    ctx.local_types.insert(*local, lent);
                } else if named_ref {
                    // Named ref binding (`let r = &expr;`): the one binding
                    // form that is NOT a value context — no decay-set entry,
                    // no Coerce (the from-ref arm would decay the Ref to its
                    // pointee). The local maps DIRECTLY to the Borrow's
                    // structurally-resolved Ref var, not through an Equal:
                    // gen-time `peel_ref_tv` at later read sites must see a
                    // resolved slot immediately, and constraints only solve
                    // after generation. (The initializer cannot reference
                    // the new local — it is defined after the init lowers.)
                    ctx.local_types.insert(*local, val_tv);
                } else {
                    // An unannotated binding is a value context (bidi §9: "an
                    // unannotated `let` decays"): a ref initializer whose type
                    // is already known gives the binding its pointee here,
                    // instead of the end-of-body ref-decay default. An
                    // unsized pointee (`let s = xs.asSlice()`, a `Slice[T]`)
                    // has no value to copy out: the binding keeps the ref.
                    if ty.is_none()
                        && let TySlot::Resolved(TyKind::Ref { pointee, .. }) =
                            ctx.slot(ctx.resolve(val_tv))
                    {
                        let pointee = *pointee;
                        let target = if crate::solver::pointee_is_unsized(ctx, pointee) {
                            val_tv
                        } else {
                            pointee
                        };
                        let _ = unify::unify(ctx, local_tv, target);
                    }
                    // Value flows to the binding (allows promotion)
                    ctx.coerce_because(val_tv, local_tv, *val, span.clone(), reason);
                }
            }
        },

        HirStmt::Expr { expr, .. } => {
            gen_expr(ctx, hir, *expr);
        },

        HirStmt::Deinit { .. } => {
            // Deinit has no type semantics for inference
        },
    }
}

// ===== Pattern generation =====

/// Generate constraints for a pattern given the type of the scrutinee.
///
/// `source` identifies the enclosing `HirExpr::Match`. For
/// `MatchSource::ParamDestructure`, a tuple-pattern arity mismatch is left to
/// the `param_pattern` analyzer (E111) — skipping the scrutinee/pattern
/// equate here prevents the cascading generic "type mismatch" diagnostic.
fn gen_pat(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    pat_id: HirPatId,
    scrutinee_tv: TyVar,
    source: MatchSource,
) {
    // A destructuring pattern matches THROUGH a ref anywhere, not only at
    // the top of a `match`: `for (a, b) in pairs.refs()` checks `(a, b)`
    // against the `&(Int64, Int64)` payload's pointee. Binders inside then
    // read the pointee in place (MIR's access path peels ref slots); a
    // binder or wildcard keeps the ref itself.
    let scrutinee_tv = if hir.pats[pat_id].destructures() {
        peel_ref_tv(ctx, scrutinee_tv)
    } else {
        scrutinee_tv
    };
    match &hir.pats[pat_id] {
        HirPat::Wildcard { .. } => {
            // No constraint — matches anything
        },

        HirPat::Binding {
            local,
            by_ref,
            span,
        } => {
            match by_ref {
                // `&v` / `&mutating v`: the binding is a named ref to the
                // matched place — same downstream behavior as a `let r = &…`
                // binding (resolved-Ref local type, value reads decay).
                // Via BorrowPointee, not a direct wrap: on a REF-typed
                // payload (stage 2b) the re-borrow COLLAPSES — `v` aliases
                // the same pointee, never `& &T` (the E487 axiom). For
                // owned payloads the solver sets pointee ≡ payload, the old
                // behavior.
                Some(mutating) => {
                    let pointee_tv = ctx.fresh();
                    let ref_tv = ctx.ref_ty(pointee_tv, *mutating);
                    ctx.borrow_pointee(scrutinee_tv, pointee_tv, span.clone());
                    ctx.local_types.insert(*local, ref_tv);
                },
                // Bind local to the scrutinee type
                None => {
                    ctx.local_types.insert(*local, scrutinee_tv);
                },
            }
        },

        HirPat::Literal { value, span, .. } => {
            let lit_tv = literal_to_tyvar(ctx, value);
            ctx.equal(lit_tv, scrutinee_tv, span.clone());
            ctx.literal_pats.insert(pat_id, scrutinee_tv);
        },

        HirPat::Tuple {
            prefix,
            has_rest,
            suffix,
            span,
        } => {
            let prefix_tvs: Vec<TyVar> = prefix.iter().map(|_| ctx.fresh()).collect();
            let suffix_tvs: Vec<TyVar> = suffix.iter().map(|_| ctx.fresh()).collect();

            if *has_rest {
                // Defer until scrutinee resolves — we need the actual tuple arity
                ctx.constraints.push(Constraint::TupleRestPat {
                    scrutinee: scrutinee_tv,
                    prefix_tys: prefix_tvs.clone(),
                    suffix_tys: suffix_tvs.clone(),
                    span: span.clone(),
                });
            } else {
                // Fixed arity: equate scrutinee against tuple of exactly these
                // elements, unless the pattern analyzer will flag the arity
                // (E111 for params, E314 for match arms) — in that case skip
                // the equate to avoid a duplicate generic type-mismatch
                // diagnostic on the same span.
                let pat_arity = prefix.len();
                let suppress = matches!(
                    ctx.slot(scrutinee_tv),
                    TySlot::Resolved(TyKind::Tuple(elems)) if elems.len() != pat_arity
                );
                if !suppress {
                    let tuple_tv = ctx.tuple(prefix_tvs.clone());
                    ctx.equal(scrutinee_tv, tuple_tv, span.clone());
                }
            }

            for (&elem_pat, elem_tv) in prefix.iter().zip(prefix_tvs) {
                gen_pat(ctx, hir, elem_pat, elem_tv, source);
            }
            for (&elem_pat, elem_tv) in suffix.iter().zip(suffix_tvs) {
                gen_pat(ctx, hir, elem_pat, elem_tv, source);
            }
        },

        HirPat::Variant { entity, args, span } => {
            gen_variant_pat(ctx, hir, *entity, args, scrutinee_tv, span, source);
        },

        HirPat::ImplicitVariant { name, args, span } => {
            // Skip pattern-level resolution when the case name is missing —
            // the parser already reported the gap. Walking sub-patterns
            // would still emit unification noise, so leave them unresolved.
            ctx.implicit_variants.insert(pat_id, scrutinee_tv);
            if let Some(name_str) = name.as_str() {
                gen_implicit_variant_pat(ctx, hir, name_str, args, scrutinee_tv, span, source);
            }
        },

        HirPat::Struct {
            entity,
            fields,
            span,
            ..
        } => {
            gen_struct_pat(ctx, hir, *entity, fields, scrutinee_tv, span, source);
        },

        HirPat::Or { alternatives, span } => {
            // hir-lower makes every alternative reuse the first one's local
            // per name, so a later alternative's binding would overwrite the
            // local's type. Require it to agree with the first instead;
            // otherwise `.A(v) or .B(v)` silently reads one payload as the
            // other's type.
            let mut first_types: HashMap<LocalId, TyVar> = HashMap::default();
            for &alt in alternatives {
                gen_pat(ctx, hir, alt, scrutinee_tv, source);
                let mut bound = HashSet::default();
                crate::captures::collect_pat_bindings(hir, alt, &mut bound);
                for local in bound {
                    let Some(&tv) = ctx.local_types.get(&local) else {
                        continue;
                    };
                    let Some(&first) = first_types.get(&local) else {
                        first_types.insert(local, tv);
                        continue;
                    };
                    if first == tv {
                        continue;
                    }
                    let decl = &hir.locals[local];
                    let reason = Reason::OrPatternBinding {
                        name: decl.name.clone(),
                        first: decl.span.clone(),
                    };
                    ctx.equal_because(first, tv, span.clone(), reason);
                    ctx.local_types.insert(local, first);
                }
            }
        },

        HirPat::Range { span, .. } => {
            // Range patterns constrain the scrutinee to be the literal type
            // For now, just accept — range pattern types are validated later.
            // Its bounds are range-checked against the scrutinee's type.
            let _ = span;
            ctx.literal_pats.insert(pat_id, scrutinee_tv);
        },

        HirPat::At {
            binding,
            subpattern,
            ..
        } => {
            // Bind the whole matched value to the local, then constrain via subpattern
            ctx.local_types.insert(*binding, scrutinee_tv);
            gen_pat(ctx, hir, *subpattern, scrutinee_tv, source);
        },

        // `[c] is T [{ .. }]`: the payload is a `T`, matched in place; `c`
        // borrows it. Whether the scrutinee is an existential at all is the
        // analyzer's call (E152), from `type_tests`.
        HirPat::TypeTest {
            binding,
            target,
            sub,
            ..
        } => {
            ctx.type_tests.insert(pat_id, scrutinee_tv);
            let payload = lower_hir_ty(ctx, target);
            if let Some(local) = binding {
                let view = ctx.ref_ty(payload, false);
                ctx.local_types.insert(*local, view);
            }
            gen_pat(ctx, hir, *sub, payload, source);
        },

        HirPat::Array {
            prefix,
            rest,
            suffix,
            span,
        } => {
            // Array patterns work on ANY `ArrayMatchable` conformer (the
            // protocol the matcher lowers to: matchLength/matchGet/matchSlice).
            // `Array[T]` and `ArraySlice[T]` are just two conformers — no
            // type-specific branch. Require the scrutinee conforms, and take
            // the element type from its `ArrayMatchable.Element` associated
            // type (the solver substitutes type args: `Array[Int64].Element`
            // → `Int64`, a custom `Trio.Element` → its binding, an abstract
            // `T: ArrayMatchable` → the projection `T.Element`).
            let elem_tv = ctx.fresh();
            let rest_tv = ctx.fresh();
            if let Some(proto) = ctx.resolver.builtin(kestrel_hir::Builtin::ArrayMatchable) {
                ctx.conforms(scrutinee_tv, proto, span.clone());
                associated_builtin(
                    ctx,
                    scrutinee_tv,
                    Builtin::ArrayMatchableElement,
                    elem_tv,
                    span,
                );
                // `Rest` has no @builtin tag yet, so it is still bound by name.
                ctx.associated(scrutinee_tv, "Rest", rest_tv, span.clone());
            }

            // Equate each prefix/suffix element pattern against elem_tv
            for &elem_pat in prefix.iter().chain(suffix.iter()) {
                let pat_tv = ctx.fresh();
                ctx.equal(pat_tv, elem_tv, span.clone());
                gen_pat(ctx, hir, elem_pat, pat_tv, source);
            }

            // Named rest binding → the conformer's `ArrayMatchable.Rest`
            // (what its `matchSlice` returns: `ArraySlice[T]` for arrays,
            // whatever view a custom conformer picks).
            if let Some(Some(local)) = rest {
                ctx.local_types.insert(*local, rest_tv);
            }
        },

        HirPat::Error { .. } => { /* swallow */ },
    }
}

/// Record which parameter each argument of a direct named-function call
/// fills (`InferCtx::call_arg_slots`), from the label-aware binding plan.
fn record_call_arg_slots(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    callee: HirExprId,
    args: &[CallArg],
    call: HirExprId,
) {
    let HirExpr::Def(entity, _, _) = &hir.exprs[callee] else {
        return;
    };
    let Some(plan) = crate::solver::call::binding_plan_for(ctx.query_ctx, *entity, args) else {
        return;
    };
    let slots = arg_slots(&plan, args.len());
    // Arguments filling a borrowed param may peel through `Indirection`.
    if let Some(callable) = ctx.query_ctx.get::<kestrel_ast_builder::Callable>(*entity) {
        for (arg, &slot) in args.iter().zip(&slots) {
            if let Some(mutating) = callable.params.get(slot).and_then(|p| p.view()) {
                ctx.view_args.insert(arg.value, mutating);
            }
        }
    }
    ctx.call_arg_slots.insert(call, slots);
}

/// The parameter slot of each argument under `plan`, in argument order.
pub(crate) fn arg_slots(plan: &[Binding], arg_count: usize) -> Vec<usize> {
    let mut slots: Vec<usize> = (0..arg_count).collect();
    for (slot, binding) in plan.iter().enumerate() {
        if let Binding::Arg(ai) = binding
            && let Some(s) = slots.get_mut(*ai)
        {
            *s = slot;
        }
    }
    slots
}

/// A free-function call that omits a defaulted argument whose type is one
/// of the function's type parameters (`extra: some Slice[UInt8] = …`): pin
/// that parameter to the default's type, which nothing else would. Method and
/// overloaded calls do the same in the solver (`skipped_default_types`).
fn bind_skipped_default_type_params(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    callee: HirExprId,
    args: &[CallArg],
    span: &Span,
) {
    let HirExpr::Def(entity, _, _) = &hir.exprs[callee] else {
        return;
    };
    let entity = *entity;
    let qctx = ctx.query_ctx;
    if qctx.get::<NodeKind>(entity) != Some(&NodeKind::Function) {
        return;
    }
    let (Some(plan), Some(param_tys), Some(type_args)) = (
        crate::solver::call::binding_plan_for(qctx, entity, args),
        qctx.query(LowerCallableTypes {
            entity,
            root: ctx.root,
        }),
        ctx.type_args.get(&callee).cloned(),
    ) else {
        return;
    };
    let type_params: Vec<Entity> = qctx
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let subs: Vec<(Entity, TyVar)> = type_params.into_iter().zip(type_args).collect();
    for (param_ty, default_ty) in
        crate::solver::call::skipped_default_types(ctx, entity, &plan, &param_tys)
    {
        let param_tv = lower_hir_ty_with_subs(ctx, &param_ty, &subs);
        let default_tv = lower_hir_ty_with_subs(ctx, &default_ty, &subs);
        ctx.equal(param_tv, default_tv, span.clone());
    }
}

/// Whether a call's callee NAMES a type (`T(...)`, `Self(...)` — which
/// lowers to a `Def` of the enclosing type or protocol — or `B.Item(...)`)
/// instead of producing a value, so the call is an init rather than a
/// subscript. Syntactic on purpose: the callee's *type* can't answer it.
fn callee_names_type(ctx: &InferCtx<'_>, hir: &HirBody, callee: HirExprId) -> bool {
    match &hir.exprs[callee] {
        HirExpr::TypeRef { .. } => true,
        HirExpr::Def(entity, _, _) => matches!(
            ctx.query_ctx.get::<NodeKind>(*entity),
            Some(
                NodeKind::Struct
                    | NodeKind::Enum
                    | NodeKind::Protocol
                    | NodeKind::TypeParameter
                    | NodeKind::TypeAlias
            )
        ),
        _ => false,
    }
}

// ===== Struct construction =====

/// Generate constraints for a struct constructor call.
/// Finds a matching init (by arity + label pattern) or uses memberwise from fields.
fn gen_struct_init(
    ctx: &mut InferCtx<'_>,
    struct_entity: Entity,
    explicit_type_args: &[HirTy],
    args: &[CallArg],
    expr_id: HirExprId,
    span: &Span,
) -> TyVar {
    let qctx = ctx.query_ctx;
    let root = ctx.root;

    // Build the result type: struct with fresh type args
    let type_params: Vec<Entity> = qctx
        .get::<TypeParams>(struct_entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let fresh_args: Vec<TyVar> = type_params.iter().map(|_| ctx.fresh()).collect();

    // Constrain fresh type args with explicit type args or deferred defaults
    for (i, (&fresh_tv, &param_entity)) in fresh_args.iter().zip(type_params.iter()).enumerate() {
        if let Some(hir_ty) = explicit_type_args.get(i) {
            let explicit_tv = lower_hir_ty(ctx, hir_ty);
            ctx.equal(fresh_tv, explicit_tv, span.clone());
        } else {
            ctx.defer_type_param_default(fresh_tv, param_entity);
        }
    }

    let result_tv = ctx.named(struct_entity, fresh_args.clone());

    // Constructing `Box(value: r)` FORMS `Box[Res]`, so it is a formation site
    // for the container's Copyable/Cloneable/Static bounds — exactly like
    // writing `let b: Box[Res]`. The init/memberwise where-clause emission
    // below only sees the init's OWN type params, never the parent struct's
    // injected `T: Copyable`, so without this a non-Copyable arg substituted
    // into a Copyable-by-default container escapes the frontend and only trips
    // the post-mono containment ICE (Inv-3b). De-dup in `solve_conforms`
    // keeps this from double-reporting with the call-site/annotation checks.
    // See BUG-04 (Copyable mono-substitution gap).
    emit_formation_wellformedness(
        ctx,
        struct_entity,
        &fresh_args,
        span,
        FormationScope::Written,
    );

    // Substitution map: struct type params → fresh TyVars.
    // Used to instantiate init param/field types with the right type vars.
    let struct_subs: Vec<(Entity, TyVar)> = type_params
        .iter()
        .zip(fresh_args.iter())
        .map(|(&e, &tv)| (e, tv))
        .collect();

    // Collect arg labels for init matching
    let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();

    // Initializers come from the one member query every other lookup uses:
    // the type's own, its extensions', and its protocols' extension defaults.
    // Like methods, a protocol-extension init is a fallback that joins only
    // when no init of the type's own matches the labels — and only if its own
    // labels match, so a protocol's convenience init never takes away a
    // struct's memberwise init.
    let members = qctx.query(kestrel_name_res::TypeMembersByName {
        type_entity: struct_entity,
        name: "init".to_string(),
        context: ctx.owner,
        root,
    });
    let is_default = |m: &kestrel_name_res::TypeMember| {
        matches!(
            m.source,
            kestrel_name_res::TypeMemberSource::ProtocolExtension { .. }
        )
    };
    let mut inits: Vec<Entity> = members
        .iter()
        .filter(|m| !is_default(m))
        .map(|m| m.entity)
        .collect();
    let matches_call = |init: &Entity| {
        qctx.get::<Callable>(*init)
            .is_some_and(|c| labels_match(&c.params, &arg_labels))
    };
    if !inits.iter().any(matches_call) {
        inits.extend(
            members
                .iter()
                .filter(|m| is_default(m))
                .map(|m| m.entity)
                .filter(matches_call),
        );
    }

    // A derived `Defaultable` adds `init()`, but deriving must not take the
    // memberwise init away: with no hand-written init, the derived ones are
    // only candidates for a call they match (`Point()`).
    let is_derived = |init: &Entity| {
        qctx.parent_of(*init)
            .is_some_and(|ext| qctx.has::<kestrel_ast_builder::DerivedFrom>(ext))
    };
    if inits.iter().all(is_derived) {
        inits.retain(|&init| {
            qctx.get::<Callable>(init)
                .is_some_and(|c| labels_match(&c.params, &arg_labels))
        });
    }

    // Track the matched init entity for effect wrapping
    let mut matched_init: Option<Entity> = None;

    if !inits.is_empty() {
        // Collect all inits matching by arity + label pattern
        let matched: Vec<Entity> = inits
            .iter()
            .copied()
            .filter(|&init| {
                let Some(callable) = qctx.get::<Callable>(init) else {
                    return false;
                };
                labels_match(&callable.params, &arg_labels)
            })
            .collect();

        // Only emit arg constraints when exactly one init matches.
        // Multiple matches (e.g. Int64.init(from: Int8/UInt8/...)) need
        // type-directed disambiguation which happens during solving.
        // A lone witness of a parameterized protocol's init (`Int8`'s only
        // `init(from: Int8)`) goes through the protocol like the overloaded
        // case below, so its argument is checked as a conformance.
        let lone_witness = matches!(matched.as_slice(), [init]
            if crate::resolve::witnesses_parameterized_requirement(qctx, root, struct_entity, *init));
        if let [init] = matched.as_slice()
            && !lone_witness
        {
            let init = *init;
            // `@sugarOnly` init requirements (`init(intLiteral:)`) are built by
            // literal lowering, never by a written call outside their module.
            if let Some(requirement) =
                kestrel_name_res::sugar_only_hidden(qctx, init, ctx.owner, root)
            {
                ctx.report_error(sugar_only_error(qctx, requirement, "init", result_tv, span));
            }
            matched_init = Some(init);
            // Record which init was selected so MIR lowering can use the init entity
            ctx.resolutions.insert(expr_id, init);
            // Build subs that includes both struct type params AND init's own type params
            let init_type_params: Vec<Entity> = qctx
                .get::<TypeParams>(init)
                .map(|tp| tp.0.clone())
                .unwrap_or_default();
            let init_fresh: Vec<TyVar> = init_type_params.iter().map(|_| ctx.fresh()).collect();
            // Record the COMPLETE type-arg list (struct params first, then the
            // init's own method-level params) so MIR lowering sees the full
            // shape expected by the init function. Init functions inherit
            // their parent struct's type_params as their leading MIR
            // type_params — the recorded list has to match that layout exactly,
            // otherwise MIR lowering will silently double-count via the
            // prepend-struct-args fallback in emit_call_maybe_init.
            if !fresh_args.is_empty() || !init_fresh.is_empty() {
                let mut all: Vec<TyVar> = fresh_args.clone();
                all.extend(init_fresh.iter().copied());
                ctx.record_type_args(expr_id, all, span.clone());
            }
            let mut init_subs = struct_subs.clone();
            for (&e, &tv) in init_type_params.iter().zip(init_fresh.iter()) {
                init_subs.push((e, tv));
            }

            emit_where_clause_constraints_with_subs(ctx, init, &init_subs, span);

            // Constrain args against the matched init's param types, each
            // against the parameter its label binds it to (skipped defaults
            // shift later arguments past them).
            if let Some(param_tys) = qctx.query(LowerCallableTypes { entity: init, root }) {
                let slots = crate::solver::call::binding_plan_for(qctx, init, args)
                    .map(|plan| arg_slots(&plan, args.len()))
                    .unwrap_or_else(|| (0..args.len()).collect());
                let callable = qctx.get::<Callable>(init);
                for (arg, &index) in args.iter().zip(slots.iter()) {
                    // A borrowed init param may peel its argument too.
                    let view = callable
                        .and_then(|c| c.params.get(index))
                        .and_then(|p| p.view());
                    if let Some(mutating) = view {
                        ctx.view_args.insert(arg.value, mutating);
                    }
                    if let Some(Some(hir_ty)) = param_tys.get(index) {
                        let param_tv = lower_hir_ty_with_subs(ctx, hir_ty, &init_subs);
                        let reason = Reason::Param {
                            index,
                            decl: Some(hir_ty_span(hir_ty)),
                        };
                        ctx.coerce_because(arg.ty, param_tv, arg.value, span.clone(), reason);
                    }
                }
            }
        } else if matched.is_empty() {
            // No init matches the call's labels. Without this report, the
            // arg TyVars stay unresolved (no coerce constraint is emitted)
            // and downstream MIR lowering happily picks the first init
            // anyway, silently miscompiling primitive args as `ref`.
            //
            // With a single init, a label that is really the parameter's name
            // (`R(id: 7)` for `init(id: Int64)`) gets the same "it's the
            // parameter's name" error a function call does.
            let lone_param_name_label = match inits.as_slice() {
                [init] => qctx.get::<Callable>(*init).and_then(|callable| {
                    let params: Vec<BindParam> =
                        callable.params.iter().map(BindParam::of).collect();
                    match bind_arguments(&params, &arg_labels) {
                        Err(BindError::LabelMismatch {
                            arg_label,
                            expected,
                            ..
                        }) if names_unlabeled_param(
                            callable
                                .params
                                .iter()
                                .map(|p| (p.label.as_deref(), p.name.as_str())),
                            arg_label.as_deref(),
                        ) =>
                        {
                            Some(InferError::LabelMismatch {
                                expected,
                                got: arg_label,
                                got_is_param_name: true,
                                span: span.clone(),
                            })
                        },
                        _ => None,
                    }
                }),
                _ => None,
            };
            let name = qctx
                .get::<Name>(struct_entity)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| "<struct>".into());
            let candidates = overload_spellings(qctx, &name, &inits);
            let error = ctx.report_error(lone_param_name_label.unwrap_or(
                InferError::NoMatchingOverload {
                    name,
                    candidates,
                    span: span.clone(),
                },
            ));
            // Nothing pins the type's arguments now; mark them erroneous so
            // its where-clause bounds (`T: Hashable`) don't report `_` too.
            for &arg in &fresh_args {
                ctx.equal(arg, error, span.clone());
            }
        } else {
            // Multiple label matches — emit Member constraint.
            // resolve_member will detect the ambiguity and try protocol-based
            // resolution, letting the solver disambiguate via type inference.
            let recv_tv = ctx.named(struct_entity, fresh_args.clone());
            // The member's result is the struct, wrapped by the winning
            // init's effect (`UInt32(exactly: x)` is `UInt32?`). When no
            // candidate has an effect the result is known now: the struct
            // itself, typed at once so later reads (`a.n`) needn't wait.
            let any_effect = matched.iter().any(|&m| qctx.get::<InitEffect>(m).is_some());
            let init_result = if any_effect { ctx.fresh() } else { result_tv };
            ctx.member_static(
                recv_tv,
                "init",
                args.to_vec(),
                init_result,
                expr_id,
                true,
                Vec::new(),
                span.clone(),
            );
            ctx.expr_types.insert(expr_id, init_result);
            return init_result;
        }
    } else if qctx.get::<NodeKind>(struct_entity) == Some(&NodeKind::Enum) {
        // An enum has no memberwise init: it is built through its cases.
        let name = qctx
            .get::<Name>(struct_entity)
            .map(|n| n.0.clone())
            .unwrap_or_else(|| "<enum>".into());
        ctx.report_error(InferError::NoMatchingOverload {
            name,
            candidates: Vec::new(),
            span: span.clone(),
        });
    } else {
        // The memberwise init's type args are the struct's own — recorded so
        // MIR reads the solved args, not the raw `[..]` written (or omitted).
        if !fresh_args.is_empty() {
            ctx.record_type_args(expr_id, fresh_args.clone(), span.clone());
        }
        // Memberwise init: match args against stored field types (in order).
        // This list must be index-aligned with the MIR layout in
        // struct_lower.rs, because struct construction maps argument position
        // straight to FieldIdx. Both sides read `FieldClass` so they cannot
        // drift; do not re-derive the predicate here.
        let fields: Vec<Entity> = qctx
            .children_of(struct_entity)
            .iter()
            .filter(|&&c| {
                qctx.get::<kestrel_ast_builder::FieldClass>(c)
                    .is_some_and(kestrel_ast_builder::FieldClass::is_declared_storage)
            })
            .copied()
            .collect();

        // Auto-generated memberwise inits take one labeled argument per field,
        // in declaration order, labeled with the field name. A field with a
        // default (`var b = 3`) may be left out; its default fills it in MIR
        // (`emit_struct_construct`).
        let struct_name = || {
            qctx.get::<Name>(struct_entity)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| "<struct>".into())
        };
        // With no defaults the count alone decides: say so, as one error.
        let has_defaults = fields
            .iter()
            .any(|&f| qctx.get::<kestrel_ast_builder::Valued>(f).is_some());
        let arity_only = !has_defaults && args.len() != fields.len();
        let mut next = 0;
        for (index, &field) in fields.iter().enumerate().take_while(|_| !arity_only) {
            let expected_label = qctx
                .get::<Name>(field)
                .map(|n| n.0.clone())
                .unwrap_or_default();
            let arg = match args.get(next) {
                Some(arg) if arg.label.as_deref() == Some(expected_label.as_str()) => arg,
                _ if qctx.get::<kestrel_ast_builder::Valued>(field).is_some() => continue,
                Some(arg) => {
                    ctx.report_error(InferError::MemberwiseInitLabel {
                        struct_name: struct_name(),
                        expected: expected_label,
                        got: arg.label.clone(),
                        span: span.clone(),
                    });
                    arg
                },
                None => {
                    ctx.report_error(InferError::MemberwiseInitMissing {
                        struct_name: struct_name(),
                        field: expected_label,
                        span: span.clone(),
                    });
                    break;
                },
            };
            next += 1;
            if let Some(hir_ty) = qctx.query(LowerTypeAnnotation {
                entity: field,
                root,
            }) {
                let field_tv = lower_hir_ty_with_subs(ctx, &hir_ty, &struct_subs);
                let reason = Reason::Param {
                    index,
                    decl: Some(hir_ty_span(&hir_ty)),
                };
                ctx.coerce_because(arg.ty, field_tv, arg.value, span.clone(), reason);
            }
        }
        if arity_only || args.len() > fields.len() {
            ctx.report_error(InferError::MemberwiseInitArity {
                struct_name: struct_name(),
                expected: fields.len(),
                got: args.len(),
                span: span.clone(),
            });
        } else if let Some(extra) = args.get(next) {
            ctx.report_error(InferError::MemberwiseInitUnexpected {
                struct_name: struct_name(),
                label: extra.label.clone(),
                span: span.clone(),
            });
        }
    }

    // Wrap result through type operators for effectful inits (Self? or Self throws E)
    let final_tv = if let Some(init) = matched_init {
        wrap_init_result(ctx, init, result_tv, &struct_subs, span)
    } else {
        result_tv
    };

    ctx.expr_types.insert(expr_id, final_tv);
    final_tv
}

// ===== Init effect wrapping =====

/// Wrap a TyVar for an effectful init call site: `Self` → `Self?` or `Self throws E`.
///
/// Uses the init's `LowerTypeAnnotation` (e.g. `Optional[()]` or `Result[(), E]`) to get
/// the wrapper entity, then substitutes the inner type for the first type arg.
fn wrap_init_result(
    ctx: &mut InferCtx<'_>,
    init_entity: Entity,
    inner_tv: TyVar,
    struct_subs: &[(Entity, TyVar)],
    _span: &Span,
) -> TyVar {
    let qctx = ctx.query_ctx;
    let root = ctx.root;

    if qctx.get::<InitEffect>(init_entity).is_none() {
        return inner_tv;
    }

    // The init's TypeAnnotation is ()? or () throws E, lowered to HirTy with the
    // actual wrapper entity (Optional enum or Result enum). Replace the first type arg
    // (which is ()) with the struct type to get Self? or Self throws E.
    let Some(hir_ty) = qctx.query(LowerTypeAnnotation {
        entity: init_entity,
        root,
    }) else {
        return inner_tv;
    };

    match &hir_ty {
        HirTy::Enum { entity, args, .. } | HirTy::Struct { entity, args, .. } => {
            let mut wrapped_args = Vec::with_capacity(args.len());
            // First arg is () — replace with inner_tv (Self)
            wrapped_args.push(inner_tv);
            // Remaining args (e.g. error type E) — lower with struct subs
            for arg in args.iter().skip(1) {
                wrapped_args.push(lower_hir_ty_with_subs(ctx, arg, struct_subs));
            }
            ctx.named(*entity, wrapped_args)
        },
        _ => inner_tv,
    }
}

// ===== Helpers =====

/// Generate constraints for call arguments, returning CallArg list.
fn gen_call_args(ctx: &mut InferCtx<'_>, hir: &HirBody, args: &[HirCallArg]) -> Vec<CallArg> {
    args.iter()
        .map(|arg| {
            ctx.call_arg_exprs.insert(arg.value);
            let ty = gen_expr(ctx, hir, arg.value);
            CallArg {
                label: arg.label.clone(),
                ty,
                value: arg.value,
                trailing_closure: arg.trailing_closure,
            }
        })
        .collect()
}

/// Generate constraints for a block (list of stmts + optional tail expr).
fn gen_block(ctx: &mut InferCtx<'_>, hir: &HirBody, block: &HirBlock) -> TyVar {
    for &stmt_id in &block.stmts {
        gen_stmt(ctx, hir, stmt_id);
    }
    if let Some(tail) = block.tail_expr {
        gen_expr(ctx, hir, tail)
    } else if block_diverges(hir, &block.stmts) {
        // Block ends in return/break/continue — type is Never (bottom)
        ctx.never()
    } else {
        ctx.tuple(vec![]) // void block = unit
    }
}

/// Whether the tail expression of a function body is guaranteed to either
/// produce a value of the return type or diverge. Returns `false` when it
/// may structurally fall through to unit (e.g. an `if` without `else`, or
/// a nested if-chain whose last arm is missing). Used to suppress the
/// redundant tail-return type-mismatch so E001 (`missing_return`) labels
/// the fault on its own.
fn tail_is_exhaustive(hir: &HirBody, id: HirExprId) -> bool {
    match &hir.exprs[hir.peel_throw(id)] {
        HirExpr::Return { .. } | HirExpr::Break { .. } | HirExpr::Continue { .. } => true,
        HirExpr::If {
            then_body,
            else_body,
            ..
        } => {
            let Some(else_body) = else_body else {
                return false;
            };
            block_is_exhaustive(hir, then_body) && block_is_exhaustive(hir, else_body)
        },
        HirExpr::Match { arms, .. } => {
            !arms.is_empty() && arms.iter().all(|a| tail_is_exhaustive(hir, a.body))
        },
        HirExpr::Block { body, .. } => block_is_exhaustive(hir, body),
        // Loops and other expressions either produce a value or are Never-typed;
        // either way the coerce is well-defined.
        _ => true,
    }
}

fn block_is_exhaustive(hir: &HirBody, block: &HirBlock) -> bool {
    if let Some(tail) = block.tail_expr {
        tail_is_exhaustive(hir, tail)
    } else {
        block_diverges(hir, &block.stmts)
    }
}

/// Check if a block's last statement is a diverging expression (return/break/continue).
/// Used so `{ return .None }` has type Never instead of unit.
fn block_diverges(hir: &HirBody, stmts: &[HirStmtId]) -> bool {
    let Some(&last_id) = stmts.last() else {
        return false;
    };
    if let HirStmt::Expr { expr, .. } = &hir.stmts[last_id] {
        matches!(
            hir.exprs[hir.peel_throw(*expr)],
            HirExpr::Return { .. } | HirExpr::Break { .. } | HirExpr::Continue { .. }
        )
    } else {
        false
    }
}

/// Generate constraints for a closure expression.
fn gen_closure(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    id: HirExprId,
    params: &[HirClosureParam],
    body: &HirBlock,
    expected: Option<TyVar>,
) -> TyVar {
    if let Some(shape) = expected.and_then(|e| expected_closure_shape(ctx, hir, params, e)) {
        return check_closure(ctx, hir, params, body, shape);
    }
    // Fresh TyVars for each param (may have type annotation)
    let param_tvs: Vec<TyVar> = params
        .iter()
        .map(|p| {
            let tv = if let Some(ty) = &p.ty {
                lower_hir_ty(ctx, ty)
            } else {
                ctx.fresh()
            };
            ctx.local_types.insert(p.local, tv);
            tv
        })
        .collect();

    // A closure has its OWN return type: a `return e` inside the body returns
    // from the CLOSURE (closure-local return, Swift-style), checked against the
    // closure's return type — NOT the enclosing function's (#199). The tail is
    // a value position and refs do not cross the closure boundary: a
    // ref-returning tail call decays to the pointee (#195).
    let closure_ret_tv = ctx.fresh();
    gen_closure_body(ctx, hir, body, closure_ret_tv);

    // Param conventions: an explicit `mutating` closure param is `MutBorrow`;
    // otherwise `Consuming` (the default, matching ordinary closures). The
    // no-annotation→MutBorrow inference from an expected type is handled
    // separately during solving.
    let conventions: Vec<kestrel_ast::ParamConvention> = params
        .iter()
        .map(|p| {
            if p.is_mut {
                kestrel_ast::ParamConvention::MutBorrow
            } else {
                kestrel_ast::ParamConvention::Consuming
            }
        })
        .collect();

    // Build function type and track closure flexibility. The return type is the
    // closure-local `closure_ret_tv` (unifying the tail value and every
    // `return` in the body), never the raw `body_tv` (which is Never when the
    // tail diverges via `return`).
    // Kind: there is no kind-on-literal syntax. A literal is built at
    // `Normal`, or at the kind its body implies when a previous pass found it
    // writes a capture (`closure_kind_hints`). An expected type still
    // retrofits the real kind in place during solving (`reconcile_fn_kinds`),
    // exactly as it upgrades the param conventions above.
    let kind = ctx
        .closure_kind_hints
        .get(&id)
        .copied()
        .unwrap_or(kestrel_ast::FnTypeKind::Normal);
    let fn_tv = ctx.function_conv(kind, param_tvs, conventions, closure_ret_tv);

    if params.is_empty() {
        // No explicit params, no `it` — adapts to any expected arity
        ctx.closure_flex.insert(fn_tv);
    } else if params.len() == 1 && hir.locals[params[0].local].name == "it" {
        // Implicit `it` — requires exactly 1-param context
        ctx.closure_it.insert(fn_tv);
    }

    fn_tv
}

/// The `some` holder an unresolved expected type stands for, if any: the
/// body's `some (A) -> R` return, or a generic that must conform to a
/// calling protocol (a `some (A) -> R` parameter, reached through the
/// argument's pending coercion). See `ClosureDestination`.
fn closure_destination(
    ctx: &InferCtx<'_>,
    expected: TyVar,
) -> Option<crate::ctx::ClosureDestination> {
    use crate::constraint::{AssocKey, Constraint};
    let target = ctx.resolve(expected);
    kestrel_debug::ktrace!(
        "closure-type",
        "destination of {expected:?} -> {target:?}: {:?}, opaque {:?}",
        ctx.slot(target),
        ctx.opaque_return
            .as_ref()
            .map(|i| (ctx.resolve(i.concrete_tv), i.callable.is_some()))
    );
    // Look through an Optional and a ref (`let f: (any F)? = { … }`, a
    // `dict(k)` place), as `expected_closure_shape` does.
    let erased = peel_ref_var(ctx, optional_payload(ctx, target).unwrap_or(target));
    if let Some(dest) = crate::existential::erased_closure_destination(ctx, erased) {
        return Some(dest);
    }
    if !matches!(ctx.slot(target), TySlot::Unresolved { literal: None }) {
        return None;
    }
    if let Some(info) = &ctx.opaque_return
        && ctx.resolve(info.concrete_tv) == target
    {
        return info.callable.clone();
    }
    // The holder is the target itself, or what its pending coercion feeds.
    let mut holders = vec![target];
    for c in &ctx.constraints {
        if let Constraint::Coerce { from, to, .. } = c
            && ctx.resolve(*from) == target
        {
            holders.push(ctx.resolve(*to));
        }
    }
    // A pending coercion into an erased closure (an enum case's `any`
    // payload, reached before the argument is checked against it).
    if let Some(dest) = holders.iter().skip(1).find_map(|&h| {
        let h = peel_ref_var(ctx, optional_payload(ctx, h).unwrap_or(h));
        crate::existential::erased_closure_destination(ctx, h)
    }) {
        return Some(dest);
    }
    let tiers = [
        (Builtin::CallableProtocol, kestrel_ast::FnTypeKind::Normal),
        (
            Builtin::MutatingCallableProtocol,
            kestrel_ast::FnTypeKind::Mutating,
        ),
        (
            Builtin::ConsumingCallableProtocol,
            kestrel_ast::FnTypeKind::Consuming,
        ),
    ];
    let tier_of = |protocol: Entity| {
        tiers
            .iter()
            .find(|(tag, _)| ctx.resolver.builtin(*tag) == Some(protocol))
            .map(|&(_, tier)| tier)
    };
    let holder = holders.into_iter().find_map(|h| {
        ctx.constraints.iter().find_map(|c| match c {
            Constraint::Conforms { ty, protocol, .. } if ctx.resolve(*ty) == h => {
                tier_of(*protocol).map(|tier| (h, tier))
            },
            _ => None,
        })
    });
    let (holder, tier) = holder?;
    // A literal's own type is move-only, so a holder that must be Copyable
    // (a written-out generic `F: Callable` keeps its implicit bound; only
    // `some` relaxes it) takes the literal as a function view instead.
    let copyable = ctx.resolver.builtin(Builtin::Copyable);
    if ctx.constraints.iter().any(|c| {
        matches!(c, Constraint::Conforms { ty, protocol, .. }
            if ctx.resolve(*ty) == holder && Some(*protocol) == copyable)
    }) {
        kestrel_debug::ktrace!("closure-type", "holder {holder:?} must be Copyable: view");
        return None;
    }
    // The pinned `Args` / `Result`, from the holder's pending projections.
    let pinned = |tag: Builtin| {
        let assoc = ctx.resolver.builtin(tag)?;
        ctx.constraints.iter().find_map(|c| match c {
            Constraint::Associated {
                container,
                key: AssocKey::Entity(e) | AssocKey::Conformance { assoc: e, .. },
                result,
                ..
            } if *e == assoc && ctx.resolve(*container) == holder => Some(*result),
            _ => None,
        })
    };
    Some(crate::ctx::ClosureDestination {
        tier,
        // A one-shot call may move captures out, so it owns them.
        owned: tier == kestrel_ast::FnTypeKind::Consuming,
        args: pinned(Builtin::CallableArgs),
        result: pinned(Builtin::CallableResult),
    })
}

/// A closure literal headed for a `some` holder: its own closure type,
/// called as `dest.tier`. Parameter types come from the pinned `Args`
/// (a `&mutating T` element is a `mutating` param), so the body is checked
/// with them known, as `check_closure` does for a function type.
fn gen_concrete_closure(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    id: HirExprId,
    params: &[HirClosureParam],
    body: &HirBlock,
    dest: crate::ctx::ClosureDestination,
) -> TyVar {
    kestrel_debug::ktrace!("infer", "closure {id:?} gets its own type: {dest:?}");
    let pinned: Vec<TyVar> = match dest.args.map(|a| ctx.slot(ctx.resolve(a)).clone()) {
        Some(TySlot::Resolved(TyKind::Tuple(elems))) => elems,
        _ => Vec::new(),
    };
    // Each pinned `Args` element as a parameter: a `&mutating T` element is
    // a `mutating T` parameter, a `&T` one a borrowed `T`.
    let slots: Vec<(TyVar, kestrel_ast::ParamConvention)> = pinned
        .iter()
        .map(|&e| match ctx.slot(ctx.resolve(e)) {
            TySlot::Resolved(TyKind::Ref { pointee, mutating }) => (
                *pointee,
                if *mutating {
                    kestrel_ast::ParamConvention::MutBorrow
                } else {
                    kestrel_ast::ParamConvention::Borrow
                },
            ),
            _ => (e, kestrel_ast::ParamConvention::Consuming),
        })
        .collect();
    let mut param_tvs = Vec::with_capacity(params.len());
    let mut conventions = Vec::with_capacity(params.len());
    for (i, p) in params.iter().enumerate() {
        let (expected, convention) = match slots.get(i) {
            Some(&(e, convention)) => (Some(e), convention),
            None => (None, kestrel_ast::ParamConvention::Consuming),
        };
        let tv = match (&p.ty, expected) {
            (Some(ty), Some(e)) => {
                let lowered = lower_hir_ty(ctx, ty);
                ctx.equal(e, lowered, hir_ty_span(ty));
                lowered
            },
            (Some(ty), None) => lower_hir_ty(ctx, ty),
            (None, Some(e)) => e,
            (None, None) => ctx.fresh(),
        };
        ctx.local_types.insert(p.local, tv);
        param_tvs.push(tv);
        conventions.push(if p.is_mut {
            kestrel_ast::ParamConvention::MutBorrow
        } else {
            convention
        });
    }
    // `{ … }` names none of the arguments it is called with.
    if params.is_empty() {
        (param_tvs, conventions) = slots.into_iter().unzip();
    }
    let ret = dest.result.unwrap_or_else(|| ctx.fresh());
    gen_closure_body(ctx, hir, body, ret);
    let sig = TyKind::Function {
        kind: dest.tier,
        params: param_tvs,
        conventions,
        ret,
    };
    ctx.closure_type(ctx.owner, id, sig, dest.owned)
}

/// Is `base` a type-level reference (`T.staticProp`, `B.Item.x`)?
fn is_type_level(ctx: &InferCtx<'_>, hir: &HirBody, base: HirExprId) -> bool {
    match &hir.exprs[base] {
        HirExpr::TypeRef { .. } => true,
        HirExpr::Def(entity, _, _) => matches!(
            ctx.query_ctx.get::<NodeKind>(*entity),
            Some(&NodeKind::Struct)
                | Some(&NodeKind::Enum)
                | Some(&NodeKind::Protocol)
                | Some(&NodeKind::TypeAlias)
                | Some(&NodeKind::TypeParameter)
        ),
        _ => false,
    }
}

/// Bidi ruling D3 (§2.3 `structurally_resolve`): a member access needs its
/// receiver's head type where it is checked. Solve everything generated so
/// far; if the receiver is still unknown, report E106 and poison it instead
/// of deferring the lookup to whatever a later statement decides. An open
/// numeric literal as a method/field receiver is the same error (Rust E0689),
/// never defaulted on the spot. Other open literals (`[]`, `""`) wait for
/// their default (D2′).
fn require_known_receiver(ctx: &mut InferCtx<'_>, recv: TyVar, member: &str, span: &Span) {
    if ctx.interpolation_depth > 0 || !receiver_open(ctx, recv) {
        return;
    }
    // Solve what is to the left — Rule L included, so `0..<n` types its
    // literal from `n` the way the end-of-body relax loop would.
    settle_left(ctx);
    // Every open literal the receiver is built from takes its default now:
    // a numeric literal that IS the receiver (`(6).multiplyChecked(7)`,
    // Rule R — maintainer ruling 2026-10-23 relaxed D3 here), a `[]`/`""`
    // receiver (D2′), a call waiting on a literal argument (§5.2 step 4), an
    // operator over a literal (`5...`, `-5`), an interpolation's accumulator.
    // Repeated, since a default can expose the next literal: in `b(0)(0).id`
    // with `b = [[r]]`, the inner array is reached only once `b` is an Array.
    while receiver_open(ctx, recv) && default_literal_roots(ctx, recv) {
        settle_left(ctx);
    }
    // A binding initialized from a ref (`let s = r`) takes its copy-out
    // decay — the default the relax loop would give it at body end.
    if receiver_open(ctx, recv) && crate::solver::apply_ref_decay_defaults_into(ctx, Some(recv)) {
        settle_left(ctx);
    }
    // The receiver may be reached THROUGH such a binding (`pair.0` of
    // `let pair = pairs(i)`): settle every pending decay to the left.
    if receiver_open(ctx, recv) && crate::solver::apply_ref_decay_defaults_into(ctx, None) {
        settle_left(ctx);
    }
    if !receiver_open(ctx, recv) {
        return;
    }
    // Still open: only an unresolved var is an error; an open literal has
    // no default here (`// stdlib: false`) and is left to its uses.
    let open = peel_ref_var(ctx, recv);
    if !matches!(ctx.slot(open), TySlot::Unresolved { literal: None }) {
        return;
    }
    kestrel_debug::ktrace!(
        "e106",
        "receiver of '{member}' unknown at its use: {open:?}"
    );
    ctx.report_error(InferError::TypeMustBeKnown {
        member: member.to_string(),
        span: span.clone(),
    });
    ctx.poison(open);
}

/// Settle a value before the code typed from it is generated (a match
/// scrutinee before its patterns, an assignment target before its closure
/// value): solve the left side and default the open literals it is built
/// from (unless it is itself a literal, which literal patterns may still
/// type).
fn settle_open_value(ctx: &mut InferCtx<'_>, scrut: TyVar) {
    if !receiver_open(ctx, scrut) {
        return;
    }
    settle_left(ctx);
    while receiver_open(ctx, scrut)
        && open_literal(ctx, peel_ref_var(ctx, scrut)).is_none()
        && default_literal_roots(ctx, scrut)
    {
        settle_left(ctx);
    }
}

/// The P2 operator rule (bidi ruling D2; Rust's built-in binop rule): the
/// two operands of a homogeneous arithmetic / comparison / bitwise operator
/// unify while both are still open numeric literals, so `1 + 2.5` is one
/// Float64 (int ⊔ float = float). Shifts and ranges are heterogeneous and
/// excluded. The operator's conformance stays an obligation, settled when
/// the joined literal is determined or defaulted.
fn unify_literal_operands(ctx: &mut InferCtx<'_>, protocol: Entity, recv: TyVar, args: &[CallArg]) {
    use kestrel_hir::builtin::Builtin;
    const HOMOGENEOUS: [Builtin; 14] = [
        Builtin::AddOperatorProtocol,
        Builtin::SubtractOperatorProtocol,
        Builtin::MultiplyOperatorProtocol,
        Builtin::DivideOperatorProtocol,
        Builtin::RemainderOperatorProtocol,
        Builtin::EqualsOperatorProtocol,
        Builtin::NotEqualsOperatorProtocol,
        Builtin::LessThanOperatorProtocol,
        Builtin::GreaterThanOperatorProtocol,
        Builtin::LessOrEqualOperatorProtocol,
        Builtin::GreaterOrEqualOperatorProtocol,
        Builtin::BitwiseAndOperatorProtocol,
        Builtin::BitwiseOrOperatorProtocol,
        Builtin::BitwiseXorOperatorProtocol,
    ];
    let [arg] = args else {
        return;
    };
    let numeric = |ctx: &InferCtx<'_>, tv: TyVar| {
        matches!(
            open_literal(ctx, tv),
            Some(LiteralKind::Integer | LiteralKind::Float)
        )
    };
    if !numeric(ctx, recv) || !numeric(ctx, arg.ty) {
        return;
    }
    if HOMOGENEOUS
        .iter()
        .any(|&b| ctx.resolver.builtin(b) == Some(protocol))
    {
        let _ = unify::unify(ctx, recv, arg.ty);
    }
}

/// A `.Case` / `.case(args)` with no written owner: its type comes only from
/// context.
fn is_bare_implicit_member(hir: &HirBody, id: HirExprId) -> bool {
    matches!(
        hir.exprs[id],
        HirExpr::ImplicitMember {
            owner: None,
            requirement: None,
            ..
        }
    )
}

/// `==` `!=` `<` `>` `<=` `>=`: both operands are the same type in the
/// ordinary case, so either one can type an implicit-member operand.
fn is_homogeneous_comparison(ctx: &InferCtx<'_>, protocol: Entity) -> bool {
    use kestrel_hir::builtin::Builtin;
    [
        Builtin::EqualsOperatorProtocol,
        Builtin::NotEqualsOperatorProtocol,
        Builtin::LessThanOperatorProtocol,
        Builtin::GreaterThanOperatorProtocol,
        Builtin::LessOrEqualOperatorProtocol,
        Builtin::GreaterOrEqualOperatorProtocol,
    ]
    .iter()
    .any(|&b| ctx.resolver.builtin(b) == Some(protocol))
}

/// The type `.name` resolves on when checked against `expected`: `expected`
/// itself when its nominal declares a member `name`, else the first type
/// argument that does (the `FromValue` promotion target of `Optional[T]` /
/// `Result[T, E]`). `None` leaves the lookup to the solver.
fn implicit_case_home(ctx: &InferCtx<'_>, expected: TyVar, name: &str) -> Option<TyVar> {
    let declares = |tv: TyVar| match ctx.slot(ctx.resolve(tv)) {
        TySlot::Resolved(TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. }) => ctx
            .query_ctx
            .children_of(*entity)
            .iter()
            .any(|&c| ctx.query_ctx.get::<Name>(c).is_some_and(|n| n.0 == name)),
        _ => false,
    };
    if declares(expected) {
        return Some(expected);
    }
    let TySlot::Resolved(TyKind::Struct { args, .. } | TyKind::Enum { args, .. }) =
        ctx.slot(ctx.resolve(expected))
    else {
        return None;
    };
    args.iter().copied().find(|&a| declares(a))
}

/// Type an operator's open literal receiver where the walker meets it
/// (bidi §4): Rule L from a known right operand (`100 + small`), else
/// Rule C from the pushed expected result (`let y: Int8 = 100 + 27`). What
/// neither decides waits for the end-of-body passes and defaulting.
fn type_literal_operator(
    ctx: &mut InferCtx<'_>,
    protocol: Entity,
    method: &HirName,
    recv: TyVar,
    args: &[CallArg],
    expect: Option<&(TyVar, Reason)>,
) {
    let Some(lit) = open_literal(ctx, recv) else {
        return;
    };
    if let [arg] = args
        && crate::solver::rule_l_applies(ctx, recv, arg.ty, protocol)
    {
        let _ = unify::unify(ctx, recv, arg.ty);
        return;
    }
    let (Some((expected, _)), Some(name)) = (expect, method.as_str()) else {
        return;
    };
    if !expectation_known(ctx, *expected) {
        return;
    }
    let result = ctx.fresh();
    let _ = unify::unify(ctx, result, *expected);
    if let Some(entity) = crate::solver_entail::rule_c_pick(ctx, lit, result, name, args) {
        let ty = ctx.named(entity, Vec::new());
        let _ = unify::unify(ctx, recv, ty);
    }
}

/// Run the solver over everything generated so far, Rule L included.
fn settle_left(ctx: &mut InferCtx<'_>) {
    crate::solver::fixpoint(ctx);
    while crate::solver::apply_operator_literal_adoption(ctx) {
        crate::solver::fixpoint(ctx);
    }
}

fn open_literal(ctx: &InferCtx<'_>, tv: TyVar) -> Option<LiteralKind> {
    match ctx.slot(ctx.resolve(tv)) {
        TySlot::Unresolved { literal } => *literal,
        _ => None,
    }
}

/// `tv` with one ref layer peeled (dispatch reads through refs).
fn peel_ref_var(ctx: &InferCtx<'_>, tv: TyVar) -> TyVar {
    match ctx.slot(ctx.resolve(tv)) {
        TySlot::Resolved(TyKind::Ref { pointee, .. }) => ctx.resolve(*pointee),
        _ => ctx.resolve(tv),
    }
}

/// Default every open literal `recv` is built from, walking back through
/// the pending constraints that produce it. Returns true on progress.
fn default_literal_roots(ctx: &mut InferCtx<'_>, recv: TyVar) -> bool {
    let mut roots = Vec::new();
    collect_literal_roots(ctx, recv, &mut Vec::new(), &mut roots);
    let mut progress = false;
    for tv in roots {
        if let Some(lit) = open_literal(ctx, tv) {
            progress |= crate::solver::default_literal_var(ctx, ctx.resolve(tv), lit);
        }
    }
    progress
}

/// The open literal vars `tv` is produced from: itself, or the inputs of
/// the pending constraint whose result it is (a call's or member's receiver
/// and arguments, an associated type's container, an interpolation's
/// accumulator), however many steps back. The walk is bounded by `seen`
/// (each var is expanded once), not by a depth: the receiver needs its
/// type now whatever the chain's length — `let a = xs(0); (a + b + c +
/// d).f()` reaches the index literal five steps back, and a fixed cap
/// turned that into a false E106.
fn collect_literal_roots(
    ctx: &InferCtx<'_>,
    tv: TyVar,
    seen: &mut Vec<TyVar>,
    out: &mut Vec<TyVar>,
) {
    let target = peel_ref_var(ctx, tv);
    if open_literal(ctx, target).is_some() {
        if !out.contains(&target) {
            out.push(target);
        }
        return;
    }
    if seen.contains(&target) || !matches!(ctx.slot(target), TySlot::Unresolved { .. }) {
        return;
    }
    seen.push(target);
    let produced_by = |r: &TyVar| peel_ref_var(ctx, *r) == target;
    let mut inputs: Vec<TyVar> = Vec::new();
    for c in &ctx.constraints {
        match c {
            Constraint::Call {
                callee,
                result,
                args,
                ..
            } if produced_by(result) => {
                inputs.push(*callee);
                inputs.extend(args.iter().map(|a| a.ty));
            },
            Constraint::Member {
                result,
                receiver,
                args,
                ..
            } if produced_by(result) => {
                inputs.push(*receiver);
                inputs.extend(args.iter().map(|a| a.ty));
            },
            Constraint::Associated {
                container, result, ..
            } if produced_by(result) => inputs.push(*container),
            Constraint::TupleIndex { tuple, result, .. } if produced_by(result) => {
                inputs.push(*tuple)
            },
            // A borrow's pointee comes from the borrowed expression
            // (`let e = &xs(at: 0)`).
            Constraint::BorrowPointee { inner, pointee, .. } if produced_by(pointee) => {
                inputs.push(*inner)
            },
            // A pattern binder comes from its scrutinee.
            Constraint::ImplicitPat {
                scrutinee, arg_tys, ..
            } if arg_tys.iter().any(produced_by) => inputs.push(*scrutinee),
            // A deferred value flow into it (an argument into a protocol
            // argument, a binding's initializer).
            Constraint::Coerce { from, to, .. } if produced_by(to) => inputs.push(*from),
            // A deferred ref decay (`let got = xs(0)` while the index's
            // literal still decides the element type).
            Constraint::EqualDecayed { value, target, .. } if produced_by(target) => {
                inputs.push(*value)
            },
            Constraint::Equal { a, b, .. } if produced_by(a) => inputs.push(*b),
            Constraint::Equal { a, b, .. } if produced_by(b) => inputs.push(*a),
            _ => {},
        }
    }
    for input in inputs {
        collect_literal_roots(ctx, input, seen, out);
    }
}

/// Unresolved (a ref's pointee counts: dispatch peels refs).
fn receiver_open(ctx: &InferCtx<'_>, recv: TyVar) -> bool {
    match ctx.slot(ctx.resolve(recv)) {
        TySlot::Unresolved { .. } => true,
        TySlot::Resolved(TyKind::Ref { pointee, .. }) => {
            matches!(ctx.slot(ctx.resolve(*pointee)), TySlot::Unresolved { .. })
        },
        _ => false,
    }
}

/// The function type a closure literal is checked against (bidi §8).
struct ClosureShape {
    kind: kestrel_ast::FnTypeKind,
    params: Vec<TyVar>,
    conventions: Vec<kestrel_ast::ParamConvention>,
    ret: TyVar,
}

/// `expected` as a [`ClosureShape`] when the closure can be checked against
/// it directly: a resolved function type of the closure's exact arity (an
/// `it` closure needs arity 1). Anything else — an open var, a
/// parameterless closure adapting to any arity — takes the synth path and
/// the solver's coercion rules.
fn expected_closure_shape(
    ctx: &InferCtx<'_>,
    hir: &HirBody,
    params: &[HirClosureParam],
    expected: TyVar,
) -> Option<ClosureShape> {
    // Only the shape is read here; the caller's coercion still decides the
    // conversion. So look through an Optional (`let f: (F)? = { … }`, or a
    // `dict(k)` place, typed by the getter's `(&V)?` until the setter is
    // picked) and a ref to the function type inside.
    let expected = optional_payload(ctx, expected).unwrap_or(expected);
    let expected = peel_ref_var(ctx, expected);
    let TySlot::Resolved(TyKind::Function {
        kind,
        params: eparams,
        conventions,
        ret,
    }) = ctx.slot(ctx.resolve(expected))
    else {
        return None;
    };
    if params.is_empty() || eparams.len() != params.len() {
        return None;
    }
    let _ = hir;
    Some(ClosureShape {
        kind: *kind,
        params: eparams.clone(),
        conventions: conventions.clone(),
        ret: *ret,
    })
}

/// `T` when `tv` is `Optional[T]`.
fn optional_payload(ctx: &InferCtx<'_>, tv: TyVar) -> Option<TyVar> {
    let optional = ctx.resolver.builtin(kestrel_hir::Builtin::OptionalEnum)?;
    match ctx.slot(ctx.resolve(tv)) {
        TySlot::Resolved(TyKind::Enum { entity, args } | TyKind::Struct { entity, args })
            if *entity == optional =>
        {
            args.first().copied()
        },
        _ => None,
    }
}

/// `check(closure, E)` (bidi §8): parameters, conventions, kind and return
/// type come from E, so the body is generated with its parameter types
/// already known. An annotated parameter must equal E's.
fn check_closure(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    params: &[HirClosureParam],
    body: &HirBlock,
    shape: ClosureShape,
) -> TyVar {
    let mut conventions = Vec::with_capacity(params.len());
    for ((p, &eparam), &econv) in params.iter().zip(&shape.params).zip(&shape.conventions) {
        let tv = match &p.ty {
            Some(ty) => {
                let lowered = lower_hir_ty(ctx, ty);
                ctx.equal(eparam, lowered, hir_ty_span(ty));
                lowered
            },
            None => eparam,
        };
        ctx.local_types.insert(p.local, tv);
        // An explicit `mutating` stays MutBorrow (a mismatch is the
        // coercion's to report); otherwise the expected convention.
        conventions.push(if p.is_mut {
            kestrel_ast::ParamConvention::MutBorrow
        } else {
            econv
        });
    }
    let param_tvs: Vec<TyVar> = params.iter().map(|p| ctx.local_types[&p.local]).collect();
    gen_closure_body(ctx, hir, body, shape.ret);
    ctx.function_conv(shape.kind, param_tvs, conventions, shape.ret)
}

/// Generate a closure body against its return type `ret_tv` (a `return`
/// inside returns from the closure).
fn gen_closure_body(ctx: &mut InferCtx<'_>, hir: &HirBody, body: &HirBlock, ret_tv: TyVar) {
    let saved_return_ty = ctx.return_ty;
    ctx.return_ty = ret_tv;
    let saved_return_ty_span = ctx.return_ty_span.take();
    // The tail is a value position: register before generating it.
    if let Some(tail) = body.tail_expr {
        mark_arm_value(ctx, hir, tail);
    }
    let body_tv = gen_block(ctx, hir, body);
    match body.tail_expr {
        Some(tail) => {
            if tail_is_exhaustive(hir, tail) {
                let span = expr_span(hir, tail);
                ctx.coerce(body_tv, ret_tv, tail, span);
            }
        },
        None if !block_diverges(hir, &body.stmts) => {
            let _ = unify::unify(ctx, body_tv, ret_tv);
        },
        None => {},
    }
    ctx.return_ty = saved_return_ty;
    ctx.return_ty_span = saved_return_ty_span;
}

/// Phase 1 of a call's arguments (bidi §8, Rust's two-pass
/// `check_argument_types`): closure and collection literals get a placeholder
/// var and are generated by [`finish_postponed`] once the call is emitted, so
/// they are checked against the parameter type the other arguments
/// determined. A collection literal checked against `Array[any P]` boxes each
/// element; synthesized first, it would fix its element type to the first
/// element's.
fn gen_call_args_phased(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    args: &[HirCallArg],
) -> (Vec<CallArg>, Vec<(TyVar, HirExprId)>) {
    let mut postponed = Vec::new();
    let args = args
        .iter()
        .map(|arg| {
            ctx.call_arg_exprs.insert(arg.value);
            let ty = if is_closure_literal(hir, arg.value) {
                let placeholder = ctx.fresh();
                // The call's own coercion treats it as the closure literal it
                // stands for.
                ctx.closure_literal_exprs.insert(arg.value);
                postponed.push((placeholder, arg.value));
                placeholder
            } else if is_collection_literal(hir, arg.value) {
                let placeholder = ctx.fresh();
                ctx.postponed_literal_args.insert(arg.value);
                postponed.push((placeholder, arg.value));
                placeholder
            } else {
                let ty = gen_expr(ctx, hir, arg.value);
                // A tuple-index / field argument is typed by its own
                // constraint, which may solve after the call's: its coercion
                // into the parameter waits for it, so a `&T` element (`f(a.0)`
                // on `a: (&T,)`) decays instead of being pinned to `T`.
                // (Operator calls keep coercing eagerly: `-1` must take the
                // parameter's type before literals default.)
                if matches!(
                    hir.exprs[arg.value],
                    HirExpr::TupleIndex { .. } | HirExpr::Field { .. }
                ) {
                    mark_synth_pending(ctx, hir, arg.value, ty);
                }
                ty
            };
            CallArg {
                label: arg.label.clone(),
                ty,
                value: arg.value,
                trailing_closure: arg.trailing_closure,
            }
        })
        .collect();
    (args, postponed)
}

/// `Optional[α]` for an optional-chain match, unified first with the outer
/// expectation when there is one (`let x: Int64? = a?.b` pins α).
fn optional_chain_expectation(
    ctx: &mut InferCtx<'_>,
    expect: Option<(TyVar, Reason)>,
    span: &Span,
) -> Option<(TyVar, Reason)> {
    let Some(optional) = ctx.query_ctx.query(kestrel_name_res::ResolveBuiltin {
        builtin: kestrel_hir::Builtin::OptionalEnum,
        root: ctx.root,
    }) else {
        return expect;
    };
    let payload = ctx.fresh();
    let optional_tv = ctx.named(optional, vec![payload]);
    let reason = match expect {
        Some((outer, reason)) => {
            ctx.equal_because(outer, optional_tv, span.clone(), reason.clone());
            reason
        },
        None => Reason::Unspecified,
    };
    Some((optional_tv, reason))
}

/// A closure literal as written, or the closure a placeholder argument
/// (`map(_.name)`, `f(_, 1)`) desugars to.
fn is_closure_literal(hir: &HirBody, id: HirExprId) -> bool {
    match &hir.exprs[id] {
        HirExpr::Closure { .. } => true,
        HirExpr::Sugar {
            kind: kestrel_hir::body::SugarKind::Placeholder,
            inner,
            ..
        } => is_closure_literal(hir, *inner),
        _ => false,
    }
}

/// A non-empty array or dictionary literal as written.
fn is_collection_literal(hir: &HirBody, id: HirExprId) -> bool {
    match &hir.exprs[id] {
        HirExpr::Array { elements, .. } => !elements.is_empty(),
        HirExpr::Dict { entries, .. } => !entries.is_empty(),
        _ => false,
    }
}

/// Phase 2: solve what the call and its other arguments determined, then
/// check each postponed literal against its parameter type, in source order.
fn finish_postponed(ctx: &mut InferCtx<'_>, hir: &HirBody, postponed: Vec<(TyVar, HirExprId)>) {
    if postponed.is_empty() {
        return;
    }
    crate::solver::fixpoint(ctx);
    for (placeholder, closure) in postponed {
        if is_collection_literal(hir, closure) {
            check_leaf(ctx, hir, closure, placeholder, Reason::Unspecified);
            continue;
        }
        ctx.expectation = Some((placeholder, Reason::Unspecified));
        let closure_tv = gen_expr(ctx, hir, closure);
        ctx.expectation = None;
        let span = expr_span(hir, closure);
        ctx.coerce(closure_tv, placeholder, closure, span);
    }
}

/// Instantiate an entity's type: reads the ECS to determine what kind of
/// entity it is, creates fresh TyVars for type params, and returns the
/// appropriate type (Function for callables, Named for types, etc.).
/// Instantiate an entity, using explicit type args if provided.
/// Instantiate a generic entity, returning (entity_type, fresh_type_arg_vars).
/// The type arg vars can be recorded in ctx.type_args for later retrieval.
/// True when `protocol` is the enclosing Self for the current body —
/// i.e. some ancestor of `ctx.owner` is either `protocol` itself or an
/// `Extension` whose target resolves to `protocol`.
///
/// Used to lower `Def(Protocol)` values as `SelfType` rather than `Named`,
/// so MIR sees `MirTy::SelfType` and monomorphization substitutes the
/// concrete conforming type at the call site.
fn is_enclosing_self_protocol(ctx: &InferCtx<'_>, protocol: Entity) -> bool {
    ctx.owning_self_protocol() == Some(protocol)
}

fn instantiate_entity_with_args(
    ctx: &mut InferCtx<'_>,
    entity: Entity,
    explicit_type_args: &[HirTy],
    site_span: &Span,
) -> (TyVar, Vec<TyVar>) {
    instantiate_entity_inner(ctx, entity, explicit_type_args, site_span)
}

/// `written` followed by an `Infer` slot for each later param that has a
/// declared default, stopping at the first without one (defaults are
/// trailing). `instantiate_entity_inner` registers the defaults.
fn pad_defaulted_type_args(ctx: &InferCtx<'_>, params: &[Entity], written: &[HirTy]) -> Vec<HirTy> {
    let span = hir_ty_span(&written[0]);
    let mut args = written.to_vec();
    for &param in params.iter().skip(written.len()) {
        if ctx
            .query_ctx
            .get::<kestrel_ast_builder::TypeAnnotation>(param)
            .is_none()
        {
            break;
        }
        args.push(HirTy::Infer(span.clone()));
    }
    args
}

fn instantiate_entity_inner(
    ctx: &mut InferCtx<'_>,
    entity: Entity,
    explicit_type_args: &[HirTy],
    site_span: &Span,
) -> (TyVar, Vec<TyVar>) {
    let qctx = ctx.query_ctx;
    let root = ctx.root;

    // Read type params and create fresh TyVars for them,
    // or use explicit type args if provided (e.g., Pointer[UInt8]).
    let type_param_entities: Vec<Entity> = qctx
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();

    // A nominal type named with some args (`Array[Int64].make()`) leaves its
    // trailing defaulted params to inference, falling back to the declared
    // default when nothing pins them, as a constructor call does.
    let written_len = explicit_type_args.len();
    let padded;
    let explicit_type_args = if written_len > 0
        && written_len < type_param_entities.len()
        && matches!(
            qctx.get::<NodeKind>(entity),
            Some(NodeKind::Struct | NodeKind::Enum)
        ) {
        padded = pad_defaulted_type_args(ctx, &type_param_entities, explicit_type_args);
        padded.as_slice()
    } else {
        explicit_type_args
    };

    // Validate explicit type arg arity
    if !explicit_type_args.is_empty() && explicit_type_args.len() != type_param_entities.len() {
        // Check parent entity fallback (e.g., Pointer[UInt8].nullPointer)
        // Also check extension target for extension methods (e.g., Box[i64].zero)
        let parent = qctx.parent_of(entity);
        let parent_matches = parent
            .and_then(|p| qctx.get::<TypeParams>(p))
            .is_some_and(|tp| tp.0.len() == explicit_type_args.len());
        let ext_target_matches = parent
            .filter(|p| qctx.get::<NodeKind>(*p) == Some(&NodeKind::Extension))
            .and_then(|ext| {
                qctx.query(kestrel_name_res::ExtensionTargetEntity {
                    extension: ext,
                    root: ctx.root,
                })
            })
            .and_then(|target| qctx.get::<TypeParams>(target))
            .is_some_and(|tp| tp.0.len() == explicit_type_args.len());
        if !parent_matches && !ext_target_matches {
            let total = type_param_entities.len();
            let span = hir_ty_span(&explicit_type_args[0]);
            ctx.report_error(InferError::TypeArgCountMismatch {
                expected: total,
                got: explicit_type_args.len(),
                span,
            });
        }
    }

    let fresh_type_args: Vec<TyVar> = if !explicit_type_args.is_empty()
        && explicit_type_args.len() == type_param_entities.len()
    {
        explicit_type_args
            .iter()
            .map(|t| lower_hir_ty(ctx, t))
            .collect()
    } else {
        let fresh: Vec<TyVar> = type_param_entities.iter().map(|_| ctx.fresh()).collect();
        for (&tv, &param) in fresh.iter().zip(&type_param_entities) {
            ctx.note_type_param_var(tv, param);
        }
        fresh
    };
    // The padded slots fall back to their declared defaults, and so does
    // every param of a nominal named bare (`String.make()`).
    let bare_nominal = written_len == 0
        && matches!(
            qctx.get::<NodeKind>(entity),
            Some(NodeKind::Struct | NodeKind::Enum)
        );
    if written_len < explicit_type_args.len() || bare_nominal {
        for (&tv, &param) in fresh_type_args
            .iter()
            .zip(&type_param_entities)
            .skip(written_len)
        {
            ctx.defer_type_param_default(tv, param);
        }
    }

    // Build substitution map: type param entity → fresh TyVar.
    // Used to instantiate generic param/return types with fresh vars.
    let mut subs: Vec<(Entity, TyVar)> = type_param_entities
        .iter()
        .zip(fresh_type_args.iter())
        .map(|(&e, &tv)| (e, tv))
        .collect();

    // If explicit type args don't match this entity's params (e.g., Pointer[UInt8].nullPointer
    // where [UInt8] is for Pointer's T, not nullPointer's params), check the parent entity.
    // Also handles extension methods: Box[i64].wrap where [i64] maps to Box's T.
    if !explicit_type_args.is_empty()
        && explicit_type_args.len() != type_param_entities.len()
        && let Some(parent) = qctx.parent_of(entity)
    {
        let parent_type_params: Vec<Entity> = qctx
            .get::<TypeParams>(parent)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        if explicit_type_args.len() == parent_type_params.len() {
            for (i, &param) in parent_type_params.iter().enumerate() {
                let tv = lower_hir_ty(ctx, &explicit_type_args[i]);
                subs.push((param, tv));
            }
        } else if qctx.get::<NodeKind>(parent) == Some(&NodeKind::Extension) {
            // Extension method: map explicit type args to the extension target's type params
            if let Some(target) = qctx.query(kestrel_name_res::ExtensionTargetEntity {
                extension: parent,
                root,
            }) {
                let target_type_params: Vec<Entity> = qctx
                    .get::<TypeParams>(target)
                    .map(|tp| tp.0.clone())
                    .unwrap_or_default();
                if explicit_type_args.len() == target_type_params.len() {
                    for (i, &param) in target_type_params.iter().enumerate() {
                        let tv = lower_hir_ty(ctx, &explicit_type_args[i]);
                        subs.push((param, tv));
                    }
                }
            }
        }
    }

    // For methods/functions inside extensions, the extension target's type params
    // need fresh TyVars even without explicit type args. Without this, return types
    // like `Box[T]` stay unresolved when calling `Box.wrap(42)` directly.
    // The same holds for a static member declared in the generic type itself
    // (`struct Box[T] { static func make(x: T) -> Box[T] }` called as
    // `Box.make(3)`): its `T` is inferred per use, not left rigid.
    if explicit_type_args.is_empty()
        && type_param_entities.is_empty()
        && let Some(parent) = qctx.parent_of(entity)
    {
        // The type whose params the member sees (e.g., Box's T).
        let owner = match qctx.get::<NodeKind>(parent) {
            Some(NodeKind::Extension) => qctx.query(kestrel_name_res::ExtensionTargetEntity {
                extension: parent,
                root,
            }),
            Some(NodeKind::Struct | NodeKind::Enum) => Some(parent),
            _ => None,
        };
        if let Some(target) = owner {
            let target_type_params: Vec<Entity> = qctx
                .get::<TypeParams>(target)
                .map(|tp| tp.0.clone())
                .unwrap_or_default();
            for &param in &target_type_params {
                if !subs.iter().any(|(e, _)| *e == param) {
                    // Unpinned, a defaulted param (`String`'s `A`) takes its
                    // default, as it does for `String()`.
                    let fresh = ctx.fresh();
                    ctx.defer_type_param_default(fresh, param);
                    subs.push((param, fresh));
                }
            }
        }
    }

    // A member an ancestor protocol declares, named from a sub-protocol's
    // body or extension (`Self.make()` in `extend Q`, `make` being `P`'s):
    // its signature's `Self` is P's, and here that is Q's `Self`.
    if let Some(current) = ctx.owning_self_protocol()
        && let Some(declaring) = ctx.declaring_protocol(entity)
        && declaring != current
        && qctx
            .query(kestrel_name_res::conformances::ConformingProtocols {
                entity: current,
                root,
            })
            .contains(&declaring)
    {
        let self_tv = ctx.self_type_ty(current);
        subs.push((declaring, self_tv));
    }

    // A static member of a pattern extension (`extend Box[(A, B)] { static
    // func … }` called as `Box[(Int64, Bool)].zero(…)`): bind its pattern
    // params from the owner's args. They lead the recorded args, after which
    // MIR's signature expects the member's own (`ExtensionOwnTypeParams`).
    let mut type_arg_vars = Vec::new();
    if let Some(ext) = qctx
        .parent_of(entity)
        .filter(|&p| qctx.get::<NodeKind>(p) == Some(&NodeKind::Extension))
        && let Some(target) = qctx.query(kestrel_name_res::ExtensionTargetEntity {
            extension: ext,
            root,
        })
    {
        let owner_args: Vec<TyVar> = qctx
            .get::<TypeParams>(target)
            .map(|tp| tp.0.clone())
            .unwrap_or_default()
            .iter()
            .filter_map(|p| subs.iter().find(|(e, _)| e == p).map(|&(_, tv)| tv))
            .collect();
        type_arg_vars =
            bind_extension_pattern_params(ctx, Some(ext), &owner_args, &mut subs, site_span);
    }
    type_arg_vars.extend(fresh_type_args.iter().copied());

    emit_where_clause_constraints_with_subs(ctx, entity, &subs, site_span);

    // Determine entity kind and build appropriate type
    let kind = qctx.get::<NodeKind>(entity);
    let entity_tv = match kind {
        // Functions and initializers: build Function type from Callable + return type
        Some(NodeKind::Function | NodeKind::Initializer) => {
            if let Some(param_hir_tys) = qctx.query(LowerCallableTypes { entity, root }) {
                let param_tvs: Vec<TyVar> = param_hir_tys
                    .iter()
                    .map(|t| match t {
                        Some(hir_ty) => lower_hir_ty_with_subs(ctx, hir_ty, &subs),
                        None => ctx.fresh(),
                    })
                    .collect();

                let ret_hir = qctx.query(LowerCallableReturnType { entity, root });
                let ret_tv = lower_return_ty_with_opaque(ctx, &ret_hir, entity, &subs);

                let fn_tv = ctx.function(param_tvs, ret_tv);
                mark_declared_mutating_params(ctx, fn_tv, entity);
                fn_tv
            } else {
                // Callable without params (shouldn't happen for functions)
                ctx.named(entity, fresh_type_args)
            }
        },

        // Enum case: build function type (payload → parent enum) or unit
        Some(NodeKind::EnumCase) => {
            let parent_enum = qctx.parent_of(entity);

            // For enum cases, type params come from the parent enum.
            // Reuse entries already pushed into the outer `subs` map (e.g. when
            // the caller wrote `Option[Int].None` — the parent's T was mapped to
            // i64 at line 1142-1146). Only allocate fresh TyVars for parent type
            // params that aren't already bound.
            let parent_subs: Vec<(Entity, TyVar)> = if let Some(pe) = parent_enum {
                let parent_tps: Vec<Entity> = qctx
                    .get::<TypeParams>(pe)
                    .map(|tp| tp.0.clone())
                    .unwrap_or_default();
                parent_tps
                    .into_iter()
                    .map(|tp| {
                        if let Some(&(_, tv)) = subs.iter().find(|(e, _)| *e == tp) {
                            (tp, tv)
                        } else {
                            (tp, ctx.fresh())
                        }
                    })
                    .collect()
            } else {
                vec![]
            };

            if let Some(param_hir_tys) = qctx.query(LowerCallableTypes { entity, root }) {
                // Case with payload → function from payload to enum type
                let param_tvs: Vec<TyVar> = param_hir_tys
                    .iter()
                    .map(|t| match t {
                        Some(hir_ty) => lower_hir_ty_with_subs(ctx, hir_ty, &parent_subs),
                        None => ctx.fresh(),
                    })
                    .collect();

                // Return type is the parent enum with the same fresh args
                let ret_tv = if let Some(pe) = parent_enum {
                    let parent_args: Vec<TyVar> = parent_subs.iter().map(|&(_, tv)| tv).collect();
                    ctx.named(pe, parent_args)
                } else {
                    ctx.fresh()
                };

                ctx.function(param_tvs, ret_tv)
            } else {
                // Unit case (no payload) → the parent enum type
                if let Some(pe) = parent_enum {
                    let parent_args: Vec<TyVar> = parent_subs.iter().map(|&(_, tv)| tv).collect();
                    ctx.named(pe, parent_args)
                } else {
                    ctx.named(entity, vec![])
                }
            }
        },

        // Types (struct, enum, protocol): return Named type with fresh args.
        // Protocols reached as values (`Self()`, `Self.method()`) from inside
        // the protocol's own body or an extension on it must surface as
        // `SelfType` so monomorphization substitutes the concrete conformer.
        Some(NodeKind::Protocol) if is_enclosing_self_protocol(ctx, entity) => {
            ctx.self_type_ty(entity)
        },
        Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol) => {
            ctx.named(entity, fresh_type_args)
        },

        // Fields: return the field's type
        Some(NodeKind::Field) => qctx
            .query(LowerTypeAnnotation { entity, root })
            .map(|hir_ty| lower_hir_ty(ctx, &hir_ty))
            .unwrap_or_else(|| ctx.fresh()),

        // Type parameters: return Param type, not Named
        Some(NodeKind::TypeParameter) => ctx.param(entity),

        // Default: Named type wrapping the entity
        _ => ctx.named(entity, fresh_type_args),
    };
    (entity_tv, type_arg_vars)
}

/// Bind `ext`'s pattern params (`ExtensionPatternParams`) for one use: a
/// fresh var each, pushed into `subs`, solved by equating every owner arg
/// with the target arg written in its position (`W[X]` against `W[Int64]`).
/// Returns the vars in `ExtensionOwnTypeParams` order, for the use's
/// recorded type args. Empty when `ext` has no pattern params.
pub(crate) fn bind_extension_pattern_params(
    ctx: &mut InferCtx<'_>,
    ext: Option<Entity>,
    owner_args: &[TyVar],
    subs: &mut Vec<(Entity, TyVar)>,
    span: &Span,
) -> Vec<TyVar> {
    let Some(ext) = ext else {
        return Vec::new();
    };
    let root = ctx.root;
    let pattern = ctx
        .query_ctx
        .query(kestrel_name_res::ExtensionPatternParams {
            extension: ext,
            root,
        });
    if pattern.is_empty() {
        return Vec::new();
    }
    kestrel_debug::ktrace!(
        "infer",
        "pattern params of {ext:?}: {} (owner args {owner_args:?})",
        pattern.len()
    );
    let tvs: Vec<TyVar> = pattern
        .iter()
        .map(|&(_, param)| {
            let tv = ctx.fresh();
            subs.push((param, tv));
            tv
        })
        .collect();
    let written = ctx
        .query_ctx
        .query(kestrel_hir_lower::LowerExtensionTargetTypeArgs {
            extension: ext,
            root,
        })
        .unwrap_or_default();
    for (hir_arg, &owner_arg) in written.iter().zip(owner_args) {
        let pattern_tv = lower_hir_ty_with_subs(ctx, hir_arg, subs);
        ctx.equal(owner_arg, pattern_tv, span.clone());
    }
    tvs
}

fn emit_where_clause_constraints_with_subs(
    ctx: &mut InferCtx<'_>,
    entity: Entity,
    subs: &[(Entity, TyVar)],
    site_span: &Span,
) {
    let where_clauses = ctx.query_ctx.query(crate::where_clauses::WhereClausesOf {
        entity,
        root: ctx.root,
    });
    for clause in where_clauses {
        match clause {
            // `T: not P` emits nothing here: negative bounds gate member
            // applicability (the kernel) and copy semantics, not body solving.
            crate::resolve::WhereClause::NotBound { .. } => {},
            crate::resolve::WhereClause::Bound {
                subject,
                protocol,
                protocol_type_args,
            } => {
                // G17 C7: a projection subject (`A.Item: P`) gets its call-site
                // obligation here, same as a bare `A: P`. `Reduce`, not
                // `Opaque`: the base is a call type-arg, so at `good(StrSrc(…))`
                // the obligation is really about `String`, and an unreduced
                // `StrSrc.Item` would be judged as an opaque projection — which
                // permits. `lower_subject` returns `None` when the subject's
                // root is not one of `subs`, and that skip is the deliberate
                // conservative permit for an abstract position.
                if let Some(tv) = lower_subject(
                    ctx,
                    &subject,
                    SubjectRoot::Subs(subs),
                    ProjectionPolicy::Reduce(site_span),
                ) {
                    // Call-site where-clause obligation: a TYPE-ARGUMENT
                    // bound (success instantiates witnesses at tv).
                    let arg_tvs: Vec<TyVar> = protocol_type_args
                        .iter()
                        .map(|hir_ty| lower_hir_ty_with_subs(ctx, hir_ty, subs))
                        .collect();
                    ctx.bound_typearg(tv, protocol, arg_tvs, site_span.clone());
                }
            },
            crate::resolve::WhereClause::Equality { subject, rhs } => {
                match subject.equality_lhs() {
                    Some(crate::resolve::EqualityLhs::Assoc { root, assoc }) => {
                        if let Some(&(_, tv)) = subs.iter().find(|(entity, _)| *entity == root) {
                            let assoc_result = ctx.fresh();
                            ctx.associated_entity(tv, assoc, assoc_result, site_span.clone());
                            let rhs_tv = lower_hir_ty_with_subs(ctx, &rhs, subs);
                            ctx.equal(assoc_result, rhs_tv, site_span.clone());
                        }
                    },
                    Some(crate::resolve::EqualityLhs::Direct(param)) => {
                        if let Some(&(_, tv)) = subs.iter().find(|(entity, _)| *entity == param) {
                            let rhs_tv = lower_hir_ty_with_subs(ctx, &rhs, subs);
                            ctx.types[tv.0 as usize] = crate::ty::TySlot::Redirect(rhs_tv);
                        }
                    },
                    None => {},
                }
            },
        }
    }
}

/// Strategy-1 well-formedness: every time a nominal type `N[A, B, …]` is
/// *formed* (annotation, parameter, return, field, nested arg), each type arg
/// must satisfy `N`'s copy bound for that position. A Copyable-by-default
/// container (`Array`, `Optional`, `Result`, …) carries an injected
/// `T: Copyable` bound (see `where_clauses::inject_implicit_copyable_bounds`);
/// emitting it here — at type formation, not only at value-`Def` references —
/// is what rejects `Result[Buffer]` (a Copyable type holding a non-Copyable
/// value) at its source site with a clean `DoesNotConform`, instead of letting
/// it reach the post-mono containment backstop (Inv-3b) as an ICE.
///
/// A written type is also checked against its params' other bounds
/// (`Hashable`, `Comparable`, …): nothing else checks a type that is only
/// annotated or built (`var d: [P: Int64] = [:]`), so a bad argument used to
/// surface only after monomorphization, inside std. The helper only pushes `conforms` constraints (it never
/// re-enters `lower_hir_ty`), so it can't recurse — nested args get their own
/// well-formedness from the recursive lowering of `arg_tvs` above.
/// Which builtin bounds a type-formation site checks (the single place the
/// formation rule lives; see `emit_formation_wellformedness`).
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FormationScope {
    /// A type the program forms explicitly — an annotation, parameter,
    /// return, field, literal default or constructor: every declared bound
    /// (Copyable, Cloneable and Static included).
    Written,
    /// A type inference forms by instantiating a member's signature
    /// (`collect() -> Array[Item]`): the Static bound only — the
    /// ref-containment soundness line. Copyable/Cloneable there would newly
    /// flag code the move checker already governs.
    Inferred,
}

/// Formation well-formedness: when `entity[arg_tvs]` is formed, each arg
/// must satisfy the (implicit or explicit) builtin bounds `scope` covers on
/// its type parameter, as a TYPE-ARGUMENT conformance obligation.
pub(crate) fn emit_formation_wellformedness(
    ctx: &mut InferCtx<'_>,
    entity: Entity,
    arg_tvs: &[TyVar],
    span: &Span,
    scope: FormationScope,
) {
    if arg_tvs.is_empty() {
        return;
    }
    let builtin = |b| {
        ctx.query_ctx.query(ResolveBuiltin {
            builtin: b,
            root: ctx.root,
        })
    };
    let mut checked: Vec<Entity> = Vec::new();
    checked.extend(builtin(Builtin::Static));
    if scope == FormationScope::Written {
        checked.extend(builtin(Builtin::Copyable));
        checked.extend(builtin(Builtin::Cloneable));
    }
    if checked.is_empty() && scope == FormationScope::Inferred {
        return;
    }
    // Positional map from the type's declared params to the formed args.
    let Some(params) = ctx
        .query_ctx
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
    else {
        return;
    };
    let where_clauses = ctx.query_ctx.query(crate::where_clauses::WhereClausesOf {
        entity,
        root: ctx.root,
    });
    for clause in where_clauses {
        let crate::resolve::WhereClause::Bound {
            subject, protocol, ..
        } = clause
        else {
            continue;
        };
        // TODO(G17 stage 3a): projection subjects are skipped here, as they
        // were when `ProjectionBound` was a separate variant.
        let Some(param) = subject.as_param() else {
            continue;
        };
        // A written type is checked against every bound its params
        // declare (`Dictionary[K, V] where K: Hashable`); an inferred one
        // only against the builtin ones (see `FormationScope`).
        if scope == FormationScope::Inferred && !checked.contains(&protocol) {
            continue;
        }
        let Some(pos) = params.iter().position(|p| *p == param) else {
            continue;
        };
        if let Some(&tv) = arg_tvs.get(pos) {
            ctx.conforms_typearg(tv, protocol, span.clone());
        }
    }
}

/// Is `entity[args]` an `any[B] P` whose `B` cannot box an existential?
/// E402 (`existential_box` analyzer) reports that once; the box's own
/// Copyable/Static wellformedness bounds against `rawany P` would only be
/// cascades of it.
fn is_invalid_existential_box(ctx: &InferCtx<'_>, entity: Entity, args: &[HirTy]) -> bool {
    matches!(args, [HirTy::RawExistential { .. }, ..])
        && ctx
            .query_ctx
            .query(kestrel_semantics::ExistentialBoxDefect {
                entity,
                root: ctx.root,
            })
            .is_some()
}

/// Convert an HirTy (already resolved during HIR lowering) to a TyVar.
pub fn lower_hir_ty(ctx: &mut InferCtx<'_>, ty: &HirTy) -> TyVar {
    lower_hir_ty_with_subs(ctx, ty, &[])
}

/// How a `WhereSubject`'s `Param` leaf becomes a TyVar.
///
/// An enum rather than a closure: a `FnMut(&mut InferCtx, Entity)` cannot be
/// held across `lower_subject`'s recursive call without re-borrowing `ctx`.
/// There are exactly two policies and both already exist in the tree.
#[derive(Clone, Copy)]
pub(crate) enum SubjectRoot<'a> {
    /// Look the entity up in a caller-supplied substitution; `None` on a miss.
    /// The "skip the clause" policy used by the call-site emitters.
    Subs(&'a [(Entity, TyVar)]),
    /// Mint-or-reuse via `InferCtx::param` — the "always succeeds" policy used
    /// by the method where-clause path.
    Mint,
}

/// How a `WhereSubject`'s `Projection` step becomes a TyVar (G17 stage 3a).
///
/// The two callers of `lower_subject` want opposite things from `T.Assoc`, and
/// getting it wrong is silent in both directions — hence a named policy rather
/// than a second copy of the walk.
#[derive(Clone, Copy)]
pub(crate) enum ProjectionPolicy<'a> {
    /// `ctx.assoc_projection` — the projection survives as an opaque
    /// `TyKind::AssocProjection`. Correct in *declaration* scope, where the base
    /// is a type parameter that will never reduce and the bound must stay
    /// nameable as `T.Assoc`.
    Opaque,
    /// `ctx.project_associated` — allocate a fresh TyVar *and* emit the
    /// `Associated` constraint that reduces it. Required at a **call site**: at
    /// `good(StrSrc(…))` the subject's base is concrete, and an opaque
    /// `StrSrc.Item` is judged by `solve_conforms` as an unreduced projection
    /// (which permits) instead of the `String` it denotes.
    Reduce(&'a Span),
}

/// Lower a where-clause subject to the TyVar the constraints should talk
/// about, preserving the receiver at every depth.
///
/// `Param`      → per `root`
/// `SelfType`   → `None`. Both callers are *call-site* / type-formation
///                emitters keyed on a substitution of declared type params;
///                neither has the receiver `Self` denotes, and the enclosing
///                entity is the wrong answer (D8). `None` = permit.
/// `Projection` → per `proj`, over `lower_subject(base)?`
///
/// Neither projection policy memoizes: caching would merge projection TyVars
/// that are distinct today.
pub(crate) fn lower_subject(
    ctx: &mut InferCtx<'_>,
    subject: &crate::resolve::WhereSubject,
    root: SubjectRoot<'_>,
    proj: ProjectionPolicy<'_>,
) -> Option<TyVar> {
    lower_subject_with_base(ctx, subject, root, proj).map(|(_, tv)| tv)
}

/// As [`lower_subject`], but also hands back the **base** of the outermost
/// projection — `Some(base_tv)` for `T.Assoc` / `T.Iter.Item`, `None` for a
/// bare `T`. That base is what `where_clause_assoc_subs` has to be keyed on;
/// re-walking the chain at the emitter to recover it would be a second answer
/// to the same question (G17 stage 3a).
pub(crate) fn lower_subject_with_base(
    ctx: &mut InferCtx<'_>,
    subject: &crate::resolve::WhereSubject,
    root: SubjectRoot<'_>,
    proj: ProjectionPolicy<'_>,
) -> Option<(Option<TyVar>, TyVar)> {
    use crate::resolve::WhereSubject;
    match subject {
        WhereSubject::Param(e) => match root {
            SubjectRoot::Subs(subs) => subs.iter().find(|(s, _)| s == e).map(|&(_, tv)| (None, tv)),
            SubjectRoot::Mint => Some((None, ctx.param(*e))),
        },
        WhereSubject::SelfType => None,
        WhereSubject::Projection { base, assoc } => {
            let base_tv = lower_subject(ctx, base, root, proj)?;
            let tv = match proj {
                ProjectionPolicy::Opaque => ctx.assoc_projection(base_tv, *assoc),
                ProjectionPolicy::Reduce(span) => {
                    ctx.project_associated(base_tv, *assoc, span.clone())
                },
            };
            Some((Some(base_tv), tv))
        },
    }
}

/// If `tv` resolves to `Array[E]`, return the TyVar for `E`; otherwise None.
/// Used by `HirStmt::Let` to feed the annotation's element type into an
/// array-literal RHS so element mismatches compare against the target
/// element type rather than each other.
/// Per element of a tuple literal of `arity`: is the expected tuple's slot
/// already a ref (`(&T, U)` from a return type or `let` annotation)? Such an
/// element is a ref position, not an always-decay aggregate element, so a
/// ref-returning call there keeps its reference. All `false` when nothing
/// pins the tuple's shape at generation time (the stage-1.5 decay applies).
fn expected_tuple_ref_slots(
    ctx: &InferCtx<'_>,
    expect: Option<&(TyVar, Reason)>,
    arity: usize,
) -> Vec<bool> {
    let slots = expect.and_then(|(expected, _)| match ctx.slot(ctx.resolve(*expected)) {
        TySlot::Resolved(TyKind::Tuple(elems)) if elems.len() == arity => Some(elems.clone()),
        _ => None,
    });
    match slots {
        Some(elems) => elems.iter().map(|&t| expected_is_ref(ctx, t)).collect(),
        None => vec![false; arity],
    }
}

fn extract_array_elem_hint(ctx: &InferCtx<'_>, tv: TyVar) -> Option<TyVar> {
    let resolved = ctx.resolve(tv);
    let TySlot::Resolved(crate::ty::TyKind::Struct { entity, args }) = ctx.slot(resolved) else {
        return None;
    };
    if ctx
        .resolver
        .builtin(kestrel_hir::Builtin::DefaultArrayLiteralType)
        != Some(*entity)
    {
        return None;
    }
    args.first().copied()
}

/// A collection literal whose expected type is a concrete conformer of its
/// literal protocol other than the default (`let v: J = [...]` with
/// `J: _ExpressibleByArrayLiteral`) IS that type: equate it now, before the
/// `Element`/`Key`/`Value` constraints are emitted, so they resolve on the spot
/// and the elements are checked against them instead of unifying with each
/// other (`[1, "two", true]`). Returns whether it adopted the expectation.
/// `container.<tag>` keyed by the TAGGED associated type's entity, never its
/// spelling: a conformer that also binds another protocol's same-named
/// `Element` must not hand that one to a literal or pattern. Without the
/// stdlib tag there is no such protocol, so nothing is constrained.
fn associated_builtin(
    ctx: &mut InferCtx<'_>,
    container: TyVar,
    tag: Builtin,
    result: TyVar,
    span: &Span,
) {
    if let Some(assoc) = ctx.resolver.builtin(tag) {
        ctx.associated_entity(container, assoc, result, span.clone());
    }
}

fn adopt_conformer_expectation(
    ctx: &mut InferCtx<'_>,
    literal_tv: TyVar,
    expect: &Option<(TyVar, Reason)>,
    literal: LiteralKind,
    span: &Span,
) -> bool {
    let Some((expected, _)) = expect else {
        return false;
    };
    let default = match literal {
        LiteralKind::Array => kestrel_hir::Builtin::DefaultArrayLiteralType,
        LiteralKind::Dictionary => kestrel_hir::Builtin::DefaultDictionaryLiteralType,
        _ => return false,
    };
    let TySlot::Resolved(kind) = ctx.slot(ctx.resolve(*expected)) else {
        return false;
    };
    let kind = kind.clone();
    let entity = match &kind {
        TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. } => *entity,
        _ => return false,
    };
    if ctx.resolver.builtin(default) == Some(entity)
        || !crate::unify::conforms_to_literal_protocol(ctx, &kind, literal)
    {
        return false;
    }
    ctx.equal(literal_tv, *expected, span.clone());
    true
}

/// If `tv` resolves to `Dictionary[K, V, ...]`, return TyVars for `(K, V)`.
/// Used by `HirStmt::Let` to feed annotated key/value types into a dictionary
/// literal RHS before entry constraints run.
fn extract_dict_entry_hint(ctx: &InferCtx<'_>, tv: TyVar) -> Option<(TyVar, TyVar)> {
    let resolved = ctx.resolve(tv);
    let TySlot::Resolved(crate::ty::TyKind::Struct { entity, args }) = ctx.slot(resolved) else {
        return None;
    };
    if ctx
        .resolver
        .builtin(kestrel_hir::Builtin::DefaultDictionaryLiteralType)
        != Some(*entity)
    {
        return None;
    }
    Some((*args.first()?, *args.get(1)?))
}

/// If a dictionary entry literal is already known not to be accepted by the
/// expected key/value type, emit the literal-protocol conformance obligation
/// directly and let the bad entry be covered by that diagnostic. Returning
/// true tells the caller to skip the structural equality that would otherwise
/// default the literal and cascade into "expected T got U".
fn emit_dict_literal_acceptance_error(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    expected: TyVar,
    expr: HirExprId,
    span: Span,
) -> bool {
    let Some(literal) = literal_kind_for_expr(hir, expr) else {
        return false;
    };
    let resolved = ctx.resolve(expected);
    let TySlot::Resolved(kind) = ctx.slot(resolved) else {
        return false;
    };
    if crate::unify::conforms_to_literal_protocol(ctx, kind, literal) {
        return false;
    }
    let Some(protocol) = literal_protocol(ctx, literal) else {
        return false;
    };
    ctx.conforms(expected, protocol, span);
    true
}

fn literal_kind_for_expr(hir: &HirBody, expr: HirExprId) -> Option<LiteralKind> {
    let HirExpr::Literal { value, .. } = &hir.exprs[expr] else {
        return None;
    };
    Some(match value {
        HirLiteral::Integer(_) => LiteralKind::Integer,
        HirLiteral::Float(_) => LiteralKind::Float,
        HirLiteral::String { .. } => LiteralKind::String,
        HirLiteral::Char { .. } => LiteralKind::Char,
        HirLiteral::Bool(_) => LiteralKind::Bool,
        HirLiteral::Null => LiteralKind::Null,
    })
}

fn literal_protocol(ctx: &InferCtx<'_>, literal: LiteralKind) -> Option<Entity> {
    let builtin = match literal {
        LiteralKind::Integer => Builtin::ExpressibleByIntegerLiteral,
        LiteralKind::Float => Builtin::ExpressibleByFloatLiteral,
        LiteralKind::String => Builtin::ExpressibleByStringLiteral,
        LiteralKind::Bool => Builtin::ExpressibleByBoolLiteral,
        LiteralKind::Char => Builtin::ExpressibleByCharLiteral,
        LiteralKind::Null => Builtin::ExpressibleByNullLiteral,
        LiteralKind::Array => Builtin::InternalExpressibleByArrayLiteral,
        LiteralKind::Dictionary => Builtin::InternalExpressibleByDictionaryLiteral,
        LiteralKind::StringInterpolation => Builtin::ExpressibleByStringInterpolation,
    };
    ctx.resolver.builtin(builtin)
}

/// Convert HirTy to TyVar, substituting type params found in `subs`.
/// Lower a callee's return type, creating TyKind::Opaque for any `HirTy::Opaque`
/// found at any depth in the type tree (e.g. `Optional[some Shape]`).
fn lower_return_ty_with_opaque(
    ctx: &mut InferCtx<'_>,
    ret_hir: &HirTy,
    callee: Entity,
    subs: &[(Entity, TyVar)],
) -> TyVar {
    match ret_hir {
        HirTy::Opaque {
            bounds,
            not_copyable,
            ..
        } => {
            if ctx.owner == callee {
                return ctx.return_ty;
            }
            lower_opaque_to_tyvar(ctx, bounds, *not_copyable, callee, subs)
        },
        // Recurse into structural types so nested opaques are handled
        HirTy::Struct { entity, args, .. } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_return_ty_with_opaque(ctx, a, callee, subs))
                .collect();
            ctx.struct_ty(*entity, arg_tvs)
        },
        HirTy::Enum { entity, args, .. } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_return_ty_with_opaque(ctx, a, callee, subs))
                .collect();
            ctx.enum_ty(*entity, arg_tvs)
        },
        HirTy::Tuple(elems, _) => {
            let tvs: Vec<TyVar> = elems
                .iter()
                .map(|e| lower_return_ty_with_opaque(ctx, e, callee, subs))
                .collect();
            ctx.tuple(tvs)
        },
        HirTy::Function {
            kind,
            params,
            param_conventions,
            ret,
            ..
        } => {
            let param_tvs: Vec<TyVar> = params
                .iter()
                .map(|p| lower_return_ty_with_opaque(ctx, p, callee, subs))
                .collect();
            let ret_tv = lower_return_ty_with_opaque(ctx, ret, callee, subs);
            ctx.function_conv(*kind, param_tvs, param_conventions.clone(), ret_tv)
        },
        // Non-structural types: delegate to the standard path
        _ => lower_hir_ty_with_subs(ctx, ret_hir, subs),
    }
}

/// Create a TyKind::Opaque TyVar from opaque bounds.
fn lower_opaque_to_tyvar(
    ctx: &mut InferCtx<'_>,
    bounds: &[HirTy],
    not_copyable: bool,
    callee: Entity,
    subs: &[(Entity, TyVar)],
) -> TyVar {
    let mut opaque_bounds = Vec::new();
    let mut bindings = Vec::new();
    for bound in bounds {
        let bound_tv = lower_hir_ty_with_subs(ctx, bound, subs);
        if let Some((protocol, pins)) = crate::solver::lower::opaque_bound(ctx, bound_tv) {
            opaque_bounds.push(protocol);
            bindings.extend(pins);
        }
    }

    crate::solver::lower::opaque_result(
        ctx,
        callee,
        opaque_bounds,
        bindings,
        not_copyable,
        None,
        subs,
    )
}

/// Used when instantiating generic entities: type params become fresh TyVars.
/// Also substitutes associated-type entities (where-clause equalities) in subs.
pub(crate) fn lower_hir_ty_with_subs(
    ctx: &mut InferCtx<'_>,
    ty: &HirTy,
    subs: &[(Entity, TyVar)],
) -> TyVar {
    match ty {
        HirTy::Struct { entity, args, span } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_hir_ty_with_subs(ctx, a, subs))
                .collect();
            if !is_invalid_existential_box(ctx, *entity, args) {
                emit_formation_wellformedness(
                    ctx,
                    *entity,
                    &arg_tvs,
                    span,
                    FormationScope::Written,
                );
            }
            ctx.struct_ty(*entity, arg_tvs)
        },
        HirTy::Enum { entity, args, span } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_hir_ty_with_subs(ctx, a, subs))
                .collect();
            if !is_invalid_existential_box(ctx, *entity, args) {
                emit_formation_wellformedness(
                    ctx,
                    *entity,
                    &arg_tvs,
                    span,
                    FormationScope::Written,
                );
            }
            ctx.enum_ty(*entity, arg_tvs)
        },
        HirTy::Protocol { entity, args, .. } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_hir_ty_with_subs(ctx, a, subs))
                .collect();
            ctx.protocol_ty(*entity, arg_tvs)
        },
        HirTy::RawExistential {
            bounds, bindings, ..
        } => {
            let bounds = bounds
                .iter()
                .filter_map(|b| match b {
                    HirTy::Protocol { entity, args, .. } => Some((
                        *entity,
                        args.iter()
                            .map(|a| lower_hir_ty_with_subs(ctx, a, subs))
                            .collect(),
                    )),
                    _ => None,
                })
                .collect();
            let bindings = bindings
                .iter()
                .map(|b| (b.assoc, lower_hir_ty_with_subs(ctx, &b.ty, subs)))
                .collect();
            ctx.raw_existential_ty(bounds, bindings)
        },
        // Opaque types: in `lower_hir_ty_with_subs`, HirTy::Opaque is only
        // reached for the defining body's own return type annotation, which
        // `create_return_type` intercepts. If we get here, fall through to a
        // fresh TyVar (defensive — shouldn't be reached in normal flow).
        HirTy::Opaque { .. } => ctx.fresh(),
        // An alias arrives expanded; a bounded one also checks its bounds.
        HirTy::Alias {
            alias,
            args,
            expanded,
            span,
        } => {
            let arg_tvs: Vec<TyVar> = args
                .iter()
                .map(|a| lower_hir_ty_with_subs(ctx, a, subs))
                .collect();
            crate::solver::assoc::emit_alias_bounds(ctx, *alias, &arg_tvs, span);
            lower_hir_ty_with_subs(ctx, expanded, subs)
        },
        // Abstract associated types participate in associated-type
        // substitution: where clauses map specific TypeAlias entities to TyVars.
        HirTy::AbstractAssoc { entity, .. } => {
            if let Some(&(_, tv)) = subs.iter().find(|(e, _)| e == entity) {
                return tv;
            }
            // R1 — the one genuinely baseless read: a bare `Item` here has
            // no receiver in scope, so C3's unambiguity rule applies —
            // a lone candidate answers, two or more fall through below.
            if let Some(tv) = ctx.assoc_sub("generate:AbstractAssoc", None, *entity) {
                return tv;
            }
            if let Some(&tv) = ctx.param_tyvars.get(entity) {
                return tv;
            }
            ctx.type_alias(*entity, Vec::new())
        },
        HirTy::AssocProjection { base, assoc, span } => {
            let base_tv = lower_hir_ty_with_subs(ctx, base, subs);
            // Short-circuit if this specific assoc is already bound via a
            // where-clause equality (e.g. `Item = (A, B)`). R2 — since C3 the
            // equality has to be about *this* base to answer here.
            if let Some(tv) = ctx.assoc_sub("generate:AssocProjection", Some(base_tv), *assoc) {
                return tv;
            }
            ctx.project_associated(base_tv, *assoc, span.clone())
        },
        HirTy::Tuple(types, _) => {
            let elem_tvs: Vec<TyVar> = types
                .iter()
                .map(|t| lower_hir_ty_with_subs(ctx, t, subs))
                .collect();
            ctx.tuple(elem_tvs)
        },
        HirTy::Function {
            kind,
            params,
            param_conventions,
            ret,
            ..
        } => {
            let param_tvs: Vec<TyVar> = params
                .iter()
                .map(|p| lower_hir_ty_with_subs(ctx, p, subs))
                .collect();
            let ret_tv = lower_hir_ty_with_subs(ctx, ret, subs);
            ctx.function_conv(*kind, param_tvs, param_conventions.clone(), ret_tv)
        },
        HirTy::Param(entity, _) => {
            // Check substitution map first (for instantiated type params)
            if let Some(&(_, tv)) = subs.iter().find(|(e, _)| e == entity) {
                return tv;
            }
            ctx.param(*entity)
        },
        HirTy::SelfType(entity, _) => {
            // A subs entry keyed on the owning protocol binds that protocol's
            // `Self` to a known conformer — e.g. the `T` of `T: Iterable` when
            // lowering an associated type's where-clause RHS (G25 step 1).
            if let Some(&(_, tv)) = subs.iter().find(|(e, _)| e == entity) {
                return tv;
            }
            // Otherwise preserve the "this is Self" identity through inference output so
            // MIR receives `MirTy::SelfType` and monomorphization substitutes
            // it with the caller's concrete self type. `TyKind::SelfType(P)`
            // behaves like `Protocol(P)` for associated-type / conformance
            // lookups but is distinguished at `kind_to_resolved`.
            // `lower_hir_ty_sub` still substitutes this with the concrete
            // receiver TyVar at method-dispatch time.
            ctx.self_type_ty(*entity)
        },
        HirTy::Never(_) => ctx.never(),
        HirTy::Infer(_) => {
            let tv = ctx.fresh();
            ctx.mark_wildcard(tv);
            tv
        },
        HirTy::Error(span) => ctx.report_error(InferError::FromHir { span: span.clone() }),
        // Stage 1: a ref survives HIR lowering in return position only (the
        // E481 carve-out); free-function ref returns land here.
        HirTy::Ref {
            inner, mutating, ..
        } => {
            let pointee = lower_hir_ty_with_subs(ctx, inner, subs);
            ctx.ref_ty(pointee, *mutating)
        },
    }
}

/// Convert a literal value to a TyVar with a literal kind marker.
fn literal_to_tyvar(ctx: &mut InferCtx<'_>, value: &HirLiteral) -> TyVar {
    match value {
        HirLiteral::Integer(_) => ctx.fresh_literal(LiteralKind::Integer),
        HirLiteral::Float(_) => ctx.fresh_literal(LiteralKind::Float),
        HirLiteral::String { .. } => ctx.fresh_literal(LiteralKind::String),
        HirLiteral::Char { .. } => ctx.fresh_literal(LiteralKind::Char),
        HirLiteral::Bool(_) => ctx.fresh_literal(LiteralKind::Bool),
        HirLiteral::Null => ctx.fresh_literal(LiteralKind::Null),
    }
}

/// Extract the span from an expression.
/// Whether this If expression is the desugared form of a guard statement.
/// Guard lowers to `HirStmt::Expr { HirExpr::If { then: empty, else: body } }`
/// and the statement id is tracked in `hir.guard_stmts`.
fn is_guard_if(hir: &HirBody, expr_id: HirExprId) -> bool {
    hir.guard_stmts.iter().any(
        |&stmt_id| matches!(&hir.stmts[stmt_id], HirStmt::Expr { expr, .. } if *expr == expr_id),
    )
}

/// Record an ALWAYS-DECAY value position in `always_decay_exprs` (stage
/// 1.5): `if`/`match` arm values (refs cannot cross merges) and
/// array/tuple/dict literal elements (aggregates own their elements).
/// Recurses through `Block` wrappers to the tail expression — the set is
/// keyed by the CALL's expr id and `bind_call_result` only consults it for
/// resolved call results, so marking a non-call tail is inert; nested
/// `if`/`match` arms are marked by their own generation.
fn mark_arm_value(ctx: &mut InferCtx<'_>, hir: &HirBody, id: HirExprId) {
    match &hir.exprs[id] {
        HirExpr::Block { body, .. } => {
            if let Some(tail) = body.tail_expr {
                mark_arm_value(ctx, hir, tail);
            }
        },
        _ => {
            kestrel_debug::ktrace!("arm-decay", "mark arm value {id:?} owner={:?}", ctx.owner);
            ctx.always_decay_exprs.insert(id);
        },
    }
}

/// `mark_arm_value` for an `if` branch, which holds its `HirBlock` directly.
fn mark_arm_value_block(ctx: &mut InferCtx<'_>, hir: &HirBody, block: &HirBlock) {
    if let Some(tail) = block.tail_expr {
        mark_arm_value(ctx, hir, tail);
    }
}

/// Is this value expression a LOCAL read (through block tails)? Only local
/// reads can be late-resolving refs (a pattern-payload ref binding's type
/// lands after generation), so only they take the DEFERRED decayed equate.
/// Everything else keeps the eager-peel + Equal path: expected-driven arm
/// values (implicit members, literals) need the target to flow INTO them
/// immediately — deferring would deadlock the resolution.
fn value_expr_is_local(hir: &HirBody, id: HirExprId) -> bool {
    match &hir.exprs[id] {
        HirExpr::Local(..) => true,
        HirExpr::Block { body, .. } => body
            .tail_expr
            .is_some_and(|tail| value_expr_is_local(hir, tail)),
        _ => false,
    }
}

/// Equate an arm/element value with its result slot, picking deferred
/// decay (local reads — see `Constraint::EqualDecayed`) or the eager
/// stage-1.5 peel + Equal (everything else).
fn equate_decaying_value(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    value_expr: HirExprId,
    value_tv: TyVar,
    target_tv: TyVar,
    span: Span,
    reason: Reason,
) {
    if value_expr_is_local(hir, value_expr) {
        ctx.equal_decayed_because(value_tv, target_tv, span, reason);
    } else {
        let peeled = peel_value_ref_tv(ctx, value_tv);
        // Target first, like `EqualDecayed` and array elements: a mismatch
        // reads "expected <result type> got <this arm>", which is what the
        // `FirstArm` reason explains.
        ctx.equal_because(target_tv, peeled, span, reason);
    }
}

/// The reason a value is checked against the function's return type: its
/// declared return type, when there is one to point at.
fn return_reason(ctx: &InferCtx<'_>) -> Reason {
    ctx.return_ty_span
        .clone()
        .map_or(Reason::Unspecified, Reason::Return)
}

/// Shallow ref peel for Equal-based decay sites (match scrutinee wiring,
/// arm-value equates, literal-element equates): a RESOLVED `Ref` yields
/// its pointee, anything else passes through. The complement of the
/// expr-id decay sets: named ref bindings — the only non-call ref-typed
/// exprs — are structurally-resolved Refs from generation time (locals
/// are defined before use), while pending ref-returning CALLS are still
/// unresolved here and decay via `bind_call_result` instead. A missed
/// site surfaces as a `validate_ref_placement` diagnostic, never a
/// miscompile.
/// [`peel_ref_tv`] for a VALUE position (a tuple element, an arm value): a
/// ref to an unsized pointee has no value to copy out, so it stays the ref
/// (`(s.trimmed(), 1)` is a `(&StringSlice, Int64)`).
fn peel_value_ref_tv(ctx: &mut InferCtx<'_>, tv: TyVar) -> TyVar {
    let r = ctx.resolve(tv);
    match ctx.slot(r) {
        TySlot::Resolved(TyKind::Ref { pointee, .. })
            if crate::solver::pointee_sizedness(ctx, *pointee) != Some(false) =>
        {
            *pointee
        },
        _ => tv,
    }
}

fn peel_ref_tv(ctx: &mut InferCtx<'_>, tv: TyVar) -> TyVar {
    let r = ctx.resolve(tv);
    match ctx.slot(r) {
        TySlot::Resolved(TyKind::Ref { pointee, .. }) => *pointee,
        _ => tv,
    }
}

/// Get the span of a block's value expression (tail expr or last statement expr).
/// Returns None if the block has no value expression.
fn block_value_span(hir: &HirBody, block: &HirBlock) -> Option<Span> {
    if let Some(tail) = block.tail_expr {
        return Some(expr_span(hir, tail));
    }
    // Check if last statement is an expression
    if let Some(&last_id) = block.stmts.last()
        && let HirStmt::Expr { expr, .. } = &hir.stmts[last_id]
    {
        return Some(expr_span(hir, *expr));
    }
    None
}

fn expr_span(hir: &HirBody, id: HirExprId) -> Span {
    match &hir.exprs[id] {
        HirExpr::Literal { span, .. }
        | HirExpr::Tuple { span, .. }
        | HirExpr::Array { span, .. }
        | HirExpr::Dict { span, .. }
        | HirExpr::Closure { span, .. }
        | HirExpr::Local(_, span)
        | HirExpr::Def(_, _, span)
        | HirExpr::TypeRef { span, .. }
        | HirExpr::OverloadSet { span, .. }
        | HirExpr::Borrow { span, .. }
        | HirExpr::Field { span, .. }
        | HirExpr::TupleIndex { span, .. }
        | HirExpr::ImplicitMember { span, .. }
        | HirExpr::Call { span, .. }
        | HirExpr::MethodCall { span, .. }
        | HirExpr::ProtocolCall { span, .. }
        | HirExpr::If { span, .. }
        | HirExpr::Loop { span, .. }
        | HirExpr::Match { span, .. }
        | HirExpr::Break { span, .. }
        | HirExpr::Continue { span, .. }
        | HirExpr::Return { span, .. }
        | HirExpr::Assign { span, .. }
        | HirExpr::Block { span, .. }
        | HirExpr::Error { span }
        | HirExpr::TakePayload { span, .. }
        | HirExpr::Sugar { span, .. } => span.clone(),
    }
}

/// Extract a span from a HirTy.
pub(crate) fn hir_ty_span(ty: &HirTy) -> Span {
    match ty {
        HirTy::Struct { span, .. }
        | HirTy::Enum { span, .. }
        | HirTy::Protocol { span, .. }
        | HirTy::Alias { span, .. }
        | HirTy::AbstractAssoc { span, .. }
        | HirTy::AssocProjection { span, .. }
        | HirTy::Tuple(_, span)
        | HirTy::Function { span, .. }
        | HirTy::Param(_, span)
        | HirTy::SelfType(_, span)
        | HirTy::Opaque { span, .. }
        | HirTy::RawExistential { span, .. }
        | HirTy::Never(span)
        | HirTy::Infer(span)
        | HirTy::Error(span)
        | HirTy::Ref { span, .. } => span.clone(),
    }
}

/// Generate constraints for a fully-resolved enum variant pattern.
/// Constrains scrutinee to be the parent enum type and binds arg patterns
/// to the case's payload types.
fn gen_variant_pat(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    entity: Entity,
    args: &[HirPatArg],
    scrutinee_tv: TyVar,
    span: &Span,
    source: MatchSource,
) {
    // The scrutinee must be the case's enum (with fresh args, so the
    // pattern can drive the scrutinee's inference).
    if let Some(parent_enum) = ctx.query_ctx.parent_of(entity) {
        let parent_args: Vec<TyVar> = ctx
            .query_ctx
            .get::<TypeParams>(parent_enum)
            .map(|tp| tp.0.iter().map(|_| ctx.fresh()).collect())
            .unwrap_or_default();
        let enum_tv = ctx.named(parent_enum, parent_args);
        ctx.equal(scrutinee_tv, enum_tv, span.clone());
    }
    // Bind the payload against the settled scrutinee, like an implicit
    // `.Case` (bidi P3f) — so an error scrutinee poisons the bindings
    // instead of leaving them uninferred — but with the case pinned.
    let arg_tys: Vec<TyVar> = args.iter().map(|_| ctx.fresh()).collect();
    let name = ctx
        .query_ctx
        .get::<Name>(entity)
        .map(|n| n.0.clone())
        .unwrap_or_default();
    let pat = crate::constraint::Constraint::ImplicitPat {
        scrutinee: scrutinee_tv,
        name,
        case: Some(entity),
        arg_tys: arg_tys.clone(),
        labels: args.iter().map(|a| a.label.clone()).collect(),
        span: span.clone(),
    };
    if receiver_open(ctx, scrutinee_tv) {
        ctx.constraints.push(pat);
    } else {
        crate::solver::solve_now(ctx, pat);
    }
    for (arg, &tv) in args.iter().zip(&arg_tys) {
        gen_pat(ctx, hir, arg.pattern, tv, source);
    }
}

/// Payload sub-patterns bind by position, like call arguments: a label, when
/// written, must name the payload at that position. `.A(y: b, x: a)` against
/// `case A(x:, y:)` is rejected rather than silently binding `b` to `x`.
pub(crate) fn check_variant_pattern_labels(
    ctx: &mut InferCtx<'_>,
    case: Entity,
    labels: &[Option<String>],
    span: &Span,
) {
    let params = ctx
        .query_ctx
        .get::<kestrel_ast_builder::Callable>(case)
        .map(|c| c.params.clone())
        .unwrap_or_default();
    for (i, label) in labels.iter().enumerate() {
        let Some(got) = label else { continue };
        let expected = params.get(i).and_then(|p| p.label.clone());
        if expected.as_deref() != Some(got.as_str()) {
            ctx.report_error(InferError::LabelMismatch {
                expected,
                got: Some(got.clone()),
                got_is_param_name: false,
                span: span.clone(),
            });
        }
    }
}

/// Generate constraints for an implicit variant pattern (.CaseName).
/// Creates fresh TyVars for each sub-pattern binding and emits an
/// ImplicitPat constraint. The solver defers until the scrutinee type
/// is concrete, then looks up the case and equates the binding TyVars
/// with the payload types (properly substituted with scrutinee type args).
fn gen_implicit_variant_pat(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    name: &str,
    args: &[HirPatArg],
    scrutinee_tv: TyVar,
    span: &Span,
    source: MatchSource,
) {
    let arg_tys: Vec<TyVar> = args.iter().map(|_| ctx.fresh()).collect();
    // Resolve the case against the (settled) scrutinee first, so each
    // sub-pattern is generated against its known payload type (bidi P3f).
    let pat = crate::constraint::Constraint::ImplicitPat {
        scrutinee: scrutinee_tv,
        name: name.to_string(),
        case: None,
        arg_tys: arg_tys.clone(),
        labels: args.iter().map(|a| a.label.clone()).collect(),
        span: span.clone(),
    };
    if receiver_open(ctx, scrutinee_tv) {
        ctx.constraints.push(pat);
    } else {
        crate::solver::solve_now(ctx, pat);
    }
    for (arg, &tv) in args.iter().zip(&arg_tys) {
        gen_pat(ctx, hir, arg.pattern, tv, source);
    }
}

/// Generate constraints for a struct pattern.
/// Constrains scrutinee to be the struct type and binds each field pattern
/// to the field's declared type.
fn gen_struct_pat(
    ctx: &mut InferCtx<'_>,
    hir: &HirBody,
    entity: Entity,
    fields: &[HirStructPatField],
    scrutinee_tv: TyVar,
    span: &Span,
    source: MatchSource,
) {
    let qctx = ctx.query_ctx;
    let root = ctx.root;

    // Create the struct type with fresh type args
    let type_params: Vec<Entity> = qctx
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let fresh_args: Vec<TyVar> = type_params.iter().map(|_| ctx.fresh()).collect();
    // Field types name the struct's params; bind them to the scrutinee's
    // args (as `gen_variant_pat` does for enum payloads), so `Wrap[Page] {
    // value: p }` types `p` as `Page`, not `T`.
    let subs: Vec<(Entity, TyVar)> = type_params
        .iter()
        .copied()
        .zip(fresh_args.iter().copied())
        .collect();
    let struct_tv = ctx.named(entity, fresh_args);

    // Scrutinee must be this struct type
    ctx.equal(scrutinee_tv, struct_tv, span.clone());

    // For each field in the pattern, find the matching Field child and constrain
    let children: Vec<Entity> = qctx.children_of(entity).to_vec();
    for field in fields {
        let Some(field_name_str) = field.field_name.as_str() else {
            // Pattern field with missing name — parser already reported the
            // gap; skip resolution so we don't emit a "no field" cascade.
            continue;
        };
        let found = children.iter().find(|&&child| {
            qctx.get::<NodeKind>(child) == Some(&NodeKind::Field)
                && qctx
                    .get::<Name>(child)
                    .is_some_and(|n| n.0 == field_name_str)
        });
        let field_tv = found
            .and_then(|&child| {
                qctx.query(LowerTypeAnnotation {
                    entity: child,
                    root,
                })
                .map(|hir_ty| lower_hir_ty_with_subs(ctx, &hir_ty, &subs))
            })
            .unwrap_or_else(|| {
                let tv = ctx.fresh();
                // Unknown field — an analyzer reports the error. Poison the
                // binding TyVar to suppress a cascading "could not infer type".
                if found.is_none() {
                    ctx.poison(tv);
                }
                tv
            });

        if let Some(pat) = field.pattern {
            gen_pat(ctx, hir, pat, field_tv, source);
        }
    }
}

fn stmt_span(hir: &HirBody, id: HirStmtId) -> Span {
    match &hir.stmts[id] {
        HirStmt::Let { span, .. } | HirStmt::Expr { span, .. } | HirStmt::Deinit { span, .. } => {
            span.clone()
        },
    }
}

/// A named function's value takes its `mutating` parameters by `MutBorrow`,
/// as declared: the value's `Args` (`some (mutating T) -> R`) and the
/// convention checks against an expected function type read them from its
/// type. Every other parameter keeps the bare value's `Consuming` default.
pub(crate) fn mark_declared_mutating_params(ctx: &mut InferCtx<'_>, fn_tv: TyVar, entity: Entity) {
    let Some(callable) = ctx.query_ctx.get::<kestrel_ast_builder::Callable>(entity) else {
        return;
    };
    let mutating: Vec<usize> = callable
        .params
        .iter()
        .enumerate()
        .filter(|(_, p)| p.is_mut && !p.is_consuming)
        .map(|(i, _)| i)
        .collect();
    for index in mutating {
        ctx.set_fn_param_convention(fn_tv, index, kestrel_ast::ParamConvention::MutBorrow);
    }
}

/// How the overloads in `callables` are called, for a "no matching overload"
/// note: `Set(from:)`, with `_` for an unlabeled argument. Lists at most six.
fn overload_spellings(
    qctx: &kestrel_hecs::QueryContext<'_>,
    name: &str,
    callables: &[Entity],
) -> Vec<String> {
    let mut spellings: Vec<String> = callables
        .iter()
        .filter_map(|&e| qctx.get::<Callable>(e))
        .map(|callable| {
            let args: Vec<String> = callable
                .params
                .iter()
                .map(|p| p.label.as_deref().map_or("_:".into(), |l| format!("{l}:")))
                .collect();
            format!("`{name}({})`", args.concat())
        })
        .collect();
    spellings.dedup();
    spellings.truncate(6);
    spellings
}
