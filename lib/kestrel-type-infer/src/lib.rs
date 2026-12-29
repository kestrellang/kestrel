//! kestrel-type-infer: Bidirectional constraint-based type inference.
//!
//! Takes `HirBody` (from HIR lowering) and produces `TypedBody` with
//! resolved types, member resolutions, and promotions. Uses a fixpoint
//! solver over 6 constraint types with Hindley-Milner-style unification.
//!
//! Pipeline position:
//! ```text
//! HIR Lowering (HirBody) → Type Inference (this crate) → TypedBody
//! ```

pub mod captures;
mod collections;
pub mod compare;
pub mod conformance;
pub mod constraint;
pub mod ctx;
pub mod decl_types;
mod entail_layer;
pub mod entailment;
pub mod error;
mod existential;
pub mod generate;
pub mod init_flow;
pub mod mutating_use;
pub mod obligations;
pub mod opaque;
mod optional_chain;
mod pipe;
pub mod resolve;
pub mod result;
pub mod solver;
mod solver_entail;
pub mod ty;
pub mod unify;
pub mod where_clauses;

use crate::collections::HashMap;
use std::sync::Arc;

use kestrel_ast_builder::{Callable, EnclosingContainer, NodeKind, TypeParams};
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir_lower::{
    LowerBody, LowerCallableTypes, LowerExtensionTargetTypeArgs, LowerTypeAnnotation,
};
use kestrel_span::Span;

use ctx::InferCtx;
use resolve::WorldResolver;
use result::TypedBody;

pub use captures::{CaptureKind, CapturedPlace, ClosureCaptureMap, ClosureCaptures, PlaceKey};
pub use conformance::{
    extension_bounds_hold, resolved_satisfies, type_satisfies, type_test_blocker,
};
pub use error::describe_fn_kind;
pub use init_flow::{AssignKind, EmptySelf, EmptyUse, InitFlow, InitFlowMap, InitPlace};
pub use opaque::{OpaqueConcrete, OpaqueConcreteTy, origin_type_params, substitute_resolved_ty};

/// Resolve the logical enclosing container for a function-like entity.
/// Setters have an `EnclosingContainer` component set at build time;
/// everything else just uses its direct parent.
fn accessor_enclosing_container(qctx: &QueryContext<'_>, entity: Entity) -> Option<Entity> {
    if let Some(ec) = qctx.get::<EnclosingContainer>(entity) {
        return Some(ec.0);
    }
    qctx.parent_of(entity)
}

// ===== InferBody query =====

/// Query: infer types for a function/init/getter body.
///
/// Reads HirBody (from LowerBody query), generates constraints,
/// solves them, and returns a TypedBody with resolved types.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct InferBody {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for InferBody {
    // Arc-wrapped: TypedBody is large and widely re-queried; memo cache hits
    // clone the Output, so share one allocation instead of deep-copying.
    type Output = Option<Arc<TypedBody>>;

    fn describe(&self) -> String {
        format!("InferBody(entity={:?})", self.entity)
    }

    fn execute(&self, query_ctx: &QueryContext<'_>) -> Option<Arc<TypedBody>> {
        // Get the HIR body
        let hir = query_ctx.query(LowerBody {
            entity: self.entity,
            root: self.root,
        })?;

        // A literal with no expected type takes the kind its body implies
        // (a write to a capture makes it `mutating`), which needs the typed
        // body to see. Re-infer with those kinds until they settle; only
        // bodies with such a literal pay for a second pass.
        let mut hints = HashMap::default();
        for _ in 0..4 {
            let typed = infer_once(query_ctx, self.entity, self.root, &hir, &hints);
            let mut next = hints.clone();
            next.extend(captures::implied_closure_kinds(
                query_ctx, self.root, &typed, &hir,
            ));
            if next == hints {
                return Some(Arc::new(typed));
            }
            hints = next;
        }
        Some(Arc::new(infer_once(
            query_ctx,
            self.entity,
            self.root,
            &hir,
            &hints,
        )))
    }
}

/// One inference pass over `hir`, building each closure literal with no
/// expected type at its `hints` kind.
fn infer_once(
    query_ctx: &QueryContext<'_>,
    entity: Entity,
    root: Entity,
    hir: &kestrel_hir::body::HirBody,
    hints: &HashMap<kestrel_hir::body::HirExprId, kestrel_ast::FnTypeKind>,
) -> TypedBody {
    // Create the type resolver
    let resolver = WorldResolver {
        // see TypeResolver trait doc — body_owner is the body being inferred
        ctx: query_ctx,
        root: root,
        body_owner: entity,
    };

    // Create inference context
    let mut infer_ctx = InferCtx::new(&resolver, query_ctx, entity, root);
    infer_ctx.closure_kind_hints = hints.clone();

    // Create TyVars for params based on Callable component
    let param_types = create_param_types(&mut infer_ctx, query_ctx, entity);

    // Create return type TyVar from TypeAnnotation component
    let return_ty = create_return_type(&mut infer_ctx, query_ctx, entity);

    // Settle the assumptions as one batch, then check the body against
    // them, deciding each constraint where it is emitted (bidi P5).
    solver::fixpoint(&mut infer_ctx);
    infer_ctx.eager = true;

    // Generate constraints from HIR
    generate::generate(&mut infer_ctx, hir, &param_types, return_ty);

    // Solve
    obligations::finish_body(&mut infer_ctx, hir);

    // Settle each `?.` bind's method now that members are resolved.
    optional_chain::decide_chain_modes(&mut infer_ctx, hir);

    // A failed `|>` reports one fix-it instead of its call's errors.
    pipe::reword_pipe_errors(&mut infer_ctx, hir);

    // Detect circular opaque returns: if the concrete type behind `some P`
    // is itself another opaque, the body never grounded to a real type.
    // Otherwise, a plain `some P` (no `and not Copyable`) promises callers
    // a duplicable value — reject a move-only concrete type behind it.
    // (Cloneable underliers are fine: uses duplicate, MIR clone-elaborates.)
    let opaque_check = infer_ctx.opaque_return.as_ref().map(|info| {
        let resolved = infer_ctx.resolve(info.concrete_tv);
        let is_circular = matches!(
            &infer_ctx.types[resolved.0 as usize],
            ty::TySlot::Resolved(ty::TyKind::Opaque { .. })
        );
        (
            info.concrete_tv,
            info.not_copyable,
            info.span.clone(),
            is_circular,
        )
    });
    if let Some((concrete_tv, not_copyable, span, is_circular)) = opaque_check {
        if is_circular {
            // report_error keeps errors/error_details parallel (a bare
            // errors.push would drop the detail in the analyze zip).
            infer_ctx.report_error(error::InferError::CircularOpaqueReturn { span });
        } else if !not_copyable
            && solver::solver_copy_class(&infer_ctx, concrete_tv, 0)
                == kestrel_copy_fold::CopySemantics::NotCopyable
        {
            infer_ctx.report_error(error::InferError::OpaqueUnderlierNotCopyable {
                concrete: concrete_tv,
                span,
            });
        }
    }

    // Build output
    result::build_result(&infer_ctx)
}

