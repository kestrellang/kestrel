//! `textDocument/semanticTokens/full` — colouring by meaning.
//!
//! An identifier is coloured by what it resolves to ([`FileNames`]); a name
//! that does not resolve is left to the editor's grammar, never guessed from
//! its spelling. Every other token is coloured by its class, which the lexer
//! defines.

use std::collections::HashMap;

use kestrel_ast_builder::attrs::UseRestrictionOf;
use kestrel_ast_builder::{FieldMutability, FileId, NodeKind, Static, StdlibSource};
use kestrel_hecs::{Entity, World};
use kestrel_hir::res::LocalId;
use kestrel_lexer::{SpannedToken, TokenClass};
use kestrel_syntax_tree::{SyntaxKind, SyntaxToken};
use tower_lsp_server::ls_types::{
    SemanticToken, SemanticTokenModifier, SemanticTokenType, SemanticTokens, SemanticTokensParams,
    SemanticTokensResult,
};

use crate::names::{FileNames, Role};
use crate::position::LineIndex;
use crate::request::{DocumentCx, in_document};
use crate::semantic::{Target, lowered_body};
use crate::server::SharedState;

/// The token types and modifiers a client is told about. The wire format
/// refers to them by position, so [`Style`] names each by its constant and
/// looks the position up here.
pub const TYPES: &[SemanticTokenType] = &[
    SemanticTokenType::KEYWORD,
    SemanticTokenType::TYPE,
    SemanticTokenType::STRUCT,
    SemanticTokenType::ENUM,
    SemanticTokenType::INTERFACE,
    SemanticTokenType::TYPE_PARAMETER,
    SemanticTokenType::FUNCTION,
    SemanticTokenType::METHOD,
    SemanticTokenType::VARIABLE,
    SemanticTokenType::PARAMETER,
    SemanticTokenType::PROPERTY,
    SemanticTokenType::ENUM_MEMBER,
    SemanticTokenType::NAMESPACE,
    SemanticTokenType::DECORATOR,
    SemanticTokenType::COMMENT,
    SemanticTokenType::STRING,
    SemanticTokenType::NUMBER,
    SemanticTokenType::OPERATOR,
];

pub const MODIFIERS: &[SemanticTokenModifier] = &[
    SemanticTokenModifier::DECLARATION,
    SemanticTokenModifier::READONLY,
    SemanticTokenModifier::STATIC,
    SemanticTokenModifier::DEPRECATED,
    SemanticTokenModifier::DEFAULT_LIBRARY,
];

/// How one token is coloured.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Style {
    kind: SemanticTokenType,
    modifiers: Vec<SemanticTokenModifier>,
}

impl Style {
    fn of(kind: SemanticTokenType) -> Self {
        Style {
            kind,
            modifiers: Vec::new(),
        }
    }

    fn with(mut self, modifier: SemanticTokenModifier, applies: bool) -> Self {
        if applies {
            self.modifiers.push(modifier);
        }
        self
    }

    fn type_index(&self) -> u32 {
        position_in(TYPES, &self.kind)
    }

    fn modifier_bits(&self) -> u32 {
        self.modifiers
            .iter()
            .map(|m| 1 << position_in(MODIFIERS, m))
            .sum()
    }
}

fn position_in<T: PartialEq>(legend: &[T], item: &T) -> u32 {
    let index = legend.iter().position(|t| t == item);
    index.expect("every style is in the legend") as u32
}

pub async fn handle(
    state: SharedState,
    params: SemanticTokensParams,
) -> Option<SemanticTokensResult> {
    let uri = params.text_document.uri;
    let data = in_document(&state, &uri, move |cx| {
        let DocumentCx {
            compiler,
            world,
            root,
            line_index,
            file,
            ..
        } = cx;
        let names = FileNames::new(world, root, file)?;
        let styles = identifier_styles(world, root, &names);
        Some(encode(&compiler.lex(file), line_index, &styles))
    })
    .await?;

    Some(SemanticTokensResult::Tokens(SemanticTokens {
        result_id: None,
        data,
    }))
}

/// The style of each identifier that has one, by its start.
fn identifier_styles(world: &World, root: Entity, names: &FileNames<'_>) -> HashMap<usize, Style> {
    names
        .identifiers()
        .filter_map(|token| {
            let style = identifier_style(world, root, names, &token)?;
            Some((token.text_range().start().into(), style))
        })
        .collect()
}

