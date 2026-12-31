//! Fixes for reported problems, worked out from the program rather than from
//! the diagnostic's wording: a problem is its code and where it is, and each
//! fix looks up the rest.
//!
//! They are computed on request, so reporting a problem costs nothing extra,
//! and the analyzers don't have to know how an edit is spelled.

use std::ops::Range;

use kestrel_ast_builder::attrs::{UseRestrictionOf, parse::suggest, registry};
use kestrel_ast_builder::derive::DeriveKind;
use kestrel_ast_builder::syntax::file_root;
use kestrel_ast_builder::{
    AstParam, Callable, ConformanceItem, CstNode, DeclSpan, FileId, Name, NodeKind, ReceiverKind,
};
use kestrel_debug::ktrace;
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::{HirExpr, HirExprId};
use kestrel_hir_lower::LoweredBody;
use kestrel_name_res::{TypeResolution, resolve_annotation};
use kestrel_pattern_matching::{MatchSite, check_match, witness::Witness};
use kestrel_syntax_tree::ast::{self, AstNode};
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode, SyntaxToken};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::{ResolvedTy, lossy_conversions};

use crate::calls::callees;
use crate::imports::{import_edit, importable, is_type};
use crate::names::{FileNames, Role};
use crate::semantic::{self, Target};

mod attributes;
mod calls;
mod declarations;
mod expressions;
mod members;
mod names;
mod patterns;
mod types;

const INDENT: &str = "    ";

/// What a written-for-you body does until it is filled in.
const PLACEHOLDER: &str = "fatalError(\"TODO\")";

/// A reported diagnostic, as either consumer can name it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Problem {
    pub code: String,
    /// What was reported, or that and what an editor shows after it.
    pub message: String,
    pub file: Entity,
    /// The primary label, in bytes.
    pub range: Range<usize>,
}

/// A change that would resolve a problem.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fix {
    /// Says what the change is, in the imperative.
    pub title: String,
    pub edits: Vec<Edit>,
    /// The only sensible answer, rather than one of several.
    pub preferred: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edit {
    pub file: Entity,
    pub range: Range<usize>,
    pub new_text: String,
}

impl Edit {
    pub fn insert(file: Entity, at: usize, new_text: impl Into<String>) -> Edit {
        Edit::replace(file, at..at, new_text)
    }

    pub fn replace(file: Entity, range: Range<usize>, new_text: impl Into<String>) -> Edit {
        let new_text = new_text.into();
        Edit {
            file,
            range,
            new_text,
        }
    }
}

impl Fix {
    /// `text` with this fix's edits to `file` made.
    pub fn apply(&self, file: Entity, text: &str) -> String {
        let mut edits: Vec<_> = self.edits.iter().filter(|e| e.file == file).collect();
        edits.sort_by_key(|e| (e.range.start, e.range.end));
        let mut fixed = text.to_string();
        // Last first, so the earlier offsets stay right.
        for edit in edits.iter().rev() {
            fixed.replace_range(edit.range.clone(), &edit.new_text);
        }
        fixed
    }

    /// The lines of `file` this fix writes, as they would read. `None` for
    /// one that only removes.
    pub fn preview(&self, file: Entity, text: &str) -> Option<String> {
        let edits = || self.edits.iter().filter(|e| e.file == file);
        if edits().all(|e| e.new_text.trim().is_empty()) {
            return None;
        }
        let fixed = self.apply(file, text);
        let first = edits().map(|e| e.range.start).min()?;
        let kept_at_end = text.len() - edits().map(|e| e.range.end).max()?;
        // An inserted line starts with the newline before it.
        let leads = fixed[first..].len() - fixed[first..].trim_start().len();
        let start = fixed[..first + leads].rfind('\n').map_or(0, |at| at + 1);
        let written = fixed[..fixed.len() - kept_at_end]
            .trim_end()
            .len()
            .max(start);
        let end = fixed[written..]
            .find('\n')
            .map_or(fixed.len(), |at| written + at);
        Some(fixed[start..end].trim_end().to_string())
    }

