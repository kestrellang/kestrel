//! Well-formedness of the types a declaration writes outside any body.
//!
//! `InferBody` checks every type its signature and body form (`Sorted[NC]`
//! needs `NC: Comparable`). A declaration with no body (a stored field, an
//! enum case, a type alias, a protocol requirement) never reaches it, and
//! neither do a conformance's type args and associated type bindings. The
//! queries here run the same solver on those, so the rule has one home.

use std::sync::Arc;

use kestrel_ast_builder::{ConformanceItem, Conformances, NodeKind, TypeParams, Valued};
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::LowerTypeAnnotation;
use kestrel_name_res::{ConformingProtocols, ProtocolAssociatedTypes};
use kestrel_span::Span;

use crate::collections::HashMap;
use crate::ctx::InferCtx;
use crate::error::InferError;
use crate::generate;
use crate::resolve::{WhereClause, WhereSubject, WorldResolver};
use crate::solver;
use crate::ty::{TyKind, TySlot, TyVar};
use crate::where_clauses::{ExplicitWhereClauses, WhereClausesOf};

/// What [`CheckDeclTypes`] found: parallel lists, as in `TypedBody`.
#[derive(Clone, Debug, Hash, Default)]
pub struct DeclTypeErrors {
    pub errors: Vec<InferError>,
    pub details: Vec<String>,
}

/// Query: check the types a bodyless declaration writes. An entity with a
/// body is `InferBody`'s to check and answers with no errors.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct CheckDeclTypes {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for CheckDeclTypes {
    type Output = Arc<DeclTypeErrors>;

    fn describe(&self) -> String {
        format!("CheckDeclTypes(entity={:?})", self.entity)
    }

    fn execute(&self, qctx: &QueryContext<'_>) -> Self::Output {
        let Self { entity, root } = *self;
        // A generic alias (`type Map[K] = Dictionary[K, Int64]`) is checked
        // where it is used, on its expansion.
        let is_generic_alias = qctx.get::<NodeKind>(entity) == Some(&NodeKind::TypeAlias)
            && qctx
                .get::<TypeParams>(entity)
                .is_some_and(|tp| !tp.0.is_empty());
        if is_generic_alias || qctx.get::<Valued>(entity).is_some() {
            return Arc::default();
        }
        let conformances = conformance_types(qctx, entity, root);
        let annotation = qctx.query(LowerTypeAnnotation { entity, root });
        let params = qctx.query(kestrel_hir_lower::LowerCallableTypes { entity, root });
        // `some P` is a promise about a body; a declaration without one has
        // nothing to hold it to.
        let written: Vec<&HirTy> = annotation
            .iter()
            .chain(params.iter().flatten().flatten())
            .filter(|t| !crate::contains_hir_opaque(t))
            .collect();
        if !written.iter().any(|t| forms_type(t)) && !conformances.iter().any(forms_type) {
            return Arc::default();
        }

        let resolver = WorldResolver {
            ctx: qctx,
            root,
            body_owner: entity,
        };
        let mut ctx = InferCtx::new(&resolver, qctx, entity, root);
        if let Some(container) = scope_container(qctx, entity) {
            crate::create_self_type(&mut ctx, qctx, container);
        }
        crate::emit_method_where_clauses(&mut ctx, qctx, entity);
        for ty in written {
            generate::lower_hir_ty(&mut ctx, ty);
        }
        for ty in &conformances {
            check_conformance_args(&mut ctx, ty);
        }
        solver::fixpoint(&mut ctx);
        solver::report_unsolved(&mut ctx);
        let left_to_conformer: Vec<bool> = ctx
            .errors
            .iter()
            .map(|e| is_requirement(qctx, entity) && breaks_abstract_bound(&ctx, e))
            .collect();
        let (errors, details) = std::mem::take(&mut ctx.errors)
            .into_iter()
            .zip(std::mem::take(&mut ctx.error_details))
            .zip(left_to_conformer)
            .filter_map(|(found, skip)| (!skip).then_some(found))
            .unzip();
        Arc::new(DeclTypeErrors { errors, details })
    }
}

fn is_requirement(qctx: &QueryContext<'_>, entity: Entity) -> bool {
    let parent = qctx.parent_of(entity);
    parent.is_some_and(|p| qctx.get::<NodeKind>(p) == Some(&NodeKind::Protocol))
}

