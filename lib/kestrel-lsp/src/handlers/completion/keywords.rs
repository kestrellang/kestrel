//! The keywords that may come next, and snippets for declarations.

use tower_lsp_server::ls_types::{CompletionItem, CompletionItemKind, InsertTextFormat};

use super::place::{Container, Place};

/// The keywords that fit `place`.
pub fn keywords(place: &Place) -> Vec<&'static str> {
    match place {
        Place::Declaration(container) => {
            let modifiers = [
                "public",
                "private",
                "internal",
                "fileprivate",
                "static",
                "unsafe",
                "mutating",
                "consuming",
                "lazy",
            ];
            declarations(*container)
                .iter()
                .copied()
                .chain(modifiers)
                .collect()
        },
        Place::Accessor => vec![
            "get",
            "set",
            "ref",
            "mutating ref",
            "modifying",
            "willSet",
            "didSet",
        ],
        Place::Statement(statement) => {
            let mut words = vec!["let", "var", "guard", "return", "throw", "while", "for"];
            words.extend(VALUES);
            if statement.in_loop {
                words.extend(["break", "continue"]);
            }
            if statement.after_block {
                words.push("else");
            }
            if statement.opens_property {
                words.extend(["get", "set"]);
            }
            words
        },
        Place::Expression => VALUES.to_vec(),
        Place::Type => vec!["some", "any", "mutating", "consuming"],
        Place::Operator => vec!["and", "or", "as", "is", "where"],
        _ => Vec::new(),
    }
}

/// Keywords that start a value.
const VALUES: [&str; 9] = [
    "if",
    "match",
    "loop",
    "try",
    "unsafe",
    "not",
    "true",
    "false",
    "consuming",
];

/// What `Ctx::allows` in the parser admits.
fn declarations(container: Container) -> &'static [&'static str] {
    match container {
        Container::File => &[
            "func",
            "let",
            "var",
            "type",
            "struct",
            "enum",
            "protocol",
            "extend",
            "import",
            "module",
            "subscript",
        ],
        Container::Struct => &[
            "func",
            "let",
            "var",
            "init",
            "deinit",
            "subscript",
            "type",
            "struct",
            "enum",
        ],
        Container::Enum => &[
            "case",
            "indirect",
            "func",
            "let",
            "var",
            "init",
            "subscript",
            "type",
            "struct",
            "enum",
        ],
        Container::Protocol | Container::Extension => {
            &["func", "let", "var", "init", "subscript", "type"]
        },
    }
}

pub fn keyword_item(word: &str) -> CompletionItem {
    CompletionItem {
        label: word.into(),
        kind: Some(CompletionItemKind::KEYWORD),
        ..Default::default()
    }
}

/// Whole declarations to fill in, at the top of a file.
pub fn top_level_snippets() -> Vec<CompletionItem> {
    fn snip(label: &str, body: &str) -> CompletionItem {
        CompletionItem {
            label: label.into(),
            kind: Some(CompletionItemKind::SNIPPET),
            insert_text: Some(body.into()),
            insert_text_format: Some(InsertTextFormat::SNIPPET),
            ..Default::default()
        }
    }
    vec![
        snip("module", "module ${1:Name}\n"),
        snip("import", "import ${1:Module}\n"),
        snip("func", "func ${1:name}(${2}) {\n\t$0\n}"),
        snip("struct", "struct ${1:Name} {\n\t$0\n}"),
        snip("enum", "enum ${1:Name} {\n\tcase ${2:First}$0\n}"),
        snip("protocol", "protocol ${1:Name} {\n\t$0\n}"),
        snip("extend", "extend ${1:Type}: ${2:Protocol} {\n\t$0\n}"),
    ]
}