    fn only(title: impl Into<String>, edits: Vec<Edit>) -> Fix {
        Fix {
            title: title.into(),
            edits,
            preferred: true,
        }
    }

    /// One of several answers, or one the user has to agree with first.
    fn option(title: impl Into<String>, edits: Vec<Edit>) -> Fix {
        Fix {
            preferred: false,
            ..Fix::only(title, edits)
        }
    }
}

/// The ways to resolve `problem`; empty when none is known.
pub fn fixes(world: &World, root: Entity, problem: &Problem) -> Vec<Fix> {
    let Some(syntax) = file_root(world, problem.file) else {
        return Vec::new();
    };
    let at = Site {
        world,
        root,
        file: problem.file,
        range: problem.range.clone(),
        syntax,
    };
    // An editor shows the label and the notes too, notes on their own lines.
    let message = problem.message.lines().next().unwrap_or_default();
    let one = |fix: Option<Fix>| Vec::from_iter(fix);
    match problem.code.as_str() {
        "E002" => one(at.remove_unreachable()),
        "E102" => one(at.repair_pipe(message)),
        "E107" => match at.repair_pipe(message) {
            Some(fix) => vec![fix],
            None => at.convert_explicitly(),
        },
        "E113" => one(at
            .repair_pipe(message)
            .or_else(|| at.drop_type_arguments(message))
            .or_else(|| at.name_field(message))
            .or_else(|| at.correct_labels())),
        "E116" => one(at.call_method(message)),
        "E131" => one(at.drop_empty_type_arguments()),
        "E132" => at.import(&|_| true),
        "E144" => at.hold_protocol(),
        "E157" => one(at.unchain()),
        "E200" | "E203" => one(at.make_variable(message)),
        "E201" => one(at.make_assignable(message)),
        "E209" => one(at.make_constant()),
        "E210" => one(at
            .make_variable(message)
            .or_else(|| at.make_field_variable(message))),
        "E305" => at.add_missing_arms(),
        "E318" => one(at.swap_bounds()),
        "E321" => one(at.ignore_other_fields()),
        "E413" | "E639" => one(at.declare_var()),
        "E429" => one(at.make_indirect()),
        "E454" => one(at.implement_requirement(message)),
        "E461" => one(at.respell_attribute()),
        "E469" => one(at.match_convention(message)),
        "E476" => at.import(&|e| is_type(world, e)),
        "E477" => one(at.match_receiver(message)),
        "E480" => one(at.drop_parameter_keyword()),
        "E503" => one(at.take_ownership(message)),
        "E611" => one(at.pass_pointer(message)),
        "E612" => one(at.name_convention()),
        "E623" => one(at.add_body()),
        "E625" => at.match_closure_kind(),
        "E626" => at.own_closure(),
        // The code also covers observers on members that can't have them.
        "E638" if message.contains("`let` property") => one(at.declare_var()),
        "E641" => one(at.mark_unsafe()),
        "E642" => one(at.unmark_unsafe()),
        "E644" => one(at.trust_conformance()),
        "E647" => one(at.export_function()),
        "E701" => one(at.escape_as_unicode()),
        "E800" if message.contains("not `==`") => vec![Fix::only(
            "Replace '==' with '='",
            vec![Edit::replace(problem.file, problem.range.clone(), "=")],
        )],
        "E801" => vec![Fix::only(
            "Insert ';'",
            vec![Edit::insert(problem.file, problem.range.end, ";")],
        )],
        "E812" | "E813" => one(at.box_closure()),
        "E900" | "E901" | "E905" => one(at.remove_attribute()),
        "E903" => one(at.respell_value(message)),
        "E904" => one(at
            .move_positional()
            .or_else(|| at.remove_repeated_argument(message))
            .or_else(|| at.respell_attribute_label())),
        "E907" => one(at.remove_extra_argument()),
        "E908" | "E913" => one(at.use_replacement()),
        "E910" if message.contains("has no effect") => one(at.remove_attribute()),
        "E914" => one(at.capitalize_platform()),
        "E950" => one(at.respell_derived()),
        "E951" | "E953" => one(at.remove_derived(message)),
        "E958" => one(at.derive_parent(message)),
        _ => Vec::new(),
    }
}

