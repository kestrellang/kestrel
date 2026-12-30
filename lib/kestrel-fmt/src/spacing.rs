//! Whether two words on one line have a space between them.

use kestrel_syntax_tree::{SyntaxKind as K, SyntaxToken};

use crate::{Word, in_string};

/// `None` to leave the gap as it is.
pub(crate) fn space(previous: &Word, word: &Word) -> Option<bool> {
    let (a, b) = (&previous.token, &word.token);
    if in_string(a) && in_string(b) && !starts_string(b) {
        return None;
    }
    if word.is_comment() || previous.is_comment() {
        // Comments may line up with those on other lines.
        return (previous.end() == word.start()).then_some(true);
    }
    Some(between(a, b))
}

/// The opening quote of an interpolated string inside nothing else.
fn starts_string(token: &SyntaxToken) -> bool {
    token.kind() == K::StringStart
        && token
            .parent()
            .and_then(|string| string.parent())
            .is_none_or(|n| n.ancestors().all(|n| n.kind() != K::ExprInterpolatedString))
}

fn between(a: &SyntaxToken, b: &SyntaxToken) -> bool {
    match (a.kind(), b.kind()) {
        (K::LBrace, K::RBrace) => false,
        // `60.. => x`: without the space it is `..=` and `>`.
        (K::DotDot, K::FatArrow | K::Equals | K::Less | K::RBrace) => true,
        (K::LParen | K::LBracket | K::Dot | K::At, _) => false,
        (_, K::RParen | K::RBracket | K::Comma | K::Semicolon | K::Colon) => false,
        (K::Comma | K::Semicolon | K::Colon, _) => true,
        // `T?`, `x!`, but `-> !`.
        (_, K::Question) => false,
        (_, K::Bang) if parent_kind(b) != Some(K::TyNever) => false,
        (_, _) if is_prefix(a) => false,
        (K::DotDot | K::DotDotLess | K::DotDotEquals, _) => false,
        (_, K::DotDot | K::DotDotLess | K::DotDotEquals | K::Dot) => !ends_value(a),
        (_, K::LParen | K::LBracket) => !is_list(b),
        _ => true,
    }
}

fn parent_kind(token: &SyntaxToken) -> Option<K> {
    token.parent().map(|n| n.kind())
}

/// An operator before its only operand: `-x`, `&T`.
fn is_prefix(token: &SyntaxToken) -> bool {
    matches!(token.kind(), K::Minus | K::Plus | K::Bang | K::Ampersand)
        && matches!(
            parent_kind(token),
            Some(
                K::ExprUnary
                    | K::TyRef
                    | K::TyMutRef
                    | K::LiteralPattern
                    | K::RangePattern
                    | K::RefBindingPattern
            )
        )
}

/// Whether a value or type can end with `token`, so a `.` after it is a
/// member of that and not the start of `.Case`.
fn ends_value(token: &SyntaxToken) -> bool {
    matches!(
        token.kind(),
        K::Identifier
            | K::Integer
            | K::Float
            | K::Char
            | K::String
            | K::RawString
            | K::StringEnd
            | K::Boolean
            | K::RParen
            | K::RBracket
            | K::RBrace
            | K::Question
            | K::Bang
    )
}

/// A bracket that opens the arguments or parameters of the name before it.
fn is_list(bracket: &SyntaxToken) -> bool {
    matches!(
        parent_kind(bracket),
        Some(
            K::ArgumentList
                | K::ParameterList
                | K::AttributeArgs
                | K::EnumCaseParameterList
                | K::EnumPattern
                | K::TypeParameterList
                | K::TypeArgumentList
        )
    )
}