/// Is `error` a bound that only the types a conformer picks can meet or break
/// (`func all() -> [Self]` needs `Self: Copyable`)? A protocol requirement
/// leaves it to them: each conformer's own signature is checked.
fn breaks_abstract_bound(ctx: &InferCtx<'_>, error: &InferError) -> bool {
    let InferError::DoesNotConform { ty, .. } = error else {
        return false;
    };
    matches!(
        ctx.slot(ctx.resolve(*ty)),
        TySlot::Resolved(
            TyKind::Param { .. } | TyKind::SelfType { .. } | TyKind::AssocProjection { .. }
        )
    )
}

/// Check the args of a written conformance `P[A, B]`, and each arg against
/// the bounds `P` declares on that param. Only the explicit ones: the
/// implicit `Copyable` / `Static` / `Sized` bounds are for types that hold
/// their args by value, and a protocol holds nothing.
fn check_conformance_args(ctx: &mut InferCtx<'_>, ty: &HirTy) {
    let HirTy::Protocol { entity, args, span } = ty else {
        return;
    };
    let arg_tvs: Vec<TyVar> = args
        .iter()
        .map(|a| generate::lower_hir_ty(ctx, a))
        .collect();
    let params = ctx.query_ctx.get::<TypeParams>(*entity);
    let params = params.map(|tp| tp.0.clone()).unwrap_or_default();
    let explicit = ctx.query_ctx.query(ExplicitWhereClauses {
        entity: *entity,
        root: ctx.root,
    });
    for clause in explicit.clauses {
        let WhereClause::Bound {
            subject, protocol, ..
        } = clause
        else {
            continue;
        };
        let position = subject
            .as_param()
            .and_then(|p| params.iter().position(|&q| q == p));
        if let Some(&arg) = position.and_then(|i| arg_tvs.get(i)) {
            ctx.conforms_typearg(arg, protocol, span.clone());
        }
    }
}

/// The container whose `self` and where clauses are in scope in `entity`:
/// itself for a type or extension, else its parent when that is one.
fn scope_container(qctx: &QueryContext<'_>, entity: Entity) -> Option<Entity> {
    let is_container = |e: &Entity| {
        matches!(
            qctx.get::<NodeKind>(*e),
            Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol | NodeKind::Extension)
        )
    };
    Some(entity)
        .filter(is_container)
        .or_else(|| qctx.parent_of(entity).filter(is_container))
}

/// The protocols `entity` declares conformance to (for an associated type,
/// its inline bounds), as written.
fn conformance_types(qctx: &QueryContext<'_>, entity: Entity, root: Entity) -> Vec<HirTy> {
    let Some(conformances) = qctx.get::<Conformances>(entity) else {
        return Vec::new();
    };
    conformances
        .0
        .iter()
        .filter_map(|item| match item {
            ConformanceItem::Positive(ty, ..) => {
                Some(kestrel_hir_lower::lower_bound_type(qctx, entity, root, ty))
            },
            ConformanceItem::Negative(..) => None,
        })
        .collect()
}

/// Does `ty` apply a generic type anywhere? Only that can break a bound.
fn forms_type(ty: &HirTy) -> bool {
    match ty {
        HirTy::Struct { args, .. } | HirTy::Enum { args, .. } | HirTy::Protocol { args, .. } => {
            !args.is_empty()
        },
        HirTy::Alias { .. } | HirTy::RawExistential { .. } => true,
        HirTy::Tuple(elems, _) => elems.iter().any(forms_type),
        HirTy::Function { params, ret, .. } => params.iter().any(forms_type) || forms_type(ret),
        HirTy::AssocProjection { base, .. } => forms_type(base),
        HirTy::Ref { inner, .. } => forms_type(inner),
        HirTy::AbstractAssoc { .. }
        | HirTy::Param(..)
        | HirTy::SelfType(..)
        | HirTy::Opaque { .. }
        | HirTy::Never(_)
        | HirTy::Infer(_)
        | HirTy::Error(_) => false,
    }
}

/// An associated type binding that breaks a bound its protocol declares.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct UnmetAssocBound {
    pub assoc: Entity,
    /// The type bound to `assoc`, for the diagnostic.
    pub bound_type: String,
    pub protocol: Entity,
}

