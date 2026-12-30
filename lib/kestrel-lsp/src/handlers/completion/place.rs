//! What may be written at the cursor, from the tokens before it.
//!
//! The word being typed is left out of the question: `fu|` and `|` in the
//! same spot are the same place. The tree is only asked what the surrounding
//! brackets belong to, which survives half-typed code.

use kestrel_ast_builder::attrs::registry::{self, AttrDef};
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode, SyntaxToken};

/// Where a declaration would start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Container {
    File,
    Struct,
    Enum,
    Protocol,
    Extension,
}

#[derive(Clone, Debug)]
pub enum Place {
    /// Inside a comment or a string, or where a new name is being made up.
    Nothing,
    /// After `@`.
    Attribute,
    /// Among the arguments of an attribute, after a `.`.
    AttributeCase(&'static AttrDef),
    /// After the `.` that follows `receiver`.
    Member { receiver: SyntaxToken },
    /// After a `.` with nothing before it: `.Some`.
    ImplicitMember,
    /// The path of an `import`.
    Import,
    /// Between the declarations of `container`.
    Declaration(Container),
    /// Between the accessors of a property or subscript.
    Accessor,
    /// At the start of a statement.
    Statement(Statement),
    /// Where a value is expected.
    Expression,
    /// Where a type is expected.
    Type,
    /// After a complete value.
    Operator,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Statement {
    /// Right after a block, where `else` may follow.
    pub after_block: bool,
    pub in_loop: bool,
    /// First in the braces of a property or subscript, which may turn out to
    /// hold accessors.
    pub opens_property: bool,
}

/// The place whose word starts at `start`.
pub fn place_at(file: &SyntaxNode, start: usize) -> Place {
    let mut open: Vec<SyntaxToken> = Vec::new();
    let mut last: Option<SyntaxToken> = None;
    let mut before_last: Option<SyntaxToken> = None;
    let mut newline = true;
    let mut in_import = false;
    let tokens = file
        .descendants_with_tokens()
        .filter_map(|e| e.into_token());
    for token in tokens {
        let range = token.text_range();
        if usize::from(range.start()) >= start {
            break;
        }
        if usize::from(range.end()) > start && is_text(token.kind()) {
            return Place::Nothing;
        }
        match token.kind() {
            // A `//` comment runs to the end of its line.
            K::LineComment if usize::from(range.end()) == start => return Place::Nothing,
            K::Newline => newline = true,
            kind if kind.is_trivia() => {},
            kind => {
                in_import = kind == K::Import || (in_import && !(newline && open.is_empty()));
                match kind {
                    K::LBrace | K::LParen | K::LBracket | K::StringStart | K::InterpStart => {
                        open.push(token.clone());
                    },
                    K::RBrace | K::RParen | K::RBracket | K::StringEnd | K::InterpEnd => {
                        open.pop();
                    },
                    _ => {},
                }
                newline = false;
                before_last = last.replace(token);
            },
        }
    }
    let Some(last) = last else {
        return Place::Declaration(Container::File);
    };
    Cursor {
        open: open.last().cloned(),
        last,
        before_last,
        in_import: in_import && !(newline && open.is_empty()),
        newline,
    }
    .place()
}

struct Cursor {
    /// The innermost bracket still open.
    open: Option<SyntaxToken>,
    /// The last token before the word, and the one before that.
    last: SyntaxToken,
    before_last: Option<SyntaxToken>,
    /// Since `import`, on its line or in its `(…)`.
    in_import: bool,
    /// Whether the word is on a later line than `last`.
    newline: bool,
}

impl Cursor {
    fn place(&self) -> Place {
        let last = self.last.kind();
        if self.open_kind() == Some(K::StringStart) {
            return Place::Nothing;
        }
        if last == K::At {
            return Place::Attribute;
        }
        if let Some(attribute) = self.around(K::Attribute) {
            return self.in_attribute(&attribute);
        }
        if self.in_import {
            return Place::Import;
        }
        if last == K::Dot {
            return match &self.before_last {
                Some(receiver) if ends_value(receiver.kind()) => Place::Member {
                    receiver: receiver.clone(),
                },
                _ => Place::ImplicitMember,
            };
        }
        if is_type_start(last) || (last == K::Colon && self.colon_starts_type()) {
            return Place::Type;
        }
        if names_something_new(last) {
            return Place::Nothing;
        }
        match self.body() {
            Body::Declarations(container) if self.at_declaration() => Place::Declaration(container),
            Body::Declarations(_) if ends_value(last) => Place::Operator,
            Body::Declarations(_) if self.in_type() => Place::Type,
            Body::Declarations(_) => Place::Expression,
            Body::Accessors => Place::Accessor,
            Body::Statements if self.at_statement() => Place::Statement(Statement {
                after_block: last == K::RBrace,
                in_loop: self.in_loop(),
                opens_property: self.opens_property(),
            }),
            Body::Statements | Body::Values if ends_value(last) => Place::Operator,
            Body::Statements | Body::Values if self.in_type() => Place::Type,
            Body::Statements | Body::Values => Place::Expression,
            Body::Types if ends_value(last) => Place::Operator,
            Body::Types => Place::Type,
        }
    }

    fn open_kind(&self) -> Option<K> {
        self.open.as_ref().map(SyntaxToken::kind)
    }

    /// The nearest `kind` node that `last` is in.
    fn around(&self, kind: K) -> Option<SyntaxNode> {
        self.last.parent_ancestors().find(|n| n.kind() == kind)
    }

    fn in_attribute(&self, attribute: &SyntaxNode) -> Place {
        let closes = |t: &SyntaxToken| t.kind() == K::RParen && self.open.is_none();
        let name = attribute
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .find(|t| t.kind() == K::Identifier);
        let is_name = name.as_ref() == Some(&self.last);
        if is_name || closes(&self.last) || self.open_kind() != Some(K::LParen) {
            // Past the attribute: what it is on comes next.
            return Place::Declaration(self.container().unwrap_or(Container::File));
        }
        let def = name.and_then(|n| registry::lookup(n.text()));
        match def {
            Some(def) if self.last.kind() == K::Dot => Place::AttributeCase(def),
            // `@derive(…)` takes protocols; the rest take literals.
            Some(def) if def.takes_path() => Place::Type,
            _ => Place::Nothing,
        }
    }

    fn body(&self) -> Body {
        let Some(open) = &self.open else {
            return Body::Declarations(Container::File);
        };
        let parent = open.parent().map(|n| n.kind());
        match (open.kind(), parent) {
            (K::LBrace, Some(K::PropertyAccessors)) => Body::Accessors,
            (K::LBrace, Some(K::ExprMatch | K::StructPattern)) => Body::Values,
            (K::LBrace, _) => self
                .container()
                .map_or(Body::Statements, Body::Declarations),
            (
                _,
                Some(
                    K::TypeArgumentList
                    | K::TypeParameterList
                    | K::ParameterList
                    | K::TyFunction
                    | K::TyTuple
                    | K::TyArray
                    | K::TyDictionary,
                ),
            ) => Body::Types,
            _ => Body::Values,
        }
    }

    /// Whose members the open bracket holds.
    fn container(&self) -> Option<Container> {
        match self.open.as_ref()?.parent()?.kind() {
            K::StructBody => Some(Container::Struct),
            K::EnumBody => Some(Container::Enum),
            K::ProtocolBody => Some(Container::Protocol),
            K::ExtensionBody => Some(Container::Extension),
            _ => None,
        }
    }

    /// After a declaration, its opening brace, or a modifier of the next.
    fn at_declaration(&self) -> bool {
        let last = self.last.kind();
        let is_open = |k: K| matches!(k, K::Equals | K::Colon | K::Comma | K::Arrow | K::And);
        is_modifier(last)
            || matches!(last, K::LBrace | K::RBrace | K::Semicolon)
            || (self.newline && !is_open(last))
    }

    fn at_statement(&self) -> bool {
        match self.last.kind() {
            K::LBrace | K::Semicolon | K::RBrace => true,
            // `{ (x) in`, but not `for x in`.
            K::In => self.last.parent().is_some_and(|n| n.kind() != K::ExprFor),
            _ => false,
        }
    }

    fn opens_property(&self) -> bool {
        let owner = |t: &SyntaxToken| {
            t.parent_ancestors().map(|n| n.kind()).find(|k| {
                matches!(
                    k,
                    K::FieldDeclaration | K::SubscriptDeclaration | K::Expression | K::Statement
                )
            })
        };
        self.last.kind() == K::LBrace
            && matches!(
                owner(&self.last),
                Some(K::FieldDeclaration | K::SubscriptDeclaration)
            )
    }

    fn in_loop(&self) -> bool {
        // A closure or a nested function can't leave a loop around it.
        self.last
            .parent_ancestors()
            .take_while(|n| !matches!(n.kind(), K::ExprClosure | K::FunctionDeclaration))
            .any(|n| matches!(n.kind(), K::ExprFor | K::ExprWhile | K::ExprLoop))
    }

    /// `x: T` as opposed to `f(label: value)`, `[key: value]` and
    /// `Point { x: pattern }`.
    fn colon_starts_type(&self) -> bool {
        let owner = self.last.parent().map(|n| n.kind());
        let gives_value = matches!(
            owner,
            Some(
                K::Argument
                    | K::ArgumentList
                    | K::DictionaryEntry
                    | K::ExprDictionary
                    | K::StructPatternField
                    | K::EnumPatternArg
                    | K::LoopLabel
                    | K::StringInterpolation
            )
        );
        // A call that doesn't parse yet has no `Argument` to be in.
        !gives_value && (owner != Some(K::Error) || !matches!(self.body(), Body::Values))
    }

    /// Whether `last` is an unfinished part of a type: `P and`, `where T:`.
    fn in_type(&self) -> bool {
        let is_type = |n: &SyntaxNode| {
            matches!(
                n.kind(),
                K::Ty | K::TySome | K::ConformanceList | K::WhereClause | K::ConformanceItem
            )
        };
        let is_value = |n: &SyntaxNode| matches!(n.kind(), K::Expression | K::Statement);
        self.last
            .parent_ancestors()
            .take_while(|n| !is_value(n))
            .any(|n| is_type(&n))
    }
}

/// What an open bracket holds.
enum Body {
    Declarations(Container),
    Accessors,
    Statements,
    Values,
    Types,
}

fn is_text(kind: K) -> bool {
    matches!(
        kind,
        K::LineComment | K::BlockComment | K::String | K::RawString | K::StringFragment | K::Char
    )
}

fn is_modifier(kind: K) -> bool {
    matches!(
        kind,
        K::Public
            | K::Private
            | K::Internal
            | K::Fileprivate
            | K::Static
            | K::Unsafe
            | K::Mutating
            | K::Consuming
            | K::Indirect
    )
}

fn is_type_start(kind: K) -> bool {
    matches!(
        kind,
        K::Arrow | K::As | K::Is | K::Some | K::Where | K::Extend
    )
}

/// Keywords followed by a name of the author's choosing.
fn names_something_new(kind: K) -> bool {
    matches!(
        kind,
        K::Let
            | K::Var
            | K::Func
            | K::Struct
            | K::Enum
            | K::Protocol
            | K::Type
            | K::Case
            | K::Module
            | K::For
    )
}

fn ends_value(kind: K) -> bool {
    matches!(
        kind,
        K::Identifier
            | K::RParen
            | K::RBracket
            | K::RBrace
            | K::Question
            | K::Bang
            | K::String
            | K::RawString
            | K::StringEnd
            | K::Char
            | K::Integer
            | K::Float
            | K::Boolean
            | K::Null
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    /// The place at the `|` in `source`, after a `module` line.
    fn place(source: &str) -> String {
        let at = source.find('|').expect("a cursor");
        let text = format!("module T\n{}{}", &source[..at], &source[at + 1..]);
        let start = "module T\n".len() + at;
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/place.ks", text);
        c.build(file);
        let place = place_at(&crate::semantic::file_cst(&c, file), start);
        let debug = format!("{place:?}");
        // The payloads are tokens and tables; the variant says enough.
        let end = debug.find([' ', '{']).unwrap_or(debug.len());
        match place {
            Place::Declaration(_) => debug,
            Place::Statement(s) => {
                let flags = [
                    (s.after_block, "after block"),
                    (s.in_loop, "in loop"),
                    (s.opens_property, "opens property"),
                ];
                let set = flags.iter().filter(|(is_set, _)| *is_set).map(|(_, n)| *n);
                format!("Statement({})", set.collect::<Vec<_>>().join(", "))
            },
            Place::AttributeCase(def) => format!("AttributeCase({})", def.name),
            _ => debug[..end].to_string(),
        }
    }

    #[test]
    fn declarations() {
        assert_eq!(place("|"), "Declaration(File)");
        assert_eq!(place("func f() {}\n|"), "Declaration(File)");
        assert_eq!(place("public |"), "Declaration(File)");
        assert_eq!(place("struct S { | }"), "Declaration(Struct)");
        assert_eq!(
            place("struct S {\n var x: Int64\n |\n}"),
            "Declaration(Struct)"
        );
        assert_eq!(place("enum E { case A; | }"), "Declaration(Enum)");
        assert_eq!(place("protocol P { static | }"), "Declaration(Protocol)");
        assert_eq!(
            place("extend S { func f() {}\n | }"),
            "Declaration(Extension)"
        );
        assert_eq!(
            place("struct S { var x: Int64 { get { 1 } | } }"),
            "Accessor"
        );
    }

    #[test]
    fn attributes() {
        assert_eq!(place("@|"), "Attribute");
        assert_eq!(place("@|\nfunc f() {}"), "Attribute");
        assert_eq!(place("@inline(.|)\nfunc f() {}"), "AttributeCase(inline)");
        assert_eq!(place("@derive(|)\nstruct S {}"), "Type");
        assert_eq!(place("@main\n|"), "Declaration(File)");
        assert_eq!(place("@inline(.Always)\n|"), "Declaration(File)");
    }

    #[test]
    fn statements_and_expressions() {
        let statement = "Statement()";
        assert_eq!(place("func f() { | }"), statement);
        assert_eq!(place("func f() { g(); | }"), statement);
        assert_eq!(place("func f() { h({ (x) in | }) }"), statement);
        assert_eq!(place("func f() { while a { | } }"), "Statement(in loop)");
        assert_eq!(place("func f() { if a { } | }"), "Statement(after block)");
        assert_eq!(
            place("struct S { var x: Int64 { | } }"),
            "Statement(opens property)"
        );
        assert_eq!(place("func f() { let x = | }"), "Expression");
        assert_eq!(place("func f() { g(|) }"), "Expression");
        assert_eq!(place("func f() { g(a: |) }"), "Expression");
        assert_eq!(place("func f() { a + | }"), "Expression");
        assert_eq!(place("func f() { for x in | }"), "Expression");
        assert_eq!(place("func f() { match x { .A => | } }"), "Expression");
        assert_eq!(place("func f() { let x = a | }"), "Operator");
    }

    #[test]
    fn types() {
        assert_eq!(place("func f(x: |) {}"), "Type");
        assert_eq!(place("func f() -> | {}"), "Type");
        assert_eq!(place("struct S { var x: | }"), "Type");
        assert_eq!(place("struct S: | {}"), "Type");
        assert_eq!(place("func f(x: Array[|]) {}"), "Type");
        assert_eq!(place("func f() { let x: | = 1; }"), "Type");
        assert_eq!(place("func f(x: some A and |) {}"), "Type");
    }

    #[test]
    fn names_comments_and_strings_offer_nothing() {
        for source in [
            "func |",
            "func f() { let | }",
            "// a |",
            "/* | */",
            "func f() { g(\"a | b\") }",
            "func f() { g(\"\\(x) | b\") }",
        ] {
            assert_eq!(place(source), "Nothing", "{source}");
        }
        assert_eq!(place("func f() { g(\"\\(|) b\") }"), "Expression");
    }

    #[test]
    fn members_and_imports() {
        assert_eq!(place("func f() { a.| }"), "Member");
        assert_eq!(place("func f() { g().| }"), "Member");
        assert_eq!(place("func f() { g(.|) }"), "ImplicitMember");
        assert_eq!(place("import std.|"), "Import");
        assert_eq!(place("import |"), "Import");
        assert_eq!(place("import std.io.(|)"), "Import");
    }
}