fn identifier_style(
    world: &World,
    root: Entity,
    names: &FileNames<'_>,
    token: &SyntaxToken,
) -> Option<Style> {
    // `self` and `Self` lex as identifiers and can never be declared.
    if matches!(token.text(), "self" | "Self") {
        return Some(Style::of(SemanticTokenType::KEYWORD));
    }
    Some(match names.role(token) {
        Role::Symbol(Target::Entity(entity)) => entity_style(world, entity)?.with(
            SemanticTokenModifier::DECLARATION,
            declares(names, token, entity),
        ),
        Role::Symbol(Target::Local { body, id }) => local_style(world, root, body, id)?,
        Role::Overloaded => Style::of(SemanticTokenType::FUNCTION),
        Role::Label | Role::Parameter => Style::of(SemanticTokenType::PARAMETER),
        Role::Attribute => Style::of(SemanticTokenType::DECORATOR),
        Role::AttributeArgument => Style::of(SemanticTokenType::ENUM_MEMBER),
        Role::Keyword => Style::of(SemanticTokenType::KEYWORD),
        Role::Unresolved => return None,
    })
}

/// Whether `token` is the name in `entity`'s own declaration.
fn declares(names: &FileNames<'_>, token: &SyntaxToken, entity: Entity) -> bool {
    token
        .parent()
        .and_then(|name| name.parent())
        .is_some_and(|decl| names.decl(&decl) == Some(entity))
}

fn entity_style(world: &World, entity: Entity) -> Option<Style> {
    let in_type = world.parent_of(entity).is_some_and(|p| {
        world
            .get::<NodeKind>(p)
            .is_some_and(NodeKind::is_type_scope)
    });
    let kind = match world.get::<NodeKind>(entity)? {
        NodeKind::Struct => SemanticTokenType::STRUCT,
        NodeKind::Enum => SemanticTokenType::ENUM,
        NodeKind::Protocol => SemanticTokenType::INTERFACE,
        NodeKind::TypeParameter => SemanticTokenType::TYPE_PARAMETER,
        NodeKind::TypeAlias | NodeKind::Extension => SemanticTokenType::TYPE,
        NodeKind::Function | NodeKind::Subscript | NodeKind::Initializer | NodeKind::Deinit
            if in_type =>
        {
            SemanticTokenType::METHOD
        },
        NodeKind::Function | NodeKind::Subscript | NodeKind::Initializer | NodeKind::Deinit => {
            SemanticTokenType::FUNCTION
        },
        NodeKind::Field if in_type => SemanticTokenType::PROPERTY,
        NodeKind::Field | NodeKind::ParamDefault => SemanticTokenType::VARIABLE,
        NodeKind::Setter | NodeKind::RefAccessor => SemanticTokenType::PROPERTY,
        NodeKind::EnumCase => SemanticTokenType::ENUM_MEMBER,
        NodeKind::Module | NodeKind::Import => SemanticTokenType::NAMESPACE,
    };
    let deprecated = world
        .query_context()
        .query(UseRestrictionOf { entity })
        .is_some();
    let from_std = world
        .get::<FileId>(entity)
        .is_some_and(|file| world.has::<StdlibSource>(file.0));
    let read_only = world.get::<FieldMutability>(entity) == Some(&FieldMutability::Let);
    Some(
        Style::of(kind)
            .with(SemanticTokenModifier::READONLY, read_only)
            .with(SemanticTokenModifier::STATIC, world.has::<Static>(entity))
            .with(SemanticTokenModifier::DEPRECATED, deprecated)
            .with(SemanticTokenModifier::DEFAULT_LIBRARY, from_std),
    )
}

fn local_style(world: &World, root: Entity, body: Entity, id: LocalId) -> Option<Style> {
    let lowered = lowered_body(world, root, body)?;
    let is_parameter = lowered.source_map.local_source(id).is_some_and(|source| {
        kestrel_ast_builder::syntax::resolve(world, body, &source.binding).is_some_and(|node| {
            node.ancestors()
                .any(|n| matches!(n.kind(), SyntaxKind::Parameter | SyntaxKind::ClosureParam))
        })
    });
    let kind = if is_parameter {
        SemanticTokenType::PARAMETER
    } else {
        SemanticTokenType::VARIABLE
    };
    let read_only = !lowered.body.locals[id].is_mut;
    Some(Style::of(kind).with(SemanticTokenModifier::READONLY, read_only))
}

fn class_style(token: &SpannedToken) -> Option<Style> {
    // `@` is half of an attribute's name; the rest is an identifier.
    if token.value == kestrel_lexer::Token::At {
        return Some(Style::of(SemanticTokenType::DECORATOR));
    }
    Some(Style::of(match token.value.class() {
        TokenClass::Keyword => SemanticTokenType::KEYWORD,
        TokenClass::Comment => SemanticTokenType::COMMENT,
        TokenClass::String => SemanticTokenType::STRING,
        TokenClass::Number => SemanticTokenType::NUMBER,
        TokenClass::Operator => SemanticTokenType::OPERATOR,
        TokenClass::Identifier | TokenClass::Punctuation | TokenClass::Whitespace => return None,
    }))
}

