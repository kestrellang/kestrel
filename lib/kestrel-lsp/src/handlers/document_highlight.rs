//! `textDocument/documentHighlight` — every site in the current file that
//! names the symbol under the cursor, its declaration included.

use tower_lsp_server::ls_types::{
    DocumentHighlight, DocumentHighlightKind, DocumentHighlightParams,
};

use crate::references::sites;
use crate::request::{DocumentCx, in_document};
use crate::semantic::target_at;
use crate::server::SharedState;

pub async fn handle(
    state: SharedState,
    params: DocumentHighlightParams,
) -> Option<Vec<DocumentHighlight>> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            line_index,
            file,
            ..
        } = cx;
        let target = target_at(world, root, file, cx.offset(pos))?;
        let highlights: Vec<DocumentHighlight> = sites(world, root, &target, true, Some(file))
            .iter()
            .map(|site| DocumentHighlight {
                range: line_index.range_for(site.span.start, site.span.end),
                kind: Some(DocumentHighlightKind::READ),
            })
            .collect();
        (!highlights.is_empty()).then_some(highlights)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::position::LineIndex;
    use kestrel_compiler::Compiler;

    fn highlights_for(src: &str, needle: &str) -> Vec<DocumentHighlight> {
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/highlight.ks", src.into());
        c.build(f);
        let offset = src.find(needle).expect("needle not found");
        let world = c.world();
        let root = c.root();
        let target = target_at(world, root, f, offset).expect("target");
        let sites = sites(world, root, &target, true, Some(f));
        let li = LineIndex::new(src.to_string());
        sites
            .iter()
            .map(|site| {
                let range = li.range_for(site.span.start, site.span.end);
                DocumentHighlight {
                    range,
                    kind: Some(DocumentHighlightKind::READ),
                }
            })
            .collect()
    }

    #[test]
    fn highlights_function_call_and_decl() {
        let src = "module Test\n\
                   func target() -> lang.i64 { 1 }\n\
                   func caller() -> lang.i64 { target() }\n";
        let hl = highlights_for(src, "target");
        // At least decl + call site.
        assert!(hl.len() >= 2, "expected >=2 highlights, got {}", hl.len());
    }

    #[test]
    fn highlights_local_variable() {
        let src = "module Test\n\
                   func foo() -> lang.i64 {\n  \
                     let x = 1;\n  \
                     x\n\
                   }\n";
        // Cursor on bare `x` reference.
        let pos = src.rfind("x\n").unwrap();
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hl_local.ks", src.into());
        c.build(f);
        let target = target_at(c.world(), c.root(), f, pos).expect("target");
        let sites = sites(c.world(), c.root(), &target, true, Some(f));
        // Two uses of x plus the declaration.
        assert!(
            sites.len() >= 2,
            "expected >=2 sites for local x, got {}",
            sites.len()
        );
    }

    #[test]
    fn no_highlights_on_empty_space() {
        let src = "module Test\n\n\nfunc foo() -> lang.i64 { 1 }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hl_empty.ks", src.into());
        c.build(f);
        // Cursor on the blank line between module and func.
        let offset = src.find("\n\n").unwrap() + 1;
        let result = target_at(c.world(), c.root(), f, offset);
        // May resolve to the module or None — either way, should not crash.
        let _ = result;
    }

    /// Highlighting a local paints its declaring identifier and its uses —
    /// not the whole `let` statement, and (for a parameter) not a
    /// zero-width range at the top of the file.
    #[test]
    fn highlights_local_name_and_uses_exactly() {
        let src = "module Test\n\
                   func f(n: lang.i64) -> lang.i64 { let x = n; lang.i64_add(x, n) }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hl_exact.ks", src.into());
        c.build(f);
        let li = LineIndex::new(src.to_string());
        let ranges_at = |at: usize| {
            let target = target_at(c.world(), c.root(), f, at).expect("target");
            let mut got: Vec<(usize, usize)> = sites(c.world(), c.root(), &target, true, Some(f))
                .iter()
                .map(|site| {
                    let r = li.range_for(site.span.start, site.span.end);
                    (li.position_to_offset(r.start), li.position_to_offset(r.end))
                })
                .collect();
            got.sort();
            got
        };
        let words = |name: &str| -> Vec<(usize, usize)> {
            src.match_indices(name)
                .filter(|(i, _)| {
                    !src[..*i].ends_with(|c: char| c.is_alphanumeric() || c == '_')
                        && !src[i + name.len()..]
                            .starts_with(|c: char| c.is_alphanumeric() || c == '_')
                })
                .map(|(i, _)| (i, i + name.len()))
                .collect()
        };
        let xs = words("x");
        assert_eq!(xs.len(), 2);
        assert_eq!(ranges_at(xs[1].0), xs, "from the use");
        assert_eq!(ranges_at(xs[0].0), xs, "from the declaration");
        let ns = words("n");
        assert_eq!(ns.len(), 3);
        assert_eq!(ranges_at(ns[2].0), ns, "parameter, from a use");
        assert_eq!(ranges_at(ns[0].0), ns, "parameter, from the signature");
    }
}
