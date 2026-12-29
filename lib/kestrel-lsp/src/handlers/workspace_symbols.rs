//! `workspace/symbol` — workspace-wide symbol search.
//!
//! Walks all entities with `Name`, `NodeKind`, and `DeclSpan` across all files.
//! Filters by a case-insensitive substring match against the query string.
//! Returns flat `SymbolInformation` results (not nested like document symbols).

use std::cmp::Reverse;

use kestrel_ast_builder::{DeclSpan, FilePath, Name, NodeKind};
use kestrel_hecs::{Entity, World};
use tower_lsp_server::ls_types::{SymbolInformation, WorkspaceSymbolParams};

use crate::handlers::document_symbols::node_kind_to_symbol_kind;
use crate::request::{in_program, location};
use crate::semantic::entity_file;
use crate::server::SharedState;
use crate::sources::Sources;

const MAX_RESULTS: usize = 256;

pub async fn handle(
    state: SharedState,
    params: WorkspaceSymbolParams,
) -> Option<Vec<SymbolInformation>> {
    in_program(&state, move |cx| {
        Some(find_symbols(cx.world, cx.sources, &params.query))
    })
    .await
}

/// The best [`MAX_RESULTS`] matches, best first: the user's own before the
/// std's, then by how much of the name the query covers.
fn find_symbols(world: &World, sources: &Sources, query: &str) -> Vec<SymbolInformation> {
    let query = query.to_lowercase();
    let mut found: Vec<_> = world
        .iter_component::<Name>()
        .filter(|(_, name)| !name.0.is_empty())
        .filter_map(|(entity, name)| {
            let lower = name.0.to_lowercase();
            let at = lower.find(&query)?;
            let kind = node_kind_to_symbol_kind(world.get::<NodeKind>(entity)?)?;
            let file = entity_file(world, entity)?;
            let origin = sources.file(&world.get::<FilePath>(file)?.0)?.origin;
            let rank = (Reverse(origin), at > 0, lower.len());
            Some(((rank, &name.0, entity), kind, file))
        })
        .collect();
    found.sort_by(|(a, ..), (b, ..)| a.cmp(b));

    let symbols = found
        .into_iter()
        .filter_map(|((_, name, entity), kind, file)| {
            #[allow(deprecated)] // the struct has no other constructor
            Some(SymbolInformation {
                name: name.clone(),
                kind,
                tags: None,
                deprecated: None,
                location: location(world, sources, file, &world.get::<DeclSpan>(entity)?.0)?,
                container_name: container_name(world, entity),
            })
        });
    symbols.take(MAX_RESULTS).collect()
}

/// Walk the parent chain to find the nearest named ancestor for context.
fn container_name(world: &World, entity: Entity) -> Option<String> {
    let mut cur = world.parent_of(entity);
    while let Some(e) = cur {
        if let Some(name) = world.get::<Name>(e)
            && !name.0.is_empty()
        {
            return Some(name.0.clone());
        }
        cur = world.parent_of(e);
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    fn symbols_for(src: &str, query: &str) -> Vec<SymbolInformation> {
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/ws_sym.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/ws_sym.ks".to_string(), src.to_string());
        find_symbols(c.world(), &sources, query)
    }

    #[test]
    fn finds_struct_and_function() {
        let src = "module Test\nstruct Point { var x: lang.i64 }\nfunc origin() -> Point { Point(x: 0) }\n";
        let syms = symbols_for(src, "");
        let names: Vec<&str> = syms.iter().map(|s| s.name.as_str()).collect();
        assert!(names.contains(&"Point"), "expected Point in {names:?}");
        assert!(names.contains(&"origin"), "expected origin in {names:?}");
    }

    #[test]
    fn filters_by_query() {
        let src = "module Test\nstruct Alpha {}\nstruct Beta {}\nfunc gamma() -> lang.i64 { 1 }\n";
        let syms = symbols_for(src, "alpha");
        let names: Vec<&str> = syms.iter().map(|s| s.name.as_str()).collect();
        assert!(
            names.contains(&"Alpha"),
            "case-insensitive match: {names:?}"
        );
        assert!(
            !names.contains(&"Beta"),
            "Beta should be filtered: {names:?}"
        );
        assert!(
            !names.contains(&"gamma"),
            "gamma should be filtered: {names:?}"
        );
    }

    #[test]
    fn container_name_is_parent() {
        let src = "module Test\nstruct Point { var x: lang.i64 }\n";
        let syms = symbols_for(src, "x");
        let x_sym = syms.iter().find(|s| s.name == "x").expect("field x");
        assert_eq!(
            x_sym.container_name.as_deref(),
            Some("Point"),
            "container_name should be Point"
        );
    }
}