/// Create TyVars for function parameters based on the Callable component.
fn create_param_types(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    entity: Entity,
) -> Vec<ty::TyVar> {
    let Some(callable) = query_ctx.get::<Callable>(entity) else {
        return Vec::new();
    };

    let mut param_tvs = Vec::new();

    if callable.receiver.is_some() {
        // Setters are children of Field/Subscript: skip one more hop to the
        // actual enclosing type (Struct/Enum/Extension/Protocol/Module).
        let self_tv = match accessor_enclosing_container(query_ctx, entity) {
            Some(parent) => create_self_type(ctx, query_ctx, parent),
            None => ctx.fresh(),
        };
        param_tvs.push(self_tv);
    }

    // Create TyVars for each declared parameter via lowered types
    let lowered = query_ctx.query(LowerCallableTypes {
        entity,
        root: ctx.root,
    });
    if let Some(hir_tys) = &lowered {
        for t in hir_tys {
            let tv = match t {
                Some(hir_ty) => generate::lower_hir_ty(ctx, hir_ty),
                None => ctx.fresh(),
            };
            param_tvs.push(tv);
        }
    }

    // Emit the method's own where clause constraints (e.g., `where I: Iterable, V = Array[E]`).
    // Container (extension / struct / enum) where clauses are handled by
    // emit_container_where_clauses above; this handles where clauses declared
    // on the method/init itself.
    emit_method_where_clauses(ctx, query_ctx, entity);

    param_tvs
}

/// The type of `self` inside `container`, with the container's where clauses
/// emitted: the type itself with its own params as args, or an extension's
/// target type.
fn create_self_type(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    container: Entity,
) -> ty::TyVar {
    let kind = query_ctx.get::<NodeKind>(container);
    if kind == Some(&NodeKind::Extension) {
        return create_extension_self_type(ctx, query_ctx, container);
    }
    let fresh_args = fresh_type_args(ctx, query_ctx, container);
    let self_tv = ctx.named(container, fresh_args.clone());
    // Methods defined directly inside a struct/enum body must see the
    // container's where clauses (`struct ChainIterator[A,B] ... where
    // B.Item = A.Item`) exactly as extension methods see the extension's.
    // Without this the equality is invisible in `next()` and
    // `self.second.next(): B.Item` fails to unify with the `A.Item` return
    // type (adapters.ks).
    if matches!(kind, Some(NodeKind::Struct | NodeKind::Enum)) {
        emit_container_where_clauses(ctx, query_ctx, container, container, &fresh_args, self_tv);
    }
    self_tv
}

/// Build the `self` TyVar for a method declared inside an `extend` block:
/// resolve the extension target, bind its type params (explicit args where
/// given, Param TyVars elsewhere), and emit the extension's where clauses.
fn create_extension_self_type(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    parent: Entity,
) -> ty::TyVar {
    // Resolve extension target to the actual type
    let Some(target) = query_ctx.query(kestrel_name_res::ExtensionTargetEntity {
        extension: parent,
        root: ctx.root,
    }) else {
        return ctx.fresh();
    };

    // Get explicit type args from the extension target (e.g., [lang.i64] in extend Box[lang.i64])
    let ext_type_args = query_ctx.query(LowerExtensionTargetTypeArgs {
        extension: parent,
        root: ctx.root,
    });

    // Build args: use concrete type args where provided, fresh TyVars elsewhere
    let type_params: Vec<Entity> = query_ctx
        .get::<TypeParams>(target)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();

    let args: Vec<ty::TyVar> = match &ext_type_args {
        // Extension has explicit type args — use them
        Some(hir_args) if !hir_args.is_empty() => type_params
            .iter()
            .enumerate()
            .map(|(i, &param_entity)| match hir_args.get(i) {
                Some(hir_ty) => generate::lower_hir_ty(ctx, hir_ty),
                None => ctx.param(param_entity),
            })
            .collect(),
        _ => fresh_type_args(ctx, query_ctx, target),
    };

    // For protocol extensions, `self` is the abstract Self
    // of the protocol — not the protocol entity itself. Use
    // `SelfType(P)` so it round-trips through inference output
    // as `ResolvedTy::SelfType` → `MirTy::SelfType` and gets
    // substituted per-concrete-receiver at monomorphization.
    // Other kinds (Struct/Enum) emit the concrete target.
    let target_kind = query_ctx.get::<NodeKind>(target).cloned();
    let self_tv = if matches!(target_kind, Some(NodeKind::Protocol)) {
        ctx.self_type_ty(target)
    } else if let Some(kind) = resolve::structural_ty_kind(query_ctx, target, &args) {
        // Structural-target extension (`extend &T`, `extend (X, Y)`): self IS
        // the ref / tuple — never the synthetic entity. `TyKind::Ref` keeps
        // the transparent-place receiver peel working (so `self.method()`
        // dispatches on the POINTEE), and a tuple keeps `self.0`.
        ctx.resolved(kind)
    } else {
        ctx.named(target, args.clone())
    };

    // Emit extension where clause constraints so the solver
    // knows about bounds like Item: Addable, Item.Output = Item
    emit_container_where_clauses(ctx, query_ctx, parent, target, &args, self_tv);

    self_tv
}

