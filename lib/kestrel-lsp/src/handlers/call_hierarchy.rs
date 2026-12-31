//! `callHierarchy/prepare`, `callHierarchy/incomingCalls`,
//! `callHierarchy/outgoingCalls`.
//!
//! Prepare resolves the callable at the cursor into a `CallHierarchyItem`.
//! Incoming calls use `references_to` filtered to call expressions.
//! Outgoing calls walk the body's HIR for Call/MethodCall/ProtocolCall.

use std::collections::HashMap;

use kestrel_ast_builder::{Callable, DeclSpan, FileId, Name, NodeKind};
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::HirExpr;
use kestrel_type_infer::InferBody;
use tower_lsp_server::ls_types::{
    CallHierarchyIncomingCall, CallHierarchyIncomingCallsParams, CallHierarchyItem,
    CallHierarchyOutgoingCall, CallHierarchyOutgoingCallsParams, CallHierarchyPrepareParams, Range,
    SymbolKind,
};

use crate::handlers::document_symbols::node_kind_to_symbol_kind;
use crate::references;
use crate::request::{DocumentCx, document_of, in_document};
use crate::semantic::entity_file;
use crate::semantic::{self, Target};
use crate::server::SharedState;
use crate::sources::Sources;

// ===== prepare =====

pub async fn prepare(
    state: SharedState,
    params: CallHierarchyPrepareParams,
) -> Option<Vec<CallHierarchyItem>> {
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

        // Find the entity at cursor.
        let entity = resolve_callable_at(world, file_entity, offset, root)?;
        let item = entity_to_item(world, sources, entity)?;
        Some(vec![item])
    })
    .await
}

// ===== incoming calls =====

pub async fn incoming(
    state: SharedState,
    params: CallHierarchyIncomingCallsParams,
) -> Option<Vec<CallHierarchyIncomingCall>> {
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
        let target = resolve_callable_at(world, file_entity, offset, root)?;

        let refs = references::references_to(world, root, target);

        // Group call sites by their enclosing callable.
        let mut by_caller: HashMap<Entity, Vec<Range>> = HashMap::new();
        for site in &refs {
            let Some(body) = enclosing_callable(world, site.file, site.span.start) else {
                continue;
            };
            let Some((_, site_li)) = document_of(world, sources, site.file) else {
                continue;
            };
            let range = site_li.range_for(site.span.start, site.span.end);
            by_caller.entry(body).or_default().push(range);
        }

        let mut results = Vec::new();
        for (caller, ranges) in by_caller {
            if let Some(item) = entity_to_item(world, sources, caller) {
                results.push(CallHierarchyIncomingCall {
                    from: item,
                    from_ranges: ranges,
                });
            }
        }
        if results.is_empty() {
            None
        } else {
            Some(results)
        }
    })
    .await
}

// ===== outgoing calls =====

pub async fn outgoing(
    state: SharedState,
    params: CallHierarchyOutgoingCallsParams,
) -> Option<Vec<CallHierarchyOutgoingCall>> {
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
        let body_entity = resolve_callable_at(world, file_entity, offset, root)?;

        let ctx = world.query_context();
        let lowered = semantic::lowered_body(world, root, body_entity)?;
        let hir = &lowered.body;
        let typed = ctx.query(InferBody {
            entity: body_entity,
            root,
        });

        // Walk body expressions, collect calls grouped by callee entity.
        let mut by_callee: HashMap<Entity, Vec<Range>> = HashMap::new();
        for (id, expr) in hir.exprs.iter() {
            let callee = match expr {
                HirExpr::Def(entity, _, _) => {
                    if world.get::<Callable>(*entity).is_some()
                        || matches!(
                            world.get::<NodeKind>(*entity),
                            Some(NodeKind::Function | NodeKind::Initializer)
                        )
                    {
                        Some(*entity)
                    } else {
                        None
                    }
                },
                HirExpr::Call { .. }
                | HirExpr::MethodCall { .. }
                | HirExpr::ProtocolCall { .. } => {
                    typed.as_ref().and_then(|t| t.resolutions.get(&id).copied())
                },
                _ => None,
            };
            if let Some(callee_entity) = callee {
                let span = references::callee_span(world, body_entity, &lowered, id);
                let range = li.range_for(span.start, span.end);
                by_callee.entry(callee_entity).or_default().push(range);
            }
        }

        let mut results = Vec::new();
        for (callee, ranges) in by_callee {
            if let Some(item) = entity_to_item(world, sources, callee) {
                results.push(CallHierarchyOutgoingCall {
                    to: item,
                    from_ranges: ranges,
                });
            }
        }
        if results.is_empty() {
            None
        } else {
            Some(results)
        }
    })
    .await
}

// ===== helpers =====

/// The callable the cursor names, if it names one.
fn resolve_callable_at(world: &World, file: Entity, offset: usize, root: Entity) -> Option<Entity> {
    match semantic::target_at(world, root, file, offset)? {
        Target::Entity(e) if is_callable(world, e) => Some(e),
        _ => None,
    }
}

fn is_callable(world: &World, entity: Entity) -> bool {
    matches!(
        world.get::<NodeKind>(entity),
        Some(NodeKind::Function | NodeKind::Initializer | NodeKind::Subscript | NodeKind::Deinit)
    ) || world.get::<Callable>(entity).is_some()
}

/// Find the smallest callable entity whose body spans contain `offset`.
fn enclosing_callable(world: &World, file_entity: Entity, offset: usize) -> Option<Entity> {
    let mut best: Option<(Entity, usize)> = None;
    for (entity, span) in world.iter_component::<DeclSpan>() {
        let Some(fid) = world.get::<FileId>(entity) else {
            continue;
        };
        if fid.0 != file_entity {
            continue;
        }
        if !is_callable(world, entity) {
            continue;
        }
        let s = &span.0;
        if s.start <= offset && offset <= s.end {
            let len = s.end - s.start;
            if best.map(|(_, l)| len < l).unwrap_or(true) {
                best = Some((entity, len));
            }
        }
    }
    best.map(|(e, _)| e)
}

fn entity_to_item(world: &World, sources: &Sources, entity: Entity) -> Option<CallHierarchyItem> {
    let name = world.get::<Name>(entity)?.0.clone();
    let kind = world
        .get::<NodeKind>(entity)
        .and_then(node_kind_to_symbol_kind)
        .unwrap_or(SymbolKind::FUNCTION);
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

    Some(CallHierarchyItem {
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
    fn prepare_finds_function_at_cursor() {
        let src = "module Test\nfunc foo() -> lang.i64 { 1 }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/ch.ks", src.into());
        c.build(f);
        let offset = src.find("foo").unwrap();
        let entity = resolve_callable_at(c.world(), f, offset, c.root());
        assert!(entity.is_some(), "expected callable at cursor");
    }

    #[test]
    fn prepare_returns_none_for_struct() {
        let src = "module Test\nstruct Point { var x: lang.i64 }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/ch2.ks", src.into());
        c.build(f);
        let offset = src.find("Point").unwrap();
        let entity = resolve_callable_at(c.world(), f, offset, c.root());
        assert!(entity.is_none(), "struct should not be callable");
    }
}
