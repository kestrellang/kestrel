//! What a call calls.

use kestrel_ast_builder::{Callable, Computed, Static};
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::{HirBody, HirExpr, HirExprId};
use kestrel_name_res::TypeMembersByName;
use kestrel_type_infer::result::{ResolvedTy, TypedBody};

/// The declarations the call `expr_id` could be to: the one inference picked,
/// else every declaration of that name the callee has.
pub fn callees(
    world: &World,
    hir: &HirBody,
    typed: Option<&TypedBody>,
    expr_id: HirExprId,
    body_entity: Entity,
    root: Entity,
) -> Option<Vec<Entity>> {
    match &hir.exprs[expr_id] {
        HirExpr::Call { callee, .. } => match &hir.exprs[*callee] {
            HirExpr::Def(e, _, _) => Some(vec![*e]),
            HirExpr::OverloadSet { candidates, .. } => Some(candidates.clone()),
            _ => {
                if let Some(e) = typed.and_then(|t| t.resolutions.get(&expr_id).copied()) {
                    if world.get::<Callable>(e).is_some() && !world.has::<Computed>(e) {
                        return Some(vec![e]);
                    }
                    // Computed property or non-callable — look up "subscript"
                    // on the return type.
                    if let Some(subs) = subscripts_on_property(world, e, body_entity, root) {
                        return Some(subs);
                    }
                }
                let type_entity = receiver_type_entity(typed, *callee)?;
                let ctx = world.query_context();
                let members = ctx.query(TypeMembersByName {
                    type_entity,
                    name: "subscript".to_string(),
                    context: body_entity,
                    root,
                });
                let candidates: Vec<Entity> = members
                    .into_iter()
                    .filter(|m| world.get::<Callable>(m.entity).is_some())
                    .map(|m| m.entity)
                    .collect();
                if candidates.is_empty() {
                    None
                } else {
                    Some(candidates)
                }
            },
        },
        HirExpr::MethodCall {
            receiver, method, ..
        } => {
            if let Some(e) = typed.and_then(|t| t.resolutions.get(&expr_id).copied()) {
                if world.get::<Callable>(e).is_some() && !world.has::<Computed>(e) {
                    return Some(vec![e]);
                }
                // Computed property or non-callable — look up "subscript"
                // on the property's return type.
                if let Some(subscripts) = subscripts_on_property(world, e, body_entity, root) {
                    return Some(subscripts);
                }
            }
            // Fallback: inference didn't resolve this call. Look up
            // members by name on the receiver's type.
            let method_name = method.as_str()?;
            let type_entity = receiver_type_entity(typed, *receiver)?;
            let ctx = world.query_context();
            let members = ctx.query(TypeMembersByName {
                type_entity,
                name: method_name.to_string(),
                context: body_entity,
                root,
            });
            let candidates: Vec<Entity> = members
                .into_iter()
                .filter(|m| {
                    world.get::<Callable>(m.entity).is_some() && !world.has::<Static>(m.entity)
                })
                .map(|m| m.entity)
                .collect();
            if candidates.is_empty() {
                None
            } else {
                Some(candidates)
            }
        },
        // A case or static named through its type, `Shape.Circle(…)`. One
        // written `.Circle(…)` that didn't resolve has no type to look on.
        HirExpr::ImplicitMember { owner, name, .. } => {
            if let Some(e) = typed.and_then(|t| t.resolutions.get(&expr_id).copied()) {
                return Some(vec![e]);
            }
            let HirExpr::Def(type_entity, ..) = &hir.exprs[(*owner)?] else {
                return None;
            };
            let members = world.query_context().query(TypeMembersByName {
                type_entity: *type_entity,
                name: name.as_str()?.to_string(),
                context: body_entity,
                root,
            });
            Some(members.into_iter().map(|m| m.entity).collect())
        },
        HirExpr::ProtocolCall { .. } => typed
            .and_then(|t| t.resolutions.get(&expr_id).copied())
            .map(|e| vec![e]),
        _ => None,
    }
}

/// When a resolved entity is a computed property (not callable), read its
/// return type and look up "subscript" members on that type. Handles the
/// `"".chars(0)` pattern where `chars` is a property returning a subscriptable type.
fn subscripts_on_property(
    world: &World,
    property_entity: Entity,
    body_entity: Entity,
    root: Entity,
) -> Option<Vec<Entity>> {
    use kestrel_hir::ty::HirTy;
    let ctx = world.query_context();
    let hir_ty = ctx.query(kestrel_hir_lower::LowerTypeAnnotation {
        entity: property_entity,
        root,
    })?;
    let type_entity = match hir_ty {
        HirTy::Struct { entity, .. } | HirTy::Enum { entity, .. } => entity,
        _ => return None,
    };
    let members = ctx.query(TypeMembersByName {
        type_entity,
        name: "subscript".to_string(),
        context: body_entity,
        root,
    });
    let candidates: Vec<Entity> = members
        .into_iter()
        .filter(|m| world.get::<Callable>(m.entity).is_some())
        .map(|m| m.entity)
        .collect();
    if candidates.is_empty() {
        None
    } else {
        Some(candidates)
    }
}

/// Extract the type entity from the receiver expression's inferred type.
fn receiver_type_entity(typed: Option<&TypedBody>, receiver: HirExprId) -> Option<Entity> {
    let resolved = typed?.expr_types.get(&receiver)?;
    match resolved {
        ResolvedTy::Named { entity, .. } | ResolvedTy::Param { entity } => Some(*entity),
        _ => None,
    }
}
