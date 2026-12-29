//! Formats Kestrel source: indentation, the spaces between tokens, and blank
//! lines.
//!
//! The line breaks stay where the author put them. Everything else about the
//! layout follows from the syntax tree, so formatting changes only whitespace
//! (and the spaces at the end of a comment), and formatting twice changes
//! nothing more.
//!
//! See `docs/architecture.md`.

mod indent;
mod spacing;

use std::ops::Range;

use kestrel_parser::parse_source_file_from_source;
use kestrel_span::Span;
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode, SyntaxToken};

/// Why a file was left alone.
#[derive(Debug)]
pub enum FormatError {
    /// It doesn't parse, so its structure is a guess. `at` is the offset of
    /// the first error.
    Syntax { message: String, at: usize },
    /// Formatting it would have changed what it says. A bug in the formatter.
    Changed,
}

impl std::fmt::Display for FormatError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FormatError::Syntax { message, .. } => {
                write!(f, "it has a syntax error: {message}")
            },
            FormatError::Changed => write!(
                f,
                "formatting it would change its meaning; please report this as a bug"
            ),
        }
    }
}

impl std::error::Error for FormatError {}

/// A replacement of some whitespace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edit {
    pub range: Range<usize>,
    pub new_text: String,
}

/// `source`, formatted.
pub fn format(source: &str) -> Result<String, FormatError> {
    let edits = edits(source)?;
    Ok(apply(source, &edits))
}

/// The changes that format `source`, in order: one for each gap between
/// tokens that isn't right yet.
pub fn edits(source: &str) -> Result<Vec<Edit>, FormatError> {
    let tree = parse(source)?;
    let edits = layout(source, &tree);
    if edits.is_empty() {
        return Ok(edits);
    }
    match parse(&apply(source, &edits)) {
        Ok(formatted) if same_code(&tree, &formatted) => Ok(edits),
        _ => Err(FormatError::Changed),
    }
}

fn apply(source: &str, edits: &[Edit]) -> String {
    let mut out = String::with_capacity(source.len());
    let mut copied = 0;
    for edit in edits {
        out.push_str(&source[copied..edit.range.start]);
        out.push_str(&edit.new_text);
        copied = edit.range.end;
    }
    out.push_str(&source[copied..]);
    out
}

fn parse(source: &str) -> Result<SyntaxNode, FormatError> {
    let syntax = |message: String, span: Option<Span>| {
        let at = span.map_or(0, |span| span.range().start);
        FormatError::Syntax { message, at }
    };
    let tokens = kestrel_lexer::lex(source, 0)
        .map(|token| token.map(|t| (t.value, t.span)))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| {
            let message = if source[e.span.range()].starts_with("/*") {
                "a comment that is never closed"
            } else {
                "an unexpected character"
            };
            syntax(message.into(), Some(e.span))
        })?;
    let parsed = parse_source_file_from_source(source, tokens.into_iter());
    if let Some(error) = parsed.errors.first() {
        return Err(syntax(error.message.clone(), error.span.clone()));
    }
    Ok(parsed.tree())
}

/// Whether two trees differ in nothing but whitespace.
fn same_code(a: &SyntaxNode, b: &SyntaxNode) -> bool {
    let code = |tree: &SyntaxNode| {
        tree.descendants_with_tokens()
            .filter(|e| !matches!(e.kind(), K::Whitespace | K::Newline))
            .map(|e| {
                (
                    e.kind(),
                    e.as_token().map(|t| t.text().trim_end().to_string()),
                )
            })
            .collect::<Vec<_>>()
    };
    code(a) == code(b)
}

/// A token that is not whitespace, with the whitespace before it.
struct Word {
    token: SyntaxToken,
    /// Newlines between the previous word and this one. The first word of a
    /// file is on a new line without one.
    newlines: usize,
    /// Where the previous word ends.
    gap_start: usize,
}

impl Word {
    fn start(&self) -> usize {
        self.token.text_range().start().into()
    }

    fn end(&self) -> usize {
        // A line comment keeps no spaces at its end.
        let text = self.token.text();
        let kept = if self.token.kind() == K::LineComment {
            text.trim_end().len()
        } else {
            text.len()
        };
        self.start() + kept
    }

    fn is_comment(&self) -> bool {
        matches!(self.token.kind(), K::LineComment | K::BlockComment)
    }
}

fn words(source: &str, tree: &SyntaxNode) -> Vec<Word> {
    let mut words: Vec<Word> = Vec::new();
    let tokens = tree
        .descendants_with_tokens()
        .filter_map(|e| e.into_token());
    for token in tokens.filter(|t| !matches!(t.kind(), K::Whitespace | K::Newline)) {
        let gap_start = words.last().map_or(0, Word::end);
        let start = usize::from(token.text_range().start());
        words.push(Word {
            newlines: source[gap_start..start].matches('\n').count(),
            gap_start,
            token,
        });
    }
    words
}

fn layout(source: &str, tree: &SyntaxNode) -> Vec<Edit> {
    let words = words(source, tree);
    let indents = indent::indents(source, &words);
    let newline = if source.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };

    let mut edits = Vec::new();
    let mut set = |range: Range<usize>, new_text: String| {
        if source[range.clone()] != new_text {
            edits.push(Edit { range, new_text });
        }
    };
    for (i, word) in words.iter().enumerate() {
        let previous = i.checked_sub(1).map(|i| &words[i]);
        let gap = word.gap_start..word.start();
        let new_text = match (previous, word.newlines) {
            (None, _) => String::new(),
            (Some(previous), 0) => match spacing::space(previous, word) {
                Some(true) => " ".into(),
                Some(false) => String::new(),
                None => continue,
            },
            (Some(previous), newlines) => {
                let Some(indent) = indents[i] else {
                    continue;
                };
                let lines = if newlines > 1 && !hugs(previous, word) {
                    2
                } else {
                    1
                };
                newline.repeat(lines) + &" ".repeat(indent)
            },
        };
        set(gap, new_text);
    }
    if let Some(last) = words.last() {
        set(last.end()..source.len(), newline.into());
    }
    edits
}

/// Whether no blank line belongs between two words: at the edges of a block.
fn hugs(previous: &Word, word: &Word) -> bool {
    indent::is_opener(previous.token.kind()) || indent::is_closer(word.token.kind())
}

/// Whether `token` is part of an interpolated string, whose holes are left as
/// written: a break in one is easy to misread as part of the text.
fn in_string(token: &SyntaxToken) -> bool {
    token
        .parent_ancestors()
        .any(|n| n.kind() == K::ExprInterpolatedString)
}

#[cfg(test)]
mod tests;
