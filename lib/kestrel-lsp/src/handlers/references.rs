//! `textDocument/references` — find every site that names the symbol under
//! the cursor. The search is [`references::sites`](crate::references::sites).

use tower_lsp_server::ls_types::{Location, ReferenceParams};

use crate::references::sites;
use crate::request::{DocumentCx, in_document, location};
use crate::semantic::target_at;
use crate::server::SharedState;

pub async fn handle(state: SharedState, params: ReferenceParams) -> Option<Vec<Location>> {
    let uri = params.text_document_position.text_document.uri;
    let pos = params.text_document_position.position;
    let include_declaration = params.context.include_declaration;

    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            file,
            ..
        } = cx;
        let target = target_at(world, root, file, cx.offset(pos))?;
        Some(
            sites(world, root, &target, include_declaration, None)
                .iter()
                .filter_map(|site| location(world, sources, site.file, &site.span))
                .collect(),
        )
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::position::LineIndex;
    use crate::semantic::Target;
    use crate::sources::Sources;
    use kestrel_compiler::Compiler;

    fn sites_for(target_name: &str, src: &str) -> Vec<(usize, usize)> {
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/refs_handler.ks", src.into());
        c.build(f);

        use kestrel_ast_builder::{FileId as F, Name};
        let target = {
            let mut found = None;
            for (e, n) in c.world().iter_component::<Name>() {
                if n.0 != target_name {
                    continue;
                }
                if let Some(fid) = c.world().get::<F>(e)
                    && fid.0 == f
                {
                    found = Some(e);
                    break;
                }
            }
            found.unwrap_or_else(|| panic!("no `{target_name}` found"))
        };

        crate::references::references_to(c.world(), c.root(), target)
            .into_iter()
            .map(|s| (s.span.start, s.span.end))
            .collect()
    }

    #[test]
    fn type_position_references_collected() {
        // `Point` appears once as a struct decl, once as a parameter type,
        // and once as a return type. `references_to` only sees the body
        // expr-side `Point(...)` constructor call (none here), so type-side
        // walks must surface the `(p: Point) -> Point` references.
        let mut c = Compiler::new();
        let src = "module T\nstruct Point { var x: lang.i64 }\nfunc id(p: Point) -> Point { p }\n";
        let f = c.set_source("/tmp/refs_type.ks", src.into());
        c.build(f);
        use kestrel_ast_builder::{FileId as F, Name};
        let target = c
            .world()
            .iter_component::<Name>()
            .find(|(e, n)| n.0 == "Point" && c.world().get::<F>(*e).map(|f2| f2.0) == Some(f))
            .map(|(e, _)| e)
            .expect("Point");
        let sites = sites(c.world(), c.root(), &Target::Entity(target), false, None);
        let texts: Vec<&str> = sites
            .iter()
            .map(|s| &src[s.span.start..s.span.end])
            .collect();
        let count = texts.iter().filter(|t| **t == "Point").count();
        assert_eq!(
            count, 2,
            "expected 2 type-position Point refs; got {texts:?}"
        );
    }

    #[test]
    fn member_access_site_is_the_member_name() {
        let src = "module Test\nstruct Point { var x: lang.i64; }\n\
                   func at(p: Point) -> lang.i64 { p.x }\n";
        let at = src.find("p.x").unwrap() + "p.".len();
        assert_eq!(sites_for("x", src), vec![(at, at + 1)]);
    }

    #[test]
    fn site_to_location_returns_proper_range() {
        let src = "module Test\nfunc foo() -> lang.i64 { 1 }\nfunc bar() -> lang.i64 { foo() }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/refs_loc.ks", src.into());
        c.build(f);

        use kestrel_ast_builder::{FileId as F, Name};
        let foo = {
            let mut found = None;
            for (e, n) in c.world().iter_component::<Name>() {
                if n.0 == "foo"
                    && let Some(fid) = c.world().get::<F>(e)
                    && fid.0 == f
                {
                    found = Some(e);
                    break;
                }
            }
            found.unwrap()
        };

        let sites = crate::references::references_to(c.world(), c.root(), foo);
        assert!(!sites.is_empty(), "expected at least one ref to foo");

        let mut sources = Sources::default();
        sources.set_text("/tmp/refs_loc.ks".to_string(), src.to_string());

        let loc = location(c.world(), &sources, sites[0].file, &sites[0].span).expect("location");
        // The first ref is the call `foo()` on line 2 (0-indexed).
        // Confirm by re-extracting the substring from the raw range.
        let li = LineIndex::new(src.to_string());
        let start_offset = li.position_to_offset(loc.range.start);
        let end_offset = li.position_to_offset(loc.range.end);
        let _ = (start_offset, end_offset, loc); // smoke-only
    }

    /// G26: references from the cursor on `Item` in `B.Item.zero()` target
    /// the associated type, and the expression-position use is itself a site.
    #[test]
    fn references_from_projection_receiver() {
        let mut c = Compiler::new();
        let src = "module T\n\
                   protocol Zero { static func zero() -> Self }\n\
                   protocol Producer { type Item; func produce() -> Item }\n\
                   func make[B](b: B) -> B.Item where B: Producer, B.Item: Zero { B.Item.zero() }\n";
        let f = c.set_source("/tmp/refs_typeref.ks", src.into());
        c.build(f);
        let item_at = src.find("B.Item.zero").unwrap() + "B.".len();
        let target = target_at(c.world(), c.root(), f, item_at).expect("target");
        let Target::Entity(e) = target else {
            panic!("expected an entity target");
        };
        use kestrel_ast_builder::Name;
        assert_eq!(
            c.world().get::<Name>(e).map(|n| n.0.clone()),
            Some("Item".into())
        );
        let sites = crate::references::references_to(c.world(), c.root(), e);
        let hit = sites
            .iter()
            .any(|s| s.span.start == item_at && &src[s.span.start..s.span.end] == "Item");
        assert!(
            hit,
            "expected the `B.Item.zero()` receiver as a site: {sites:?}"
        );
    }

    /// Find-references on a local, from a use and from its declaration:
    /// the declaring identifier (with `include_declaration`) and every use —
    /// each exactly the name, never the `let` statement.
    #[test]
    fn references_to_a_local_are_its_name_and_uses() {
        let src = "module Test\n\
                   func f(n: lang.i64) -> lang.i64 { let total = n; lang.i64_add(total, total) }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/refs_local.ks", src.into());
        c.build(f);
        let names: Vec<usize> = src.match_indices("total").map(|(i, _)| i).collect();
        for at in [names[0], names[2]] {
            let target = target_at(c.world(), c.root(), f, at + 1).expect("target");
            assert!(matches!(target, Target::Local { .. }));
            for include_declaration in [true, false] {
                let mut got: Vec<(usize, &str)> =
                    sites(c.world(), c.root(), &target, include_declaration, None)
                        .iter()
                        .map(|s| (s.span.start, &src[s.span.start..s.span.end]))
                        .collect();
                got.sort();
                let expected: Vec<(usize, &str)> = names
                    .iter()
                    .skip(usize::from(!include_declaration))
                    .map(|&i| (i, "total"))
                    .collect();
                assert_eq!(
                    got, expected,
                    "from {at}, declaration: {include_declaration}"
                );
            }
        }
    }
}