/// Emit where clause constraints for the method entity's own type parameters.
/// Handles bounds (`I: Iterable`), associated type equalities (`I.Item = E`),
/// and direct type param equalities (`V = Array[E]`).
fn emit_method_where_clauses(ctx: &mut InferCtx<'_>, query_ctx: &QueryContext<'_>, entity: Entity) {
    let mut clauses = query_ctx.query(crate::where_clauses::WhereClausesOf {
        entity,
        root: ctx.root,
    });
    // Setters inherit the subscript/field parent's where clauses (e.g.
    // `where I: SeqIndex[T]` on the subscript). The accessor owner is
    // the direct parent (Subscript/Field); EnclosingContainer skips
    // one further to the type container — we need the intermediate one.
    if query_ctx.get::<EnclosingContainer>(entity).is_some()
        && let Some(accessor_owner) = query_ctx.parent_of(entity)
    {
        let owner_clauses = query_ctx.query(crate::where_clauses::WhereClausesOf {
            entity: accessor_owner,
            root: ctx.root,
        });
        clauses.extend(owner_clauses);
    }
    if clauses.is_empty() {
        return;
    }

    // Build entity → TyVar mapping for type params already created (by lower_hir_ty).
    // Method type params get Param TyVars; struct type params get Param TyVars from fresh_type_args.
    // We need to find the existing TyVars for each type param entity.
    let type_params: Vec<Entity> = query_ctx
        .get::<kestrel_ast_builder::TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();

    // Also include the parent struct's type params (for where clauses like `V = Array[E]`)
    let parent_type_params: Vec<Entity> = query_ctx
        .parent_of(entity)
        .and_then(|p| query_ctx.get::<kestrel_ast_builder::TypeParams>(p))
        .map(|tp| tp.0.clone())
        .unwrap_or_default();

    let span = Span::synthetic(0);

    // NOTE: the solver does not re-order constraints, so each helper must emit
    // in clause iteration order — exactly as the inline match arms did.
    for clause in clauses {
        match clause {
            // `T: not P` emits nothing here: negative bounds gate member
            // applicability (the kernel) and copy semantics, not body solving.
            resolve::WhereClause::NotBound { .. } => {},
            // The one real consumer of a projection subject: dispatch on the
            // subject's shape rather than on a sibling clause variant.
            resolve::WhereClause::Bound {
                subject,
                protocol,
                protocol_type_args,
            } => match &subject {
                resolve::WhereSubject::Param(param) => emit_method_bound_constraint(
                    ctx,
                    query_ctx,
                    *param,
                    protocol,
                    &protocol_type_args,
                    &type_params,
                    &parent_type_params,
                    &span,
                ),
                resolve::WhereSubject::Projection { assoc, .. } => {
                    emit_method_projection_bound_constraint(
                        ctx,
                        &subject,
                        *assoc,
                        protocol,
                        &protocol_type_args,
                        &type_params,
                        &parent_type_params,
                        &span,
                    )
                },
                // `where Self: P` on a *method's own* clause list. `Self` in a
                // method being set up for body inference is the abstract
                // conformer; there is no TyVar here that denotes it (the
                // receiver's `self_tv` belongs to the container path, below in
                // `emit_container_where_clauses`). Nothing to emit — permit.
                // Body-side member lookup through such a clause is served by
                // `resolve::collect_extension_where_clause_protocols`, not here.
                resolve::WhereSubject::SelfType => {},
            },
            resolve::WhereClause::Equality { subject, rhs } => match subject.equality_lhs() {
                Some(resolve::EqualityLhs::Assoc { root, assoc }) => {
                    emit_method_type_equality_constraint(
                        ctx,
                        root,
                        assoc,
                        &rhs,
                        &type_params,
                        &parent_type_params,
                        &span,
                    )
                },
                Some(resolve::EqualityLhs::Direct(param)) => {
                    emit_method_direct_equality_constraint(
                        ctx,
                        query_ctx,
                        param,
                        &rhs,
                        &type_params,
                        &parent_type_params,
                    );
                },
                None => {},
            },
        }
    }
}

/// Build the type-param-entity → Param-TyVar substitution map shared by all
/// method where-clause kinds (method's own params plus the parent type's).
fn method_where_clause_subs(
    ctx: &mut InferCtx<'_>,
    type_params: &[Entity],
    parent_type_params: &[Entity],
) -> Vec<(Entity, ty::TyVar)> {
    type_params
        .iter()
        .chain(parent_type_params.iter())
        .map(|&tp| (tp, ctx.param(tp)))
        .collect()
}

/// Emit a `param: Protocol[...]` bound clause: Conforms constraint plus cached
/// witness args for protocols with explicit type args.
#[allow(clippy::too_many_arguments)]
fn emit_method_bound_constraint(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    param: Entity,
    protocol: Entity,
    protocol_type_args: &[kestrel_hir::ty::HirTy],
    type_params: &[Entity],
    parent_type_params: &[Entity],
    span: &Span,
) {
    // Skip the implicit (and explicit) `Copyable` / `Cloneable`
    // bound — a call-site obligation, not a body-inference fact.
    // `Pointer[T].read()` is declared `where T: Copyable` over the
    // type's `T: not Copyable` param; emitting `Conforms(T,
    // Copyable)` here makes the abstract param fail conformance and
    // poisons the body. See the matching skip in
    // `emit_container_where_clauses`.
    if solver::copyable_builtin_kind(ctx, protocol).is_some() {
        return;
    }
    // Find or create a TyVar for this param
    let tv = ctx.param(param);
    // Cache protocol args for solve_associated to use when projecting
    // through `extend ConcreteType: Proto[FreeParams]` bindings.
    let subs = method_where_clause_subs(ctx, type_params, parent_type_params);
    let arg_tvs: Vec<ty::TyVar> = protocol_type_args
        .iter()
        .map(|hir_ty| generate::lower_hir_ty_with_subs(ctx, hir_ty, &subs))
        .collect();
    ctx.bound_typearg(tv, protocol, arg_tvs, span.clone());
    emit_protocol_self_equalities(ctx, query_ctx, protocol, tv, span);
}

/// Carry a bound protocol's own `where Self.P.Assoc = X` clauses, and those
/// of every protocol it refines, onto the conformer: `T: Numeric` then knows
/// `T.Addable.Output = T`, so `a + b` has type `T` in the body.
fn emit_protocol_self_equalities(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    protocol: Entity,
    subject_tv: ty::TyVar,
    span: &Span,
) {
    for proto in kestrel_name_res::expand_protocol_closure(query_ctx, ctx.root, [protocol]) {
        let clauses = query_ctx.query(crate::where_clauses::WhereClausesOf {
            entity: proto,
            root: ctx.root,
        });
        for clause in clauses {
            let resolve::WhereClause::Equality {
                subject: resolve::WhereSubject::Projection { base, assoc },
                rhs,
            } = clause
            else {
                continue;
            };
            if !matches!(*base, resolve::WhereSubject::SelfType) {
                continue;
            }
            let assoc_result = ctx.fresh();
            ctx.associated_entity(subject_tv, assoc, assoc_result, span.clone());
            // The clause's `Self` is this protocol's; bind it to the conformer.
            let rhs_tv = generate::lower_hir_ty_with_subs(ctx, &rhs, &[(proto, subject_tv)]);
            ctx.push_assoc_sub(Some(subject_tv), assoc, rhs_tv);
            ctx.equal(assoc_result, rhs_tv, span.clone());
        }
    }
}