/// Where a problem is, with what the fixes read.
struct Site<'a> {
    world: &'a World,
    root: Entity,
    file: Entity,
    range: Range<usize>,
    syntax: SyntaxNode,
}

/// The body a problem is in.
struct InBody {
    entity: Entity,
    lowered: std::sync::Arc<LoweredBody>,
}

impl Site<'_> {
    fn text(&self) -> String {
        self.syntax.text().to_string()
    }

    fn replace(&self, range: Range<usize>, new_text: impl Into<String>) -> Edit {
        Edit::replace(self.file, range, new_text)
    }

    fn body(&self) -> Option<InBody> {
        let entity = semantic::body_entity_at(self.world, self.file, self.range.start)?;
        let lowered = semantic::lowered_body(self.world, self.root, entity)?;
        Some(InBody { entity, lowered })
    }

    /// The expression reported: the one with exactly the problem's extent
    /// that `wanted` accepts.
    fn expr(&self, body: &InBody, wanted: fn(&HirExpr) -> bool) -> Option<HirExprId> {
        body.lowered.body.exprs.iter().find_map(|(id, expr)| {
            let span = semantic::hir_expr_span(expr);
            (wanted(expr) && span.range() == self.range).then_some(id)
        })
    }

    fn expr_node(&self, body: &InBody, expr: HirExprId) -> Option<SyntaxNode> {
        let node = body.lowered.source_map.expr_syntax(expr)?;
        Some(node.to_node(&self.syntax))
    }

    /// The first identifier in the problem's extent. A type's extent starts
    /// with the space before it.
    fn identifier(&self) -> Option<SyntaxToken> {
        let tokens = self.syntax.descendants_with_tokens();
        tokens.filter_map(|e| e.into_token()).find(|t| {
            let at = usize::from(t.text_range().start());
            t.kind() == K::Identifier && self.range.contains(&at)
        })
    }

    /// The first token in the problem's extent.
    fn token(&self) -> Option<SyntaxToken> {
        let at = u32::try_from(self.range.start).ok()?.into();
        let first = self.syntax.token_at_offset(at).right_biased()?;
        next_solid(Some(first))
    }

    /// The outermost node of a `kind` with exactly the problem's extent.
    fn node(&self, kind: K) -> Option<SyntaxNode> {
        let end = self.text()[self.range.clone()].trim_end().len() + self.range.start;
        let first = self.token()?;
        first
            .parent_ancestors()
            .take_while(|n| n.kind() != K::SourceFile)
            .filter(|n| n.kind() == kind)
            .filter(|n| first_token_start(n) == Some(start(&first)))
            .filter(|n| last_token(n).is_some_and(|t| usize::from(t.text_range().end()) == end))
            .last()
    }

    /// The syntax of the declaration with exactly the problem's extent.
    fn decl_node(&self) -> Option<SyntaxNode> {
        let cst = self.world.get::<CstNode>(self.declaration()?)?;
        Some(cst.0.to_node(&self.syntax))
    }

    fn swap(&self, token: &SyntaxToken, new_text: &str) -> Edit {
        let range = token.text_range();
        self.replace(range.start().into()..range.end().into(), new_text)
    }

    /// Remove `token` with the space after it.
    fn remove(&self, token: &SyntaxToken) -> Edit {
        let end = match next_solid(next_token(token)) {
            Some(next) => start(&next),
            None => token.text_range().end().into(),
        };
        self.replace(start(token)..end, "")
    }

    fn insert_before(&self, node: &SyntaxNode, new_text: &str) -> Option<Edit> {
        Some(Edit::insert(self.file, first_token_start(node)?, new_text))
    }

    fn insert_after(&self, token: &SyntaxToken, new_text: &str) -> Edit {
        Edit::insert(self.file, token.text_range().end().into(), new_text)
    }

    /// The declaration with exactly the problem's extent.
    fn declaration(&self) -> Option<Entity> {
        let mut spans = self.world.iter_component::<DeclSpan>();
        spans.find_map(|(e, span)| {
            let here = span.0.range() == self.range
                && self
                    .world
                    .get::<FileId>(e)
                    .is_some_and(|f| f.0 == self.file);
            here.then_some(e)
        })
    }

    // ===== Placing new lines =====

    /// Put `lines` at the end of the block that `brace` closes, one level
    /// deeper than the line that block starts on.
    fn insert_before_brace(&self, brace: &SyntaxToken, lines: &[String], blank_line: bool) -> Edit {
        let text = self.text();
        let end = usize::from(brace.text_range().start());
        let opens = brace
            .parent()
            .and_then(|block| first_token_start(&block))
            .unwrap_or(end);
        let indent = indent_at(&text, opens);
        let before = text[..end].trim_end();
        let is_empty = before.ends_with('{');

        let mut new_text = String::new();
        if blank_line && !is_empty {
            new_text.push('\n');
        }
        for line in lines {
            // A copied declaration's further lines keep their own indent.
            new_text.push_str(&format!("\n{indent}{INDENT}{line}"));
        }
        new_text.push_str(&format!("\n{indent}"));
        self.replace(before.len()..end, new_text)
    }
}