/// Query: the bounds on `protocol`'s associated types, inherited ones
/// included, that `decl` (the type or extension declaring the conformance)
/// does not meet. Both spellings count: `type Item: Equatable`, and
/// `where Iterator.Item: Comparable` on a refining protocol.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct UnmetAssocBounds {
    pub decl: Entity,
    pub protocol: Entity,
    pub root: Entity,
}

impl QueryFn for UnmetAssocBounds {
    type Output = Vec<UnmetAssocBound>;

    fn describe(&self) -> String {
        format!("UnmetAssocBounds({:?}: {:?})", self.decl, self.protocol)
    }

    fn execute(&self, qctx: &QueryContext<'_>) -> Self::Output {
        let bounds = assoc_bounds(qctx, self.protocol, self.root);
        if bounds.is_empty() {
            return Vec::new();
        }
        let resolver = WorldResolver {
            ctx: qctx,
            root: self.root,
            body_owner: self.decl,
        };
        let mut ctx = InferCtx::new(&resolver, qctx, self.decl, self.root);
        let self_tv = crate::create_self_type(&mut ctx, qctx, self.decl);
        solver::fixpoint(&mut ctx);
        let mut projected: HashMap<Entity, TyVar> = HashMap::default();
        let mut unmet = Vec::new();
        for (assoc, protocol) in bounds {
            let ty = *projected.entry(assoc).or_insert_with(|| {
                let tv = ctx.fresh();
                ctx.associated_entity(self_tv, assoc, tv, Span::synthetic(0));
                solver::fixpoint(&mut ctx);
                tv
            });
            // A missing binding is E455's to report.
            if !ctx.is_concrete(ctx.resolve(ty)) || ctx.is_error(ctx.resolve(ty)) {
                continue;
            }
            let known = ctx.errors.len();
            ctx.conforms_typearg(ty, protocol, Span::synthetic(0));
            solver::fixpoint(&mut ctx);
            if ctx.errors.len() > known {
                unmet.push(UnmetAssocBound {
                    assoc,
                    bound_type: crate::result::describe_tyvar(&ctx, ty),
                    protocol,
                });
            }
        }
        unmet
    }
}

/// `(associated type, protocol it must conform to)` for every bound
/// `protocol` and the protocols it refines put on their associated types.
fn assoc_bounds(qctx: &QueryContext<'_>, protocol: Entity, root: Entity) -> Vec<(Entity, Entity)> {
    let mut closure = vec![protocol];
    closure.extend(qctx.query(ConformingProtocols {
        entity: protocol,
        root,
    }));
    let aliases: Vec<Entity> = qctx
        .query(ProtocolAssociatedTypes { protocol, root })
        .iter()
        .map(|m| m.entity)
        .collect();
    let mut bounds = Vec::new();
    let mut add = |assoc, protocol| {
        if !bounds.contains(&(assoc, protocol)) {
            bounds.push((assoc, protocol));
        }
    };
    for &alias in &aliases {
        for ty in conformance_types(qctx, alias, root) {
            if let HirTy::Protocol { entity, .. } = ty {
                add(alias, entity);
            }
        }
    }
    for holder in closure.into_iter().chain(aliases.iter().copied()) {
        for clause in qctx.query(WhereClausesOf {
            entity: holder,
            root,
        }) {
            let WhereClause::Bound {
                subject, protocol, ..
            } = clause
            else {
                continue;
            };
            // Only the conformer's own associated types; `Item.Out: P` is a
            // bound on whatever `Item` is.
            let Some(assoc) = own_assoc(qctx, &subject) else {
                continue;
            };
            if aliases.contains(&assoc) {
                add(assoc, protocol);
            }
        }
    }
    bounds
}

/// The associated type a subject names on the conformer itself: a bare
/// `Item`, `Self.Item`, or `Iterator.Item`.
fn own_assoc(qctx: &QueryContext<'_>, subject: &WhereSubject) -> Option<Entity> {
    match subject {
        WhereSubject::Param(e) => Some(*e),
        WhereSubject::Projection { base, assoc } => match **base {
            WhereSubject::SelfType => Some(*assoc),
            WhereSubject::Param(p) if qctx.get::<NodeKind>(p) == Some(&NodeKind::Protocol) => {
                Some(*assoc)
            },
            _ => None,
        },
        WhereSubject::SelfType => None,
    }
}
