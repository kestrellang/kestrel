//! `textDocument/definition` — jump from a name to the name that declares
//! it.

use tower_lsp_server::ls_types::{GotoDefinitionParams, GotoDefinitionResponse};

use crate::references::declaration_site;
use crate::request::{DocumentCx, in_document, location};
use crate::semantic::target_at;
use crate::server::SharedState;

pub async fn handle(
    state: SharedState,
    params: GotoDefinitionParams,
) -> Option<GotoDefinitionResponse> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            file,
            ..
        } = cx;
        let target = target_at(world, root, file, cx.offset(pos))?;
        let site = declaration_site(world, root, &target)?;
        location(world, sources, site.file, &site.span)
    })
    .await
    .map(GotoDefinitionResponse::Scalar)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::position::LineIndex;
    use crate::semantic::Target;
    use crate::sources::Sources;
    use kestrel_ast_builder::Name;
    use kestrel_compiler::Compiler;

    /// G26: go-to-definition on `Item` in `B.Item.zero()` lands on the
    /// associated type, and on `B` lands on the type parameter — the
    /// receiver is a `TypeRef`, which carries both.
    #[test]
    fn definition_on_projection_receiver_segments() {
        let mut c = Compiler::new();
        let src = "module T\n\
                   protocol Zero { static func zero() -> Self }\n\
                   protocol Producer { type Item; func produce() -> Item }\n\
                   func make[B](b: B) -> B.Item where B: Producer, B.Item: Zero { B.Item.zero() }\n";
        let f = c.set_source("/tmp/def_typeref.ks", src.into());
        c.build(f);
        let at = src.find("B.Item.zero").unwrap();
        let world = c.world();
        let target_name = |offset: usize| match target_at(world, c.root(), f, offset) {
            Some(Target::Entity(e)) => world.get::<Name>(e).map(|n| n.0.clone()),
            _ => None,
        };
        assert_eq!(target_name(at + "B.".len()), Some("Item".into()));
        assert_eq!(target_name(at), Some("B".into()));
    }

    /// Go-to-definition on a local lands on its name: the `let` binding's
    /// identifier (not the statement), a parameter's name in the signature
    /// (not offset 0 of some file), a closure parameter's name.
    #[test]
    fn definition_on_local_lands_on_its_name() {
        let src = "module T\n\
                   func apply(g: (lang.i64) -> lang.i64) -> lang.i64 { g(1) }\n\
                   func f(n: lang.i64) -> lang.i64 {\n\
                   \x20   let x = n;\n\
                   \x20   apply({ (k) in lang.i64_add(k, x) })\n\
                   }\n";
        let mut c = Compiler::new();
        let path = "/tmp/def_local.ks";
        let f = c.set_source(path, src.into());
        c.build(f);
        let world = c.world();
        let root = c.root();
        let mut sources = Sources::default();
        sources.set_text(path.to_string(), src.to_string());
        let li = LineIndex::new(src.to_string());

        let definition_of = |use_at: usize| -> &str {
            let target = target_at(world, root, f, use_at).expect("target");
            assert!(
                matches!(target, Target::Local { .. }),
                "not a local at {use_at}"
            );
            let site = declaration_site(world, root, &target).expect("declared");
            let range = location(world, &sources, site.file, &site.span)
                .expect("location")
                .range;
            let (start, end) = (
                li.position_to_offset(range.start),
                li.position_to_offset(range.end),
            );
            assert!(start > 0, "a definition at the top of the file");
            &src[start..end]
        };
        let x_use = src.rfind("x)").unwrap();
        assert_eq!(definition_of(x_use), "x");
        let x_decl = src.find("let x").unwrap() + "let ".len();
        assert_eq!(&src[x_decl..x_decl + 1], "x");

        let n_use = src.find("= n;").unwrap() + "= ".len();
        assert_eq!(definition_of(n_use), "n");
        let k_use = src.find("(k, x)").unwrap() + 1;
        assert_eq!(definition_of(k_use), "k");

        // A local's own name is its definition.
        let target = target_at(world, root, f, x_decl).expect("declared here");
        let site = declaration_site(world, root, &target).unwrap();
        assert_eq!(site.span.start, x_decl);
    }
}