/// The tokens in the wire format: each position relative to the last, one
/// entry per line for a token that spans several.
fn encode(
    tokens: &[SpannedToken],
    lines: &LineIndex,
    identifiers: &HashMap<usize, Style>,
) -> Vec<SemanticToken> {
    let mut out = Vec::with_capacity(tokens.len());
    let (mut last_line, mut last_start) = (0, 0);
    for token in tokens {
        let Some(style) = identifiers
            .get(&token.span.start)
            .cloned()
            .or_else(|| class_style(token))
        else {
            continue;
        };
        for (start, end) in line_pieces(lines.text(), token.span.start, token.span.end) {
            let (from, to) = (
                lines.offset_to_position(start),
                lines.offset_to_position(end),
            );
            let delta_line = from.line - last_line;
            out.push(SemanticToken {
                delta_line,
                delta_start: from.character - if delta_line == 0 { last_start } else { 0 },
                length: to.character - from.character,
                token_type: style.type_index(),
                token_modifiers_bitset: style.modifier_bits(),
            });
            (last_line, last_start) = (from.line, from.character);
        }
    }
    out
}

/// `start..end` cut at its line breaks, without empty pieces.
fn line_pieces(source: &str, start: usize, end: usize) -> Vec<(usize, usize)> {
    let mut at = start;
    let mut pieces = Vec::new();
    for line in source.get(start..end).unwrap_or("").split_inclusive('\n') {
        let text = line.trim_end_matches(['\n', '\r']);
        if !text.is_empty() {
            pieces.push((at, at + text.len()));
        }
        at += line.len();
    }
    pieces
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    /// `(text, type, modifiers)` of every coloured token, decoded back from
    /// the wire format.
    fn colours(src: &str) -> Vec<(String, String, Vec<String>)> {
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/tokens.ks", src.into());
        c.build(file);
        let names = FileNames::new(c.world(), c.root(), file).unwrap();
        let styles = identifier_styles(c.world(), c.root(), &names);
        let lines = LineIndex::new(src.to_string());
        let (mut line, mut start) = (0, 0);
        encode(&c.lex(file), &lines, &styles)
            .iter()
            .map(|t| {
                start = t.delta_start + if t.delta_line == 0 { start } else { 0 };
                line += t.delta_line;
                let text = src.lines().nth(line as usize).unwrap();
                let (from, to) = (start as usize, (start + t.length) as usize);
                let modifiers = MODIFIERS
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| t.token_modifiers_bitset & (1 << i) != 0)
                    .map(|(_, m)| m.as_str().to_string())
                    .collect();
                (
                    text[from..to].to_string(),
                    TYPES[t.token_type as usize].as_str().to_string(),
                    modifiers,
                )
            })
            .collect()
    }

    fn colour_of(src: &str, text: &str) -> Vec<String> {
        colours(src)
            .into_iter()
            .filter(|(t, ..)| t == text)
            .map(|(_, kind, _)| kind)
            .collect()
    }

    /// Case decides nothing: a lowercase struct is a struct, an uppercase
    /// local is a variable, and an unknown name is left alone.
    #[test]
    fn names_are_coloured_by_what_they_resolve_to() {
        let src = "module T\nstruct point { var x: lang.i64 }\n\
                   func f(P: point) -> lang.i64 { let Q = P; Missing; Q.x }\n";
        assert_eq!(colour_of(src, "point"), ["struct", "struct"]);
        assert_eq!(colour_of(src, "P"), ["parameter", "parameter"]);
        assert_eq!(colour_of(src, "Q"), ["variable", "variable"]);
        assert_eq!(colour_of(src, "x"), ["property", "property"]);
        assert!(colour_of(src, "Missing").is_empty());
    }

    #[test]
    fn newer_keywords_and_attributes_are_coloured() {
        let src = "module T\n@inline(.Always)\nfunc f(x: any Copyable) -> lang.i64 { x is T; 1 }\n";
        assert_eq!(colour_of(src, "is"), ["keyword"]);
        assert_eq!(colour_of(src, "any"), ["keyword"]);
        assert_eq!(colour_of(src, "@"), ["decorator"]);
        assert_eq!(colour_of(src, "inline"), ["decorator"]);
    }

    #[test]
    fn modifiers_say_how_a_name_may_be_used() {
        let src = "module T\n@deprecated\nfunc old() {}\nstruct S { let a: lang.i64 }\n\
                   func f() { old() }\n";
        let olds: Vec<Vec<String>> = colours(src)
            .into_iter()
            .filter(|(t, ..)| t == "old")
            .map(|(.., m)| m)
            .collect();
        assert_eq!(
            olds,
            [vec!["declaration", "deprecated"], vec!["deprecated"]]
        );
        let a = colours(src).into_iter().find(|(t, ..)| t == "a").unwrap();
        assert_eq!(a.2, ["declaration", "readonly"].map(String::from));
    }

    #[test]
    fn a_comment_over_several_lines_is_coloured_on_each() {
        let src = "module T\n/* one\n   two */\n";
        assert_eq!(colour_of(src, "/* one"), ["comment"]);
        assert_eq!(colour_of(src, "   two */"), ["comment"]);
    }
}
