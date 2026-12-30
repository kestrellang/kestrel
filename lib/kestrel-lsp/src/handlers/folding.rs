//! `textDocument/foldingRange`: brackets, comments, long strings and the
//! block of imports, wherever they span lines.

use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode, SyntaxToken};
use tower_lsp_server::ls_types::{FoldingRange, FoldingRangeKind, FoldingRangeParams};

use crate::position::LineIndex;
use crate::request::in_document;
use crate::semantic::file_cst;
use crate::server::SharedState;

pub async fn handle(state: SharedState, params: FoldingRangeParams) -> Option<Vec<FoldingRange>> {
    in_document(&state, &params.text_document.uri, move |cx| {
        Some(ranges(&file_cst(cx.compiler, cx.file), cx.line_index))
    })
    .await
}

fn ranges(file: &SyntaxNode, index: &LineIndex) -> Vec<FoldingRange> {
    let mut folds = Folds {
        index,
        out: Vec::new(),
    };
    folds.brackets(file);
    folds.comments_and_strings(file);
    folds.imports(file);
    folds.out.sort_by_key(|f| (f.start_line, f.end_line));
    // `f({` opens two brackets on one line, and a line folds only one way:
    // keep the outermost.
    folds.out.reverse();
    folds.out.dedup_by_key(|f| f.start_line);
    folds.out.reverse();
    folds.out
}

struct Folds<'a> {
    index: &'a LineIndex,
    out: Vec<FoldingRange>,
}

impl Folds<'_> {
    fn line(&self, offset: rowan::TextSize) -> u32 {
        self.index.offset_to_position(offset.into()).line
    }

    /// Fold the lines after `first` up to and including `last`.
    fn add(&mut self, first: u32, last: u32, kind: Option<FoldingRangeKind>) {
        if first < last {
            self.out.push(FoldingRange {
                start_line: first,
                end_line: last,
                kind,
                ..Default::default()
            });
        }
    }

    fn brackets(&mut self, file: &SyntaxNode) {
        let mut open: Vec<SyntaxToken> = Vec::new();
        for token in tokens(file) {
            if closer(token.kind()).is_some() {
                open.push(token);
                continue;
            }
            // Unclosed brackets inside this pair (the code is being typed)
            // don't fold.
            let opener = open
                .iter()
                .rposition(|o| closer(o.kind()) == Some(token.kind()));
            let Some(at) = opener else { continue };
            let first = self.line(open[at].text_range().start());
            let last = self.line(token.text_range().start());
            // The line with the closing bracket stays in view.
            self.add(first, last.saturating_sub(1), None);
            open.truncate(at);
        }
    }

    fn comments_and_strings(&mut self, file: &SyntaxNode) {
        // The lines of the run of `//` comments being read.
        let mut run: Option<(u32, u32)> = None;
        for token in tokens(file) {
            let first = self.line(token.text_range().start());
            let last = self.line(token.text_range().end());
            match token.kind() {
                K::Whitespace | K::Newline => {},
                K::LineComment => match &mut run {
                    Some((_, end)) if *end + 1 == first => *end = first,
                    _ => {
                        self.end_comment(run.replace((first, first)));
                    },
                },
                K::BlockComment => self.add(first, last, Some(FoldingRangeKind::Comment)),
                kind => {
                    self.end_comment(run.take());
                    if matches!(kind, K::String | K::RawString) {
                        self.add(first, last.saturating_sub(1), None);
                    }
                },
            }
        }
        self.end_comment(run);
    }

    fn end_comment(&mut self, run: Option<(u32, u32)>) {
        if let Some((first, last)) = run {
            self.add(first, last, Some(FoldingRangeKind::Comment));
        }
    }

    fn imports(&mut self, file: &SyntaxNode) {
        let mut lines = file
            .children()
            .filter(|n| n.kind() == K::ImportDeclaration)
            .filter_map(|n| {
                // The node starts at the line break before it.
                let start = n
                    .descendants_with_tokens()
                    .filter_map(|e| e.into_token())
                    .find(|t| !t.kind().is_trivia())?;
                Some((start.text_range().start(), n.text_range().end()))
            });
        let Some((start, end)) = lines.next() else {
            return;
        };
        let end = lines.last().map_or(end, |(_, end)| end);
        self.add(
            self.line(start),
            self.line(end),
            Some(FoldingRangeKind::Imports),
        );
    }
}

fn tokens(file: &SyntaxNode) -> impl Iterator<Item = SyntaxToken> {
    file.descendants_with_tokens()
        .filter_map(|e| e.into_token())
}

fn closer(kind: K) -> Option<K> {
    match kind {
        K::LBrace => Some(K::RBrace),
        K::LBracket => Some(K::RBracket),
        K::LParen => Some(K::RParen),
        // A string with interpolation is a run of tokens.
        K::StringStart => Some(K::StringEnd),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    fn folds(source: &str) -> Vec<(u32, u32, Option<FoldingRangeKind>)> {
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/folds.ks", source.into());
        c.build(file);
        ranges(&file_cst(&c, file), &LineIndex::new(source))
            .into_iter()
            .map(|f| (f.start_line, f.end_line, f.kind))
            .collect()
    }

    #[test]
    fn brackets_keep_their_closing_line() {
        let source = "module T\nfunc f() {\n    g(\n        1\n    );\n}\nfunc h() {}\n";
        assert_eq!(folds(source), [(1, 4, None), (2, 3, None)]);
    }

    #[test]
    fn imports_and_comments() {
        let source = "// One\n// two.\nmodule T\n\nimport a.b\nimport a.c\n\n/// Doc.\nfunc f() {}\n/* x\n y */\n";
        assert_eq!(
            folds(source),
            [
                (0, 1, Some(FoldingRangeKind::Comment)),
                (4, 5, Some(FoldingRangeKind::Imports)),
                (9, 10, Some(FoldingRangeKind::Comment)),
            ]
        );
    }

    #[test]
    fn long_strings() {
        let source = "module T\nfunc f() {\n    g(\"\"\"\n a\n b\n\"\"\");\n    g(\"\"\"\n \\(1)\n b\n\"\"\")\n}\n";
        assert_eq!(folds(source), [(1, 9, None), (2, 4, None), (6, 8, None)]);
    }

    #[test]
    fn half_typed_code_still_folds() {
        let source = "module T\nfunc f() {\n    g(1\n}\nfunc h() {\n    1\n}\n";
        assert!(folds(source).contains(&(4, 5, None)));
    }
}
