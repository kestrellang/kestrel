//! How far each line is indented.
//!
//! A line starts either an *item* (a statement, a declaration, an argument, a
//! match arm: a child of whatever the innermost open bracket belongs to) or
//! continues one. An item goes one level in from the line that opened the
//! bracket. A continuation keeps its distance from the line its item starts
//! on, so what the author lined up stays lined up, but is at least one level
//! in.

use kestrel_syntax_tree::{SyntaxElement, SyntaxKind as K, SyntaxNode, SyntaxToken};

use crate::{Word, in_string};

const LEVEL: usize = 4;

pub(crate) fn is_opener(kind: K) -> bool {
    matches!(kind, K::LBrace | K::LParen | K::LBracket)
}

pub(crate) fn is_closer(kind: K) -> bool {
    matches!(kind, K::RBrace | K::RParen | K::RBracket)
}

/// A line's indentation as written and as it will be.
#[derive(Clone, Copy, Default)]
struct Line {
    written: usize,
    formatted: usize,
}

/// An open bracket.
struct Block {
    opener: SyntaxToken,
    /// The indentation of the line it belongs to, where its closer returns.
    base: usize,
    /// The line the item being read starts on.
    item: Line,
    /// Something follows the opener on its line (`f(a,`), so the lines below
    /// line up with that instead of going one level in.
    aligned: bool,
}

/// The indentation of each word that starts a line. `None` for the others,
/// and for one inside a string.
pub(crate) fn indents(source: &str, words: &[Word]) -> Vec<Option<usize>> {
    let mut indents = vec![None; words.len()];
    // The line each word is on, to find where a construct started.
    let mut lines: Vec<Line> = Vec::with_capacity(words.len());
    let mut blocks: Vec<Block> = Vec::new();
    let mut top_level = Line::default();

    for (i, word) in words.iter().enumerate() {
        let token = &word.token;
        let starts_line = i == 0 || word.newlines > 0;
        // A comment is laid out like what it is about: the next code.
        let code_at = (i..words.len()).find(|&at| !words[at].is_comment());
        let code = code_at.map(|at| &words[at]);
        let block = blocks.last();
        let starts_item = code_at.is_none_or(|at| starts_item(words, at, block));

        let mut line = lines.last().copied().unwrap_or_default();
        if starts_line {
            let item = block.map_or(top_level, |b| b.item);
            let written = written_indent(source, word.start());
            let formatted = match block {
                _ if in_string(token) && token.kind() != K::StringStart => written,
                Some(block) if is_closer(token.kind()) => block.base,
                Some(block) if !block.aligned && starts_item => block.base + LEVEL,
                // The comment after the last item.
                Some(block) if code.is_some_and(|c| is_closer(c.token.kind())) => {
                    block.base + LEVEL
                },
                None if starts_item => 0,
                _ if code_at.is_some_and(|at| is_level(words, at)) => item.formatted,
                _ => {
                    // Inside `(` or `[` the bracket already sets it apart.
                    let in_list = block.is_some_and(|b| b.opener.kind() != K::LBrace);
                    let may_be_level = in_list
                        || code_at.is_some_and(|at| is_else(words, at) || is_operand(words, at));
                    let distance = written.saturating_sub(item.written);
                    item.formatted + distance.max(if may_be_level { 0 } else { LEVEL })
                },
            };
            line = Line { written, formatted };
            if !(in_string(token) && token.kind() != K::StringStart) {
                indents[i] = Some(formatted);
            }
        }
        lines.push(line);

        if word.is_comment() {
            continue;
        }
        if starts_item {
            match blocks.last_mut() {
                // Aligned lines are all measured from the first.
                Some(block) if block.aligned => {},
                Some(block) => block.item = line,
                None => top_level = line,
            }
        }
        if is_opener(token.kind()) {
            let owner = construct_start(token);
            let base = words[..=i]
                .iter()
                .rposition(|w| w.token == owner)
                .map_or(line, |at| lines[at]);
            blocks.push(Block {
                opener: token.clone(),
                base: base.formatted,
                item: line,
                aligned: token.kind() != K::LBrace
                    && words
                        .get(i + 1)
                        .is_some_and(|next| next.newlines == 0 && !next.is_comment()),
            });
        } else if is_closer(token.kind()) {
            blocks.pop();
        }
    }
    indents
}