/// Emit a `T.Assoc: Protocol` bound: constrain the PROJECTION
/// `AssocProjection{base: T, Assoc}` to conform, and register it in
/// `where_clause_assoc_subs` so the body's own `T.Assoc` uses (`x.produce()`
/// resolving to `T.Item`) reuse the same projection TyVar. Registering the bare
/// `Assoc` param instead (the pre-fix collapse) made those uses resolve to a
/// baseless `Param(Assoc)` that leaked past monomorphization (#184).
#[allow(clippy::too_many_arguments)]
fn emit_method_projection_bound_constraint(
    ctx: &mut InferCtx<'_>,
    subject: &resolve::WhereSubject,
    assoc: Entity,
    protocol: Entity,
    protocol_type_args: &[kestrel_hir::ty::HirTy],
    type_params: &[Entity],
    parent_type_params: &[Entity],
    span: &Span,
) {
    // `SubjectRoot::Mint` reproduces the old `ctx.param(base)` exactly, and
    // recurses for depth > 1 subjects (which `WhereClausesOf` does not build
    // yet — see `where_clauses::resolve_projection_subject`).
    // `Opaque`: this is declaration scope. The base is a type parameter of the
    // method being set up, so the projection must survive as `T.Assoc` for the
    // body's own uses to reuse it via `push_assoc_sub` below.
    let Some((base_tv, proj_tv)) = generate::lower_subject_with_base(
        ctx,
        subject,
        generate::SubjectRoot::Mint,
        generate::ProjectionPolicy::Opaque,
    ) else {
        return;
    };
    // The body's `T.Assoc` projections reuse this TyVar (preserving the base).
    ctx.push_assoc_sub(base_tv, assoc, proj_tv);

    let subs = method_where_clause_subs(ctx, type_params, parent_type_params);
    let arg_tvs: Vec<ty::TyVar> = protocol_type_args
        .iter()
        .map(|hir_ty| generate::lower_hir_ty_with_subs(ctx, hir_ty, &subs))
        .collect();
    ctx.bound_typearg(proj_tv, protocol, arg_tvs, span.clone());
}

/// Emit a `param.Assoc = RHS` clause: Associated projection constraint plus an
/// equality binding it to the lowered RHS.
fn emit_method_type_equality_constraint(
    ctx: &mut InferCtx<'_>,
    param: Entity,
    assoc: Entity,
    rhs: &kestrel_hir::ty::HirTy,
    type_params: &[Entity],
    parent_type_params: &[Entity],
    span: &Span,
) {
    let subject_tv = ctx.param(param);
    let assoc_result = ctx.fresh();
    ctx.associated_entity(subject_tv, assoc, assoc_result, span.clone());

    let subs = method_where_clause_subs(ctx, type_params, parent_type_params);
    let rhs_tv = generate::lower_hir_ty_with_subs(ctx, rhs, &subs);
    // Register the assumption before anything can consult it: the equality
    // below is decided on the spot (bidi P5), and the `Associated` lookup
    // must then find `I.Item = T` in Γ. Memo key = the clause's own entity
    // (G29), never a by-name re-lookup.
    ctx.push_assoc_sub(Some(subject_tv), assoc, rhs_tv);
    ctx.equal(assoc_result, rhs_tv, span.clone());
}

/// Emit a `param = RHS` clause: redirect the param's TyVar slot straight to
/// the lowered RHS (no solver constraint needed).
fn emit_method_direct_equality_constraint(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    param: Entity,
    rhs: &kestrel_hir::ty::HirTy,
    type_params: &[Entity],
    parent_type_params: &[Entity],
) {
    let param_tv = ctx.param(param);
    let subs = method_where_clause_subs(ctx, type_params, parent_type_params);
    let rhs_tv = generate::lower_hir_ty_with_subs(ctx, rhs, &subs);
    // Redirect the param to the RHS type
    ctx.types[param_tv.0 as usize] = ty::TySlot::Redirect(rhs_tv);
    // For TypeAlias entities (associated types like Item), also register
    // in where_clause_assoc_subs so lower_hir_ty_sub can find it.
    // Baseless by construction: `where Item = X` on a TypeAlias entity names
    // no receiver — the one legitimate `None` base in the table (G17 P3).
    if query_ctx.get::<kestrel_ast_builder::NodeKind>(param)
        == Some(&kestrel_ast_builder::NodeKind::TypeAlias)
    {
        ctx.push_assoc_sub(None, param, rhs_tv);
    }
}

/// Create return type TyVar from the TypeAnnotation component.
///
/// When the return annotation is `HirTy::Opaque` (i.e. `some P`), this
/// implements the **internal view**: a fresh TyVar constrained by `Conforms`
/// to each bound protocol. The body's return expressions unify with this
/// TyVar normally. Callers (external view) see `TyKind::Opaque` instead,
/// constructed in `lower_hir_ty_sub`.
fn create_return_type(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    entity: Entity,
) -> ty::TyVar {
    let hir_ty = query_ctx.query(LowerTypeAnnotation {
        entity,
        root: ctx.root,
    });

    ctx.return_ty_span = hir_ty.as_ref().map(generate::hir_ty_span);
    match hir_ty {
        Some(ref hir) if contains_hir_opaque(hir) => create_return_type_with_opaque(ctx, hir),
        Some(hir_ty) => generate::lower_hir_ty(ctx, &hir_ty),
        None => ctx.fresh(),
    }
}

/// Check if a HirTy contains `Opaque` at any depth.
fn contains_hir_opaque(ty: &kestrel_hir::ty::HirTy) -> bool {
    use kestrel_hir::ty::HirTy;
    match ty {
        HirTy::Opaque { .. } => true,
        HirTy::Struct { args, .. } | HirTy::Enum { args, .. } | HirTy::Protocol { args, .. } => {
            args.iter().any(contains_hir_opaque)
        },
        HirTy::Alias { expanded, .. } => contains_hir_opaque(expanded),
        HirTy::Tuple(elems, _) => elems.iter().any(contains_hir_opaque),
        HirTy::Function { params, ret, .. } => {
            params.iter().any(contains_hir_opaque) || contains_hir_opaque(ret)
        },
        HirTy::AssocProjection { base, .. } => contains_hir_opaque(base),
        _ => false,
    }
}

