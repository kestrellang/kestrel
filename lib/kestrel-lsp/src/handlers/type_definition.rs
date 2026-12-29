//! `textDocument/typeDefinition`: from a value to the declaration of its
//! type.

use kestrel_ast_builder::NodeKind;
use kestrel_hecs::{Entity, World};
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::{LowerCallableReturnType, LowerTypeAnnotation};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::ResolvedTy;
use tower_lsp_server::ls_types::{GotoDefinitionParams, GotoDefinitionResponse};

use crate::handlers::hover::inferred_type;
use crate::references::declaration_site;
use crate::request::{in_document, location};
use crate::semantic::{Target, hir_ty_named_entities, target_at};
use crate::server::SharedState;
use crate::ty_format::named_entities;

pub async fn handle(
    state: SharedState,
    params: GotoDefinitionParams,
) -> Option<GotoDefinitionResponse> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let types = types_at(cx.world, cx.root, cx.file, cx.offset(pos));
        let places = types.into_iter().filter_map(|entity| {
            let site = declaration_site(cx.world, cx.root, &Target::Entity(entity))?;
            location(cx.world, cx.sources, site.file, &site.span)
        });
        let places: Vec<_> = places.collect();
        (!places.is_empty()).then_some(GotoDefinitionResponse::Array(places))
    })
    .await
}

/// The declarations that make up the type of what is at `offset`: `Array` and
/// `Point` for a `[Point]`.
fn types_at(world: &World, root: Entity, file: Entity, offset: usize) -> Vec<Entity> {
    let target = target_at(world, root, file, offset);
    if let Some(Target::Local { body, id }) = target {
        let typed = world
            .query_context()
            .query(InferBody { entity: body, root });
        let ty = typed.and_then(|t| t.local_types.get(&id).cloned());
        return ty.map_or_else(Vec::new, |ty| named_entities(&ty));
    }
    // Here the type arguments are known, which a declaration leaves open.
    if let Some((ty, _)) = inferred_type(world, root, file, offset)
        && !is_type(world, target)
    {
        let found = match &ty {
            // On the name of a called function: what the call gives.
            ResolvedTy::Function { ret, .. } => named_entities(ret),
            ty => named_entities(ty),
        };
        if !found.is_empty() {
            return found;
        }
    }
    match target {
        Some(Target::Entity(entity)) => types_of_declaration(world, root, entity),
        _ => Vec::new(),
    }
}

fn is_type(world: &World, target: Option<Target>) -> bool {
    let Some(Target::Entity(entity)) = target else {
        return false;
    };
    matches!(
        world.get::<NodeKind>(entity),
        Some(
            NodeKind::Struct
                | NodeKind::Enum
                | NodeKind::Protocol
                | NodeKind::TypeAlias
                | NodeKind::TypeParameter
        )
    )
}

fn types_of_declaration(world: &World, root: Entity, entity: Entity) -> Vec<Entity> {
    let ctx = world.query_context();
    let written: Option<HirTy> = match world.get::<NodeKind>(entity) {
        Some(NodeKind::EnumCase | NodeKind::Initializer) => {
            return world.parent_of(entity).into_iter().collect();
        },
        Some(NodeKind::Function | NodeKind::Subscript) => {
            Some(ctx.query(LowerCallableReturnType { entity, root }))
        },
        Some(NodeKind::Field | NodeKind::TypeAlias) => {
            ctx.query(LowerTypeAnnotation { entity, root })
        },
        _ => return vec![entity],
    };
    let mut found: Vec<Entity> = Vec::new();
    for (entity, _) in written.iter().flat_map(hir_ty_named_entities) {
        if !found.contains(&entity) {
            found.push(entity);
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_ast_builder::Name;
    use kestrel_compiler::Compiler;

    const SOURCE: &str = "module T
struct Point {}
struct Box[T] { var item: T; init(item: T) { self.item = item } }
enum Side { case Left }
func make() -> Box[Point] { Box(item: Point()) }
func f(p: Point) {
    let b = make();
    let i = b.item;
    let s = Side.Left;
}
";

    fn types(at: &str) -> Vec<String> {
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/type_definition.ks", SOURCE.into());
        c.build(file);
        let offset = SOURCE.find(at).expect("in the source");
        types_at(c.world(), c.root(), file, offset)
            .into_iter()
            .map(|e| c.world().get::<Name>(e).expect("a name").0.clone())
            .collect()
    }

    #[test]
    fn of_locals_calls_and_members() {
        assert_eq!(types("p: Point"), ["Point"]);
        assert_eq!(types("b = make"), ["Box", "Point"]);
        assert_eq!(types("make();"), ["Box", "Point"]);
        // The field is a `T`; here, a `Point`.
        assert_eq!(types("item;\n    let s"), ["Point"]);
        assert_eq!(types("Left;"), ["Side"]);
    }

    #[test]
    fn of_declarations() {
        assert_eq!(types("make() ->"), ["Box", "Point"]);
        assert_eq!(types("Left }"), ["Side"]);
        assert_eq!(types("Point {}"), ["Point"]);
    }
}
