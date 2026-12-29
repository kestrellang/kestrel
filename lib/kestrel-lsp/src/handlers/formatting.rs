//! `textDocument/formatting` and `textDocument/rangeFormatting`: what
//! `kestrel fmt` does, as edits. A document with a syntax error is left alone.

use std::ops::Range;

use tower_lsp_server::ls_types::{self as lsp, TextEdit, Uri};

use crate::position::LineIndex;
use crate::request::in_document;
use crate::server::SharedState;

/// The edits that format the document, or the lines `range` touches. The
/// client's tab size is not consulted: there is one Kestrel layout.
pub async fn handle(
    state: SharedState,
    uri: Uri,
    range: Option<lsp::Range>,
) -> Option<Vec<TextEdit>> {
    // On the compiler's thread for its stack: nested source parses deeply.
    in_document(&state, &uri, move |cx| {
        let within = range.map(|r| cx.offset(r.start)..cx.offset(r.end));
        text_edits(cx.line_index, within)
    })
    .await
}

fn text_edits(index: &LineIndex, within: Option<Range<usize>>) -> Option<Vec<TextEdit>> {
    let edits = kestrel_fmt::edits(index.text()).ok()?;
    // The whitespace before a line belongs to the line.
    let is_wanted = |edit: &kestrel_fmt::Edit| {
        within
            .as_ref()
            .is_none_or(|w| edit.range.end >= w.start && edit.range.end <= w.end)
    };
    let edits = edits.into_iter().filter(is_wanted).map(|edit| TextEdit {
        range: index.range_for(edit.range.start, edit.range.end),
        new_text: edit.new_text,
    });
    Some(edits.collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOURCE: &str = "module T\nfunc f() {\na( 1);\nb( 2);\n}\n";

    #[test]
    fn a_range_formats_only_its_lines() {
        let index = LineIndex::new(SOURCE);
        let start = SOURCE.find("b(").unwrap();
        let edits = text_edits(&index, Some(start..start + 6)).unwrap();
        assert_eq!(edits.len(), 2);
        assert!(edits.iter().all(|e| e.range.end.line == 3));
    }

    #[test]
    fn a_syntax_error_gives_no_edits() {
        assert_eq!(text_edits(&LineIndex::new("module T\nfunc ("), None), None);
    }
}