/// Lower a return type containing opaque positions. Replaces each `HirTy::Opaque`
/// with a fresh TyVar + Conforms constraints (internal view), and records
/// the opaque info for the outermost opaque found.
fn create_return_type_with_opaque(
    ctx: &mut InferCtx<'_>,
    hir_ty: &kestrel_hir::ty::HirTy,
) -> ty::TyVar {
    use kestrel_hir::ty::HirTy;
    match hir_ty {
        HirTy::Opaque {
            bounds,
            not_copyable,
            span,
        } => {
            let concrete_ret = ctx.fresh();

            let mut opaque_bounds = Vec::new();
            let mut callable = None;
            for bound in bounds {
                let bound_tv = generate::lower_hir_ty(ctx, bound);
                let Some(((proto, args), pins)) = solver::lower::opaque_bound(ctx, bound_tv) else {
                    continue;
                };
                if let kestrel_hir::ty::HirTy::Function { kind, .. } = bound {
                    let pinned = |tag| {
                        let assoc = ctx.resolver.builtin(tag)?;
                        pins.iter().find(|(a, _)| *a == assoc).map(|(_, t)| *t)
                    };
                    callable = Some(ctx::ClosureDestination {
                        tier: *kind,
                        owned: true,
                        args: pinned(kestrel_hir::Builtin::CallableArgs),
                        result: pinned(kestrel_hir::Builtin::CallableResult),
                    });
                }
                ctx.conforms_typearg(concrete_ret, proto, span.clone());
                // Inside the body the concrete type must agree with what the
                // annotation pins (`Args`, `Result` of a function bound).
                for (assoc, pinned) in pins {
                    let projected = ctx.project_associated(concrete_ret, assoc, span.clone());
                    ctx.equal(projected, pinned, span.clone());
                }
                opaque_bounds.push((proto, args));
            }

            ctx.opaque_return = Some(ctx::OpaqueReturnInfo {
                concrete_tv: concrete_ret,
                bounds: opaque_bounds,
                not_copyable: *not_copyable,
                span: span.clone(),
                callable,
            });

            concrete_ret
        },
        HirTy::Struct { entity, args, .. } => {
            let arg_tvs: Vec<ty::TyVar> = args
                .iter()
                .map(|a| create_return_type_with_opaque(ctx, a))
                .collect();
            ctx.struct_ty(*entity, arg_tvs)
        },
        HirTy::Enum { entity, args, .. } => {
            let arg_tvs: Vec<ty::TyVar> = args
                .iter()
                .map(|a| create_return_type_with_opaque(ctx, a))
                .collect();
            ctx.enum_ty(*entity, arg_tvs)
        },
        HirTy::Tuple(elems, _) => {
            let tvs: Vec<ty::TyVar> = elems
                .iter()
                .map(|e| create_return_type_with_opaque(ctx, e))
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
            let param_tvs: Vec<ty::TyVar> = params
                .iter()
                .map(|p| create_return_type_with_opaque(ctx, p))
                .collect();
            let ret_tv = create_return_type_with_opaque(ctx, ret);
            ctx.function_conv(*kind, param_tvs, param_conventions.clone(), ret_tv)
        },
        _ => generate::lower_hir_ty(ctx, hir_ty),
    }
}

/// Create Param TyVars for the struct's type parameters in method body setup.
/// Params are concrete, enabling protocol-based member resolution for generic code
/// (e.g., V.add() resolves via V: Addable).
fn fresh_type_args(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    entity: Entity,
) -> Vec<ty::TyVar> {
    query_ctx
        .get::<kestrel_ast_builder::TypeParams>(entity)
        .map(|tp| tp.0.iter().map(|&param| ctx.param(param)).collect())
        .unwrap_or_default()
}