/// `range` with the rest of its last line when nothing else is on it, and
/// the indentation before it when it starts its line.
fn with_line(text: &str, range: Range<usize>) -> Range<usize> {
    let after = &text[range.end..];
    let newline = if after.starts_with("\r\n") {
        2
    } else if after.starts_with('\n') {
        1
    } else {
        return range;
    };
    let line_start = text[..range.start].rfind('\n').map_or(0, |at| at + 1);
    let starts_line = text[line_start..range.start].trim().is_empty();
    let start = if starts_line { line_start } else { range.start };
    start..range.end + newline
}

/// The whitespace that starts the line `offset` is on.
fn indent_at(text: &str, offset: usize) -> &str {
    let start = text[..offset].rfind('\n').map_or(0, |at| at + 1);
    let line = &text[start..];
    &line[..line.len() - line.trim_start_matches([' ', '\t']).len()]
}

/// Where `node` starts, past the trivia it holds.
fn first_token_start(node: &SyntaxNode) -> Option<usize> {
    node.descendants_with_tokens()
        .filter_map(|e| e.into_token())
        .find(|t| !t.kind().is_trivia())
        .map(|t| t.text_range().start().into())
}

fn last_token(node: &SyntaxNode) -> Option<SyntaxToken> {
    node.descendants_with_tokens()
        .filter_map(|e| e.into_token())
        .filter(|t| !t.kind().is_trivia())
        .last()
}

fn start(token: &SyntaxToken) -> usize {
    token.text_range().start().into()
}

/// The token after `token`. Unlike `SyntaxToken::next_token`, this doesn't
/// stop at a node without tokens, such as an absent visibility.
fn next_token(token: &SyntaxToken) -> Option<SyntaxToken> {
    let file = token.parent_ancestors().last()?;
    let end = token.text_range().end();
    file.token_at_offset(end)
        .right_biased()
        .filter(|next| next != token)
}

/// The first token from `token` on that isn't space or a comment.
fn next_solid(token: Option<SyntaxToken>) -> Option<SyntaxToken> {
    std::iter::successors(token, next_token).find(|t| !t.kind().is_trivia())
}

/// The token of a `kind` directly in `node`.
fn own_token(node: &SyntaxNode, kind: K) -> Option<SyntaxToken> {
    let mut tokens = node.children_with_tokens().filter_map(|e| e.into_token());
    tokens.find(|t| t.kind() == kind)
}

/// The names a message puts in quotes, in order.
fn quoted(message: &str) -> impl Iterator<Item = &str> {
    message.split('\'').skip(1).step_by(2)
}
