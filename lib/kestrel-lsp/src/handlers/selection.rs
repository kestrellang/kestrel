//! `textDocument/selectionRange`: what "expand selection" selects next, from
//! the word under the cursor out to the file, following the syntax tree.

use kestrel_syntax_tree::{SyntaxNode, SyntaxToken};
use rowan::TextRange;
use tower_lsp_server::ls_types::{SelectionRange, SelectionRangeParams};

use crate::position::LineIndex;
use crate::request::in_document;
use crate::semantic::file_cst;
use crate::server::SharedState;
use crate::syntax::token_at_offset;

pub async fn handle(
    state: SharedState,
    params: SelectionRangeParams,
) -> Option<Vec<SelectionRange>> {
    in_document(&state, &params.text_document.uri, move |cx| {
        let file = file_cst(cx.compiler, cx.file);
        let ranges = params.positions.iter().map(|position| {
            let steps = steps(&file, cx.offset(*position));
            nested(&steps, cx.line_index).unwrap_or(SelectionRange {
                range: tower_lsp_server::ls_types::Range::new(*position, *position),
                parent: None,
            })
        });
        Some(ranges.collect())
    })
    .await
}

/// The selections at `offset`, from the smallest, each larger than the last.
fn steps(file: &SyntaxNode, offset: usize) -> Vec<TextRange> {
    let Some(token) = token_at_offset(file, offset) else {
        return Vec::new();
    };
    let own = (!token.kind().is_trivia()).then(|| token.text_range());
    let around = token.parent_ancestors().filter_map(|n| code_range(&n));
    let mut steps: Vec<TextRange> = own.into_iter().chain(around).collect();
    steps.push(file.text_range());
    // Many nodes wrap a single one, and a comment's node may start after it.
    let at = token.text_range();
    steps.retain(|range| range.contains_range(at) || range.contains(at.start()));
    steps.dedup();
    steps
}

/// A node without the whitespace and comments the parser puts before it.
fn code_range(node: &SyntaxNode) -> Option<TextRange> {
    let mut code = node
        .descendants_with_tokens()
        .filter_map(|e| e.into_token())
        .filter(|t: &SyntaxToken| !t.kind().is_trivia());
    let first = code.next()?;
    let last = code.last().unwrap_or_else(|| first.clone());
    Some(first.text_range().cover(last.text_range()))
}

fn nested(steps: &[TextRange], index: &LineIndex) -> Option<SelectionRange> {
    steps.iter().rev().fold(None, |parent, range| {
        Some(SelectionRange {
            range: index.range_for(range.start().into(), range.end().into()),
            parent: parent.map(Box::new),
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    #[test]
    fn grows_from_the_word_to_the_file() {
        let source = "module T\n\nfunc f() {\n    g(a, b + 1);\n}\n";
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/selection.ks", source.into());
        c.build(file);
        let steps = steps(&file_cst(&c, file), source.find("b +").unwrap() + 1);
        let texts: Vec<&str> = steps
            .iter()
            .map(|r| &source[std::ops::Range::<usize>::from(*r)])
            .collect();
        for expected in ["b", "b + 1", "g(a, b + 1)", source] {
            assert!(texts.contains(&expected), "{expected:?} not in {texts:?}");
        }
        assert!(texts.windows(2).all(|w| w[0].len() < w[1].len()));
    }
}