/// Emit a type container's where-clause constraints for a method body being
/// inferred. The container is either an `extend` block or the struct/enum that
/// directly owns the method — both need their bounds and associated-type
/// equalities visible inside their methods.
///
/// Examples: `extend Iterator where Item: Addable, Item.Output = Item`, or
/// `struct ChainIterator[A,B] ... where B.Item = A.Item`. Without these
/// constraints the solver treats `A.Item` and `B.Item` as unrelated TyVars and
/// rejects the method body. `where_entity` is queried for the clauses;
/// `target` supplies the type params bound by `fresh_args` (for a struct method
/// the two coincide).
fn emit_container_where_clauses(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    where_entity: Entity,
    target: Entity,
    fresh_args: &[ty::TyVar],
    self_tv: ty::TyVar,
) {
    // Build type param entity → TyVar map for the target type's params
    let target_type_params: Vec<Entity> = query_ctx
        .get::<kestrel_ast_builder::TypeParams>(target)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();

    // Cache for associated type TyVars so we reuse the same TyVar
    // if the same associated type appears in multiple constraints
    let mut assoc_type_tvs: HashMap<Entity, ty::TyVar> = HashMap::default();

    let clauses = query_ctx.query(crate::where_clauses::WhereClausesOf {
        entity: where_entity,
        root: ctx.root,
    });
    for clause in clauses {
        match clause {
            // `T: not P` emits nothing here: negative bounds gate member
            // applicability (the kernel) and copy semantics, not body solving.
            resolve::WhereClause::NotBound { .. } => {},
            resolve::WhereClause::Bound {
                subject,
                protocol,
                protocol_type_args,
            } => {
                // Which entity this container clause is *about*, from the
                // body's vantage — where `self_tv` is the receiver.
                //
                // * `T: P` — the container's own type param.
                // * `Self.Assoc: P` — `get_or_create_subject_tv` turns an
                //   alias entity into `associated(self_tv, "Assoc")`, which is
                //   precisely `Self.Assoc`. Pre-C9 the subject arrived already
                //   collapsed to `Param(Assoc)` and took this path by accident;
                //   naming the shape keeps body inference identical now that
                //   the root survives.
                // * `T.Assoc: P` — skipped. Handled at body setup via the
                //   member path; no extra emission here yet (#185 follow-up).
                //   TODO(G17 C5): this skip is a live bug — this is the only
                //   emitter for container-level clauses.
                // * `Self: P` — skipped. `self_tv` is the abstract conformer
                //   inside a protocol extension, and conforming it would reject
                //   bodies that are correct for every real conformer. Pre-C9
                //   this arrived as `Param(<protocol entity>)`, which
                //   `get_or_create_subject_tv` could not map either: it minted
                //   a *fresh* TyVar and emitted an unsatisfiable
                //   `Conforms(fresh, P)` that surfaced as a spanless `E100`.
                //   Skipping is both correct and strictly quieter.
                let subject_entity = match &subject {
                    resolve::WhereSubject::Param(p) => Some(*p),
                    resolve::WhereSubject::Projection { base, assoc }
                        if matches!(**base, resolve::WhereSubject::SelfType) =>
                    {
                        Some(*assoc)
                    },
                    _ => None,
                };
                let Some(param) = subject_entity else {
                    continue;
                };
                // Skip the implicit `T: Copyable` / `Cloneable` bound that
                // `WhereClausesOf` injects for every generic param. Those are
                // call-site obligations, not body-inference facts — emitting
                // `Conforms(T, Copyable)` here is never needed to resolve types
                // and wrongly rejects abstract non-Copyable params (e.g.
                // `Pointer[T].read`/`pointee`/`deepClone`). Extensions never
                // reach this (injection skips them), so this only narrows the
                // struct/enum container path.
                if solver::copyable_builtin_kind(ctx, protocol).is_some() {
                    continue;
                }
                let span = Span::synthetic(0);
                let subject_tv = get_or_create_subject_tv(
                    ctx,
                    &target_type_params,
                    fresh_args,
                    &mut assoc_type_tvs,
                    param,
                    self_tv,
                    query_ctx,
                );

                // Cache protocol args so solve_associated can substitute
                // extension free TypeParams when projecting through the witness.
                let mut subs: Vec<(Entity, ty::TyVar)> = target_type_params
                    .iter()
                    .zip(fresh_args.iter())
                    .map(|(&tp, &tv)| (tp, tv))
                    .collect();
                for &tp in target_type_params.iter() {
                    if !subs.iter().any(|(e, _)| *e == tp) {
                        subs.push((tp, ctx.param(tp)));
                    }
                }
                let arg_tvs: Vec<ty::TyVar> = protocol_type_args
                    .iter()
                    .map(|hir_ty| generate::lower_hir_ty_with_subs(ctx, hir_ty, &subs))
                    .collect();
                ctx.bound_typearg(subject_tv, protocol, arg_tvs, span.clone());
                emit_protocol_self_equalities(ctx, query_ctx, protocol, subject_tv, &span);

                // Propagate where clauses from the protocol's associated types.
                // E.g., `type Iter: Iterator where Iter.Item = Item` on Iterable
                // needs to emit `Associated(T.Iter, "Item", fresh) + Equal(fresh, T.Item)`.
                emit_protocol_assoc_type_where_clauses(
                    ctx,
                    query_ctx,
                    protocol,
                    subject_tv,
                    &target_type_params,
                    fresh_args,
                    &mut assoc_type_tvs,
                    self_tv,
                    &span,
                );
            },
            resolve::WhereClause::Equality { subject, rhs } => match subject.equality_lhs() {
                Some(resolve::EqualityLhs::Assoc { root: param, assoc }) => {
                    let span = Span::synthetic(0);
                    let subject_tv = get_or_create_subject_tv(
                        ctx,
                        &target_type_params,
                        fresh_args,
                        &mut assoc_type_tvs,
                        param,
                        self_tv,
                        query_ctx,
                    );
                    let assoc_result = ctx.fresh();
                    ctx.associated_entity(subject_tv, assoc, assoc_result, span.clone());

                    // Build subs so RHS references to type params and associated types
                    // resolve to the same TyVars used in constraints (not raw Named entities)
                    let mut rhs_subs: Vec<(Entity, ty::TyVar)> = target_type_params
                        .iter()
                        .zip(fresh_args.iter())
                        .map(|(&e, &tv)| (e, tv))
                        .collect();
                    for (&e, &tv) in &assoc_type_tvs {
                        rhs_subs.push((e, tv));
                    }
                    let rhs_tv = generate::lower_hir_ty_with_subs(ctx, &rhs, &rhs_subs);
                    ctx.equal(assoc_result, rhs_tv, span);

                    // Register the clause's own associated type → rhs_tv so the
                    // solver substitutes it in protocol member signatures
                    // (e.g., Output → Item). Keyed by entity (G29): a by-name
                    // re-lookup reached `Equal.Output` for `Set.sum`'s
                    // `T.Output = T`, which means `Addable.Output`.
                    ctx.push_assoc_sub(Some(subject_tv), assoc, rhs_tv);
                },
                Some(resolve::EqualityLhs::Direct(param)) => {
                    // `V = Array[E]`, or `Item = Int64` on an associated type.
                    let is_param = target_type_params.contains(&param);
                    if !is_param && query_ctx.get::<NodeKind>(param) != Some(&NodeKind::TypeAlias) {
                        continue;
                    }
                    let subject_tv = get_or_create_subject_tv(
                        ctx,
                        &target_type_params,
                        fresh_args,
                        &mut assoc_type_tvs,
                        param,
                        self_tv,
                        query_ctx,
                    );
                    // Build subs so RHS type param references resolve correctly
                    let mut rhs_subs: Vec<(Entity, ty::TyVar)> = target_type_params
                        .iter()
                        .zip(fresh_args.iter())
                        .map(|(&e, &tv)| (e, tv))
                        .collect();
                    for (&e, &tv) in &assoc_type_tvs {
                        rhs_subs.push((e, tv));
                    }
                    let rhs_tv = generate::lower_hir_ty_with_subs(ctx, &rhs, &rhs_subs);
                    if is_param {
                        // Overwrite the Param slot → the param IS the RHS type in this scope
                        ctx.types[subject_tv.0 as usize] = ty::TySlot::Redirect(rhs_tv);
                        continue;
                    }
                    // `Self.Item` is the RHS type in this scope. Recorded for
                    // the receiver, and baseless for a bare `Item` in a
                    // signature, before the equality is decided.
                    let written = ctx.param(param);
                    ctx.types[written.0 as usize] = ty::TySlot::Redirect(rhs_tv);
                    ctx.push_assoc_sub(Some(self_tv), param, rhs_tv);
                    ctx.push_assoc_sub(None, param, rhs_tv);
                    ctx.equal(subject_tv, rhs_tv, Span::synthetic(0));
                },
                None => {},
            },
        }
    }
}

