//! `typeHierarchy/prepare`, `typeHierarchy/supertypes`,
//! `typeHierarchy/subtypes`.
//!
//! Prepare resolves the type at the cursor into a `TypeHierarchyItem`.
//! Supertypes returns the protocols a type conforms to (via
//! `ConformingProtocols`). Subtypes performs an O(n) scan of all nominal
//! entities to find types that conform to a given protocol.

use kestrel_ast_builder::{DeclSpan, Name, NodeKind};
use kestrel_hecs::{Entity, World};
use kestrel_name_res::ConformingProtocols;
use tower_lsp_server::ls_types::{
    SymbolKind, TypeHierarchyItem, TypeHierarchyPrepareParams, TypeHierarchySubtypesParams,
    TypeHierarchySupertypesParams,
};

use crate::handlers::document_symbols::node_kind_to_symbol_kind;
use crate::request::{DocumentCx, document_of, in_document};
use crate::semantic::entity_file;
use crate::semantic::{Target, target_at};
use crate::server::SharedState;
use crate::sources::Sources;

// ===== prepare =====

pub async fn prepare(
    state: SharedState,
    params: TypeHierarchyPrepareParams,
) -> Option<Vec<TypeHierarchyItem>> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            file: file_entity,
            ..
        } = cx;
        let offset = cx.offset(pos);

        let entity = resolve_type_at(world, file_entity, offset, root)?;
        let item = entity_to_item(world, sources, entity)?;
        Some(vec![item])
    })
    .await
}

// ===== supertypes =====

pub async fn supertypes(
    state: SharedState,
    params: TypeHierarchySupertypesParams,
) -> Option<Vec<TypeHierarchyItem>> {
    let item_uri = params.item.uri.clone();
    let item_range = params.item.selection_range;

    in_document(&state, &item_uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            line_index,
            file: file_entity,
            ..
        } = cx;

        let li = line_index;
        let offset = li.position_to_offset(item_range.start);
        let entity = resolve_type_at(world, file_entity, offset, root)?;

        let ctx = world.query_context();
        let protocols = ctx.query(ConformingProtocols { entity, root });

        let mut items = Vec::new();
        for proto in &protocols {
            if let Some(item) = entity_to_item(world, sources, *proto) {
                items.push(item);
            }
        }
        if items.is_empty() { None } else { Some(items) }
    })
    .await
}

// ===== subtypes =====

pub async fn subtypes(
    state: SharedState,
    params: TypeHierarchySubtypesParams,
) -> Option<Vec<TypeHierarchyItem>> {
    let item_uri = params.item.uri.clone();
    let item_range = params.item.selection_range;

    in_document(&state, &item_uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            line_index,
            file: file_entity,
            ..
        } = cx;

        let li = line_index;
        let offset = li.position_to_offset(item_range.start);
        let target = resolve_type_at(world, file_entity, offset, root)?;

        // O(n) scan over all nominal entities.
        let ctx = world.query_context();
        let mut items = Vec::new();
        for (entity, kind) in world.iter_component::<NodeKind>() {
            if !matches!(kind, NodeKind::Struct | NodeKind::Enum) {
                continue;
            }
            let protos = ctx.query(ConformingProtocols { entity, root });
            if protos.contains(&target)
                && let Some(item) = entity_to_item(world, sources, entity)
            {
                items.push(item);
            }
        }
        // For protocol subtypes: protocols that inherit from target.
        for (entity, kind) in world.iter_component::<NodeKind>() {
            if *kind != NodeKind::Protocol || entity == target {
                continue;
            }
            let protos = ctx.query(ConformingProtocols { entity, root });
            if protos.contains(&target)
                && let Some(item) = entity_to_item(world, sources, entity)
            {
                items.push(item);
            }
        }

        if items.is_empty() { None } else { Some(items) }
    })
    .await
}

// ===== helpers =====

/// The type the cursor names, if it names one.
fn resolve_type_at(world: &World, file: Entity, offset: usize, root: Entity) -> Option<Entity> {
    match target_at(world, root, file, offset)? {
        Target::Entity(e) if is_type_entity(world, e) => Some(e),
        _ => None,
    }
}

fn is_type_entity(world: &World, entity: Entity) -> bool {
    matches!(
        world.get::<NodeKind>(entity),
        Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol | NodeKind::TypeAlias)
    )
}

fn entity_to_item(world: &World, sources: &Sources, entity: Entity) -> Option<TypeHierarchyItem> {
    let name = world.get::<Name>(entity)?.0.clone();
    let kind = world
        .get::<NodeKind>(entity)
        .and_then(node_kind_to_symbol_kind)
        .unwrap_or(SymbolKind::STRUCT);
    let file = entity_file(world, entity)?;
    let (url, li) = document_of(world, sources, file)?;

    let decl_span = world.get::<DeclSpan>(entity)?.0.clone();
    let range = li.range_for(decl_span.start, decl_span.end);

    let selection_range = world
        .get::<kestrel_ast_builder::CstNode>(entity)
        .and(kestrel_ast_builder::syntax::cst_node(world, entity))
        .and_then(|cst| kestrel_syntax_tree::utils::get_name_span(&cst, decl_span.file_id))
        .map(|s| li.range_for(s.start, s.end))
        .unwrap_or(range);

    Some(TypeHierarchyItem {
        name,
        kind,
        tags: None,
        detail: None,
        uri: url,
        range,
        selection_range,
        data: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    #[test]
    fn prepare_finds_struct() {
        let src = "module Test\nstruct Point { var x: lang.i64 }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/th.ks", src.into());
        c.build(f);
        let offset = src.find("Point").unwrap();
        let entity = resolve_type_at(c.world(), f, offset, c.root());
        assert!(entity.is_some(), "expected type at cursor");
    }

    #[test]
    fn prepare_returns_none_for_function() {
        let src = "module Test\nfunc foo() -> lang.i64 { 1 }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/th2.ks", src.into());
        c.build(f);
        let offset = src.find("foo").unwrap();
        let entity = resolve_type_at(c.world(), f, offset, c.root());
        assert!(entity.is_none(), "function should not be a type");
    }
}