/// The columns before `offset` on its line.
fn written_indent(source: &str, offset: usize) -> usize {
    let start = source[..offset].rfind('\n').map_or(0, |at| at + 1);
    source[start..offset]
        .chars()
        .map(|c| if c == '\t' { LEVEL } else { 1 })
        .sum()
}

/// Whether `words[at]` is the first of an item of `block` (of the file,
/// without one).
fn starts_item(words: &[Word], at: usize, block: Option<&Block>) -> bool {
    let token = &words[at].token;
    let owner = block.and_then(|b| b.opener.parent());
    let owns = |node: Option<SyntaxNode>| match (&owner, node) {
        (Some(owner), Some(node)) => *owner == node,
        (None, Some(node)) => node.parent().is_none(),
        (_, None) => false,
    };
    // The comma before an item is part of its node.
    if let Some(previous) = previous_code(words, at) {
        let parent = previous.parent();
        let separates = matches!(previous.kind(), K::Comma | K::Semicolon)
            && (owns(parent.clone()) || owns(parent.and_then(|p| p.parent())));
        if separates || block.is_some_and(|b| b.opener == *previous) {
            return true;
        }
    }
    let outermost = token
        .parent_ancestors()
        .take_while(|n| n.parent().is_some() && first_code(n).as_ref() == Some(token))
        .last();
    match outermost {
        Some(node) => owns(node.parent()),
        None => owns(token.parent()),
    }
}

/// Whether a line that continues an item starts level with it: the
/// declaration under its attributes, or an opening brace.
fn is_level(words: &[Word], at: usize) -> bool {
    let token = &words[at].token;
    if token.kind() == K::LBrace {
        return token.parent().is_some_and(|n| n.kind() != K::ExprClosure);
    }
    let attribute = previous_code(words, at)
        .and_then(|p| p.parent_ancestors().find(|n| n.kind() == K::Attribute));
    attribute.is_some_and(|n| !n.text_range().contains_range(token.text_range()))
}

/// Whether `words[at]` is an `else` after the block it is the other half of.
fn is_else(words: &[Word], at: usize) -> bool {
    words[at].token.kind() == K::Else
        && previous_code(words, at).is_some_and(|p| p.kind() == K::RBrace)
}

/// Whether `words[at]` is the next operand of an expression that has its
/// first on a line of its own, as the pieces of a long string do.
fn is_operand(words: &[Word], at: usize) -> bool {
    let Some(operator) = previous_code(words, at) else {
        return false;
    };
    let is_binary = |n: &SyntaxNode| n.kind() == K::ExprBinary;
    if !operator.parent().is_some_and(|n| is_binary(&n)) {
        return false;
    }
    let expression = operator
        .parent_ancestors()
        .take_while(|n| matches!(n.kind(), K::ExprBinary | K::Expression))
        .last();
    let first = expression.and_then(|n| first_code(&n));
    first.is_some_and(|first| {
        let word = words[..at].iter().rfind(|w| w.token == first);
        word.is_some_and(|w| w.newlines > 0)
    })
}

/// The token whose line the bracket's contents are measured from: the start
/// of the declaration, `if` or `match` whose body it opens, else the bracket.
fn construct_start(opener: &SyntaxToken) -> SyntaxToken {
    let itself = || opener.clone();
    if opener.kind() != K::LBrace {
        return itself();
    }
    // Out of the body and whatever wraps it, to what comes before.
    let construct = opener
        .parent_ancestors()
        .find(|n| first_code(n).as_ref() != Some(opener));
    let is_closure = opener.parent().is_some_and(|n| n.kind() == K::ExprClosure);
    // An arm's block is parsed as a closure without parameters.
    match construct {
        Some(node) if !is_closure || node.kind() == K::MatchArm => {
            first_code(&node).unwrap_or_else(itself)
        },
        _ => itself(),
    }
}

fn is_code(token: &SyntaxToken) -> bool {
    !token.kind().is_trivia()
}

fn first_code(node: &SyntaxNode) -> Option<SyntaxToken> {
    node.descendants_with_tokens()
        .filter_map(SyntaxElement::into_token)
        .find(is_code)
}

/// The word before `words[at]`, past comments. (`SyntaxToken::prev_token`
/// stops at an empty node, such as a `Visibility` nobody wrote.)
fn previous_code(words: &[Word], at: usize) -> Option<&SyntaxToken> {
    let before = words[..at].iter().rev();
    before.map(|w| &w.token).find(|t| is_code(t))
}