/// Propagate where clauses from a protocol's associated type declarations.
///
/// When `T: Iterable` and `Iterable` has `type Iter: Iterator where Iter.Item = Item`,
/// this emits constraints connecting `T.Iter.Item` to `T.Item` through the TypeAlias
/// where clause. Without this, `T.Iter.Item` and `T.Item` would be unrelated TyVars.
fn emit_protocol_assoc_type_where_clauses(
    ctx: &mut InferCtx<'_>,
    query_ctx: &QueryContext<'_>,
    protocol: Entity,
    subject_tv: ty::TyVar,
    target_type_params: &[Entity],
    fresh_args: &[ty::TyVar],
    assoc_type_tvs: &mut HashMap<Entity, ty::TyVar>,
    _self_tv: ty::TyVar,
    span: &Span,
) {
    // A where clause on one associated type can reference a *sibling* in its
    // RHS — `Iterable` declares `type TargetIterator: Iterator where
    // TargetIterator.Item = Item`, where the bare `Item` is `Self.Item`.
    // Without a substitution, that `Item` lowers to a raw `Param` for the
    // associated-type entity, leaving the body's `T.Item` unrelated to the
    // equality (the `expected T.Item got T.TargetIterator.Item` mismatch in
    // array.ks `flatten`). So when — and only when — the protocol has any
    // associated type carrying a where clause, pre-register `subject.<assoc>`
    // for *all* of its associated types: the RHS references resolve, and
    // registering each in `where_clause_assoc_subs` lets the body's own
    // `T.<assoc>` projections reuse the same TyVar. Protocols whose associated
    // types are unconstrained (e.g. `Iterator`'s bare `Item`) skip this
    // entirely — pre-registering there would over-unify `Item` across
    // independent uses and break `sum`/`product`/etc.
    let has_assoc_where_clause = query_ctx.children_of(protocol).iter().any(|&child| {
        query_ctx.get::<kestrel_ast_builder::NodeKind>(child)
            == Some(&kestrel_ast_builder::NodeKind::TypeAlias)
            && !query_ctx
                .query(crate::where_clauses::WhereClausesOf {
                    entity: child,
                    root: ctx.root,
                })
                .is_empty()
    });
    if has_assoc_where_clause {
        for &child in query_ctx.children_of(protocol) {
            if query_ctx.get::<kestrel_ast_builder::NodeKind>(child)
                != Some(&kestrel_ast_builder::NodeKind::TypeAlias)
            {
                continue;
            }
            assoc_type_tvs.entry(child).or_insert_with(|| {
                let tv = ctx.fresh();
                ctx.associated_entity(subject_tv, child, tv, span.clone());
                ctx.push_assoc_sub(Some(subject_tv), child, tv);
                tv
            });
        }
    }

    // Walk the protocol's children looking for TypeAlias entities with where clauses
    for &child in query_ctx.children_of(protocol) {
        if query_ctx.get::<kestrel_ast_builder::NodeKind>(child)
            != Some(&kestrel_ast_builder::NodeKind::TypeAlias)
        {
            continue;
        }

        // Read where clauses attached to `child`. Resolution uses child's own
        // scope (scope walks child → protocol), so siblings like `Item` are
        // reachable without a separate context parameter.
        let _ = protocol; // retained by outer scope; not used for resolution
        let clauses = query_ctx.query(crate::where_clauses::WhereClausesOf {
            entity: child,
            root: ctx.root,
        });
        if clauses.is_empty() {
            continue;
        }

        // Get the TyVar for this associated type (e.g., T.Iter)
        let alias_tv = *assoc_type_tvs.entry(child).or_insert_with(|| {
            let tv = ctx.fresh();
            ctx.associated_entity(subject_tv, child, tv, span.clone());
            ctx.push_assoc_sub(Some(subject_tv), child, tv);
            tv
        });

        // Emit the TypeAlias's own where clauses
        for clause in clauses {
            match clause {
                // `T: not P` emits nothing here: negative bounds gate member
                // applicability (the kernel) and copy semantics, not body solving.
                resolve::WhereClause::NotBound { .. } => {},
                resolve::WhereClause::Bound {
                    subject,
                    protocol: bound_proto,
                    protocol_type_args,
                } => {
                    // Projection subjects on a protocol's associated-type
                    // clauses are not emitted here. TODO(G17 stage 3a): inert
                    // feature, but the skip must stay explicit.
                    if subject.as_param().is_none() {
                        continue;
                    }
                    let subs: Vec<(Entity, ty::TyVar)> = target_type_params
                        .iter()
                        .zip(fresh_args.iter())
                        .map(|(&tp, &tv)| (tp, tv))
                        .collect();
                    let arg_tvs: Vec<ty::TyVar> = protocol_type_args
                        .iter()
                        .map(|hir_ty| generate::lower_hir_ty_with_subs(ctx, hir_ty, &subs))
                        .collect();
                    ctx.bound_typearg(alias_tv, bound_proto, arg_tvs, span.clone());
                },
                // The clause is about this alias (`TargetIterator.Item = …`); the
                // root is not re-read, as before the fold.
                resolve::WhereClause::Equality { subject, rhs } => {
                    let Some(resolve::EqualityLhs::Assoc { assoc, .. }) = subject.equality_lhs()
                    else {
                        continue;
                    };
                    let fresh = ctx.fresh();
                    ctx.associated_entity(alias_tv, assoc, fresh, span.clone());

                    // Build subs so RHS references resolve correctly
                    let mut rhs_subs: Vec<(Entity, ty::TyVar)> = target_type_params
                        .iter()
                        .zip(fresh_args.iter())
                        .map(|(&e, &tv)| (e, tv))
                        .collect();
                    for (&e, &tv) in assoc_type_tvs.iter() {
                        rhs_subs.push((e, tv));
                    }
                    // The RHS is written inside the protocol, so a bare `Item`
                    // arrives as `Self.Item` (`AssocProjection { SelfType(P) }`).
                    // Here `Self` is the conformer `subject_tv`; without this it
                    // lowers to the literal protocol `Self` and the equality is
                    // about the wrong receiver (G25 step 1).
                    rhs_subs.push((protocol, subject_tv));
                    let rhs_tv = generate::lower_hir_ty_with_subs(ctx, &rhs, &rhs_subs);
                    ctx.equal(fresh, rhs_tv, span.clone());

                    // Register so solve_associated can reuse. Base is the alias
                    // itself: this is `TargetIterator.Item`, not `Self.Item`
                    // (G17 P7 — the Iterable/Iterator bridge).
                    ctx.push_assoc_sub(Some(alias_tv), assoc, rhs_tv);
                },
            }
        }
    }
}

/// Get or create a TyVar for a where clause subject entity.
///
/// If the entity is a type parameter of the target type, return its fresh TyVar.
/// If it's an associated type (TypeAlias), create an `associated` constraint
/// on self_tv and return the result TyVar (cached for reuse).
fn get_or_create_subject_tv(
    ctx: &mut InferCtx<'_>,
    target_type_params: &[Entity],
    fresh_args: &[ty::TyVar],
    assoc_type_tvs: &mut HashMap<Entity, ty::TyVar>,
    param: Entity,
    self_tv: ty::TyVar,
    query_ctx: &QueryContext<'_>,
) -> ty::TyVar {
    // Check if param is a type parameter of the target type
    if let Some(idx) = target_type_params.iter().position(|&p| p == param)
        && idx < fresh_args.len()
    {
        return fresh_args[idx];
    }

    // Check if param is an associated type (TypeAlias) — create via associated constraint
    if query_ctx.get::<NodeKind>(param) == Some(&NodeKind::TypeAlias) {
        if let Some(&cached) = assoc_type_tvs.get(&param) {
            return cached;
        }
        let result_tv = ctx.fresh();
        ctx.associated_entity(self_tv, param, result_tv, Span::synthetic(0));
        assoc_type_tvs.insert(param, result_tv);
        return result_tv;
    }

    // An extension-owned param (a pattern param `X` in `extend Box[W[X]]`,
    // or a free RHS one): in the body it is the abstract param itself — the
    // same `ctx.param` its uses lower to — so the clause bounds THAT.
    if query_ctx.get::<NodeKind>(param) == Some(&NodeKind::TypeParameter) {
        return ctx.param(param);
    }

    // Fallback: create a fresh TyVar
    ctx.fresh()
}

// === RetRefPointerDerived query ===

/// Cached query: does this ref-returning callable fabricate its reference
/// DIRECTLY from `lang.ptr_ref` / `lang.ptr_mut_ref`?
///
/// `PointerDerived` trust originates at the intrinsic, not at any nominal
/// type. A ref-returning call's result normally re-roots at the callee's
/// borrow source (the receiver) — but a callee that is a thin intrinsic
/// wrapper (`Pointer.value` / `.mutatingValue`: every return-position
/// expression is a direct `ptr_ref`/`ptr_mut_ref` call) returns a view whose
/// validity inherits the raw pointer's contract, not the receiver temp's
/// lifetime. Without this, the wrapper's receiver temp re-roots the view as
/// `Local` and `Array.at` hits a false E494. One seam is enough: a wrapper
/// of the wrapper re-roots at its own borrowable arg, which is exactly the
/// verified discipline callers should see.
///
/// Lives in type-infer (not mir-lower, its main consumer) so the analyze
/// crate's dangle lint (E504) can share the same wrapper recognition —
/// hir-lower can't host it because the impl needs `InferBody`.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct RetRefPointerDerived {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for RetRefPointerDerived {
    type Output = bool;

    fn execute(&self, ctx: &QueryContext<'_>) -> bool {
        // A place (`var value: T { ref { ptr_ref(…) } }`) is a wrapper when
        // its read accessor is: that body holds the intrinsic call.
        let entity = place_read_accessor(ctx, self.entity).unwrap_or(self.entity);
        let Some(hir) = ctx.query(LowerBody {
            entity,
            root: self.root,
        }) else {
            return false;
        };
        let Some(typed) = ctx.query(InferBody {
            entity,
            root: self.root,
        }) else {
            return false;
        };

        // Return-position exprs: the body's tail plus every explicit
        // `return v` (a Return inside a nested closure would over-collect,
        // which only makes the answer conservatively false).
        let mut rets: Vec<kestrel_hir::body::HirExprId> = hir.tail_expr.into_iter().collect();
        for (_, expr) in hir.exprs.iter() {
            if let kestrel_hir::body::HirExpr::Return { value: Some(v), .. } = expr {
                rets.push(*v);
            }
        }
        !rets.is_empty()
            && rets
                .iter()
                .all(|&e| is_ptr_ref_intrinsic_call(ctx, &hir, &typed, e))
    }
}

/// The non-mutating `ref` accessor of a place member (field or subscript),
/// or `None` when `member` isn't a place with one.
fn place_read_accessor(ctx: &QueryContext<'_>, member: Entity) -> Option<Entity> {
    use kestrel_ast_builder::{MutatingAccessor, NodeKind};
    if !matches!(
        ctx.get::<NodeKind>(member),
        Some(NodeKind::Field | NodeKind::Subscript)
    ) {
        return None;
    }
    ctx.children_of(member).iter().copied().find(|&c| {
        ctx.get::<NodeKind>(c) == Some(&NodeKind::RefAccessor) && !ctx.has::<MutatingAccessor>(c)
    })
}

fn is_ptr_ref_intrinsic_call(
    ctx: &QueryContext<'_>,
    hir: &kestrel_hir::body::HirBody,
    typed: &TypedBody,
    expr: kestrel_hir::body::HirExprId,
) -> bool {
    use kestrel_ast_builder::{Intrinsic, Name};
    use kestrel_hir::body::HirExpr;

    let HirExpr::Call { callee, .. } = &hir.exprs[expr] else {
        return false;
    };
    // Mirror of body lowering's resolve_callee_entity_from_expr.
    let entity = typed
        .resolutions
        .get(callee)
        .copied()
        .or_else(|| match &hir.exprs[*callee] {
            HirExpr::Def(e, _, _) => Some(*e),
            _ => None,
        });
    let Some(e) = entity else {
        return false;
    };
    if ctx.get::<Intrinsic>(e).is_none() {
        return false;
    }
    matches!(
        ctx.get::<Name>(e).map(|n| n.0.as_str()),
        Some("ptr_ref" | "ptr_mut_ref")
    )
}

/// The accessor an `Indirection` peel lends the pointee through: the `ref` of
/// `Indirection`'s `value` requirement, or (`mutating`) the `mutating ref` of
/// `MutableIndirection`'s. Calls to it dispatch through the wrapper's witness
/// table, so any conformer works: a type's own ref accessors or a stored
/// field.
pub fn indirection_accessor(
    ctx: &QueryContext<'_>,
    root: Entity,
    mutating: bool,
) -> Option<Entity> {
    use kestrel_ast_builder::{MutatingAccessor, Name, NodeKind};
    use kestrel_hir::Builtin;
    let builtin = if mutating {
        Builtin::MutableIndirection
    } else {
        Builtin::Indirection
    };
    let protocol = ctx.query(kestrel_name_res::ResolveBuiltin { builtin, root })?;
    let place = ctx.children_of(protocol).iter().copied().find(|&c| {
        ctx.get::<NodeKind>(c) == Some(&NodeKind::Field)
            && ctx
                .get::<Name>(c)
                .is_some_and(|n| n.0 == kestrel_hir::INDIRECTION_PLACE)
    })?;
    ctx.children_of(place).iter().copied().find(|&c| {
        ctx.get::<NodeKind>(c) == Some(&NodeKind::RefAccessor)
            && ctx.has::<MutatingAccessor>(c) == mutating
    })
}
