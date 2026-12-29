//! Fixes for reported problems, worked out from the program rather than from
//! the diagnostic's wording: a problem is its code and where it is, and each
//! fix looks up the rest.
//!
//! They are computed on request, so reporting a problem costs nothing extra,
//! and the analyzers don't have to know how an edit is spelled.

use std::ops::Range;

use kestrel_ast_builder::attrs::{UseRestrictionOf, parse::suggest, registry};
use kestrel_ast_builder::syntax::file_root;
use kestrel_ast_builder::{
    AstParam, Callable, ConformanceItem, CstNode, DeclSpan, FileId, Name, NodeKind,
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

use crate::calls::callees;
use crate::imports::{import_edit, importable, is_type};
use crate::names::{FileNames, Role};
use crate::semantic::{self, Target};

const INDENT: &str = "    ";

/// A reported diagnostic, as either consumer can name it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Problem {
    pub code: String,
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
    match problem.code.as_str() {
        "E002" => Vec::from_iter(at.remove_unreachable()),
        "E132" => at.import(&|_| true),
        "E476" => at.import(&|e| is_type(world, e)),
        "E113" => Vec::from_iter(at.correct_labels()),
        "E116" => Vec::from_iter(at.call_method()),
        "E200" | "E203" => Vec::from_iter(at.make_variable()),
        "E305" => at.add_missing_arms(),
        "E454" => Vec::from_iter(at.implement_requirement(&problem.message)),
        "E461" => Vec::from_iter(at.respell_attribute()),
        "E801" => vec![Fix::only(
            "Insert ';'",
            vec![Edit::insert(problem.file, problem.range.end, ";")],
        )],
        "E904" => Vec::from_iter(at.respell_attribute_label()),
        "E908" | "E913" => Vec::from_iter(at.use_replacement()),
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

    // ===== E002 =====

    fn remove_unreachable(&self) -> Option<Fix> {
        let range = with_line(&self.text(), self.range.clone());
        Some(Fix::only(
            "Remove unreachable code",
            vec![self.replace(range, "")],
        ))
    }

    // ===== E132, E476 =====

    /// Import the name the problem starts at, from each module that has it.
    fn import(&self, wanted: &dyn Fn(Entity) -> bool) -> Vec<Fix> {
        let names = FileNames::new(self.world, self.root, self.file);
        let (Some(names), Some(token)) = (names, self.identifier()) else {
            return Vec::new();
        };
        let Some(context) = names.enclosing_decl(&token) else {
            return Vec::new();
        };
        let mut found = importable(self.world, self.root, context, |name| name == token.text());
        found.retain(|i| wanted(i.entity));
        ktrace!(
            "fixes",
            "'{}' in {context:?} is offered by {found:?}",
            token.text()
        );
        let preferred = found.len() == 1;
        let fixes = found.iter().filter_map(|item| {
            Some(Fix {
                title: format!("Import '{}' from '{}'", item.name, item.module),
                edits: vec![import_edit(&names, item)?],
                preferred,
            })
        });
        fixes.collect()
    }

    // ===== E113 =====

    /// Spell a call's labels as the one declaration that takes this many
    /// arguments does.
    fn correct_labels(&self) -> Option<Fix> {
        let body = self.body()?;
        let call = self.expr(&body, |e| {
            matches!(e, HirExpr::Call { .. } | HirExpr::MethodCall { .. })
        })?;
        let node = self.expr_node(&body, call)?;
        let arguments: Vec<_> = ast::ExprCall::cast(node)?
            .argument_list()?
            .arguments()
            .collect();

        let typed = self.world.query_context().query(InferBody {
            entity: body.entity,
            root: self.root,
        });
        let hir = &body.lowered.body;
        let candidates = callees(
            self.world,
            hir,
            typed.as_deref(),
            call,
            body.entity,
            self.root,
        )?;
        let mut fitting = candidates
            .iter()
            .flat_map(|&e| self.callables(e))
            .filter(|c| c.params.len() == arguments.len());
        let (callable, None) = (fitting.next()?, fitting.next()) else {
            return None;
        };

        let labels = arguments.iter().zip(&callable.params);
        let edits: Vec<Edit> = labels
            .filter_map(|(argument, param)| self.relabel(argument, param))
            .collect();
        if edits.is_empty() {
            return None;
        }
        Some(Fix::only("Correct the argument labels", edits))
    }

    /// What a call to `entity` can bind to: itself, or a type's initializers.
    fn callables(&self, entity: Entity) -> Vec<&Callable> {
        if let Some(callable) = self.world.get::<Callable>(entity) {
            return vec![callable];
        }
        let members = self.world.children_of(entity).iter();
        members
            .filter(|&&m| self.world.get::<NodeKind>(m) == Some(&NodeKind::Initializer))
            .filter_map(|&m| self.world.get::<Callable>(m))
            .collect()
    }

    fn relabel(&self, argument: &ast::Argument, param: &AstParam) -> Option<Edit> {
        let value = argument.expression()?;
        let value_start = first_token_start(value.syntax())?;
        // Only an identifier before a `:` is a label.
        let label = argument.colon_token().and(argument.label());
        match (label, &param.label) {
            (Some(is), Some(should)) if is.text() == should => None,
            (Some(is), Some(should)) => {
                let range = is.text_range();
                Some(self.replace(range.start().into()..range.end().into(), should))
            },
            (Some(is), None) => {
                Some(self.replace(usize::from(is.text_range().start())..value_start, ""))
            },
            (None, Some(should)) => {
                Some(self.replace(value_start..value_start, format!("{should}: ")))
            },
            (None, None) => None,
        }
    }

    // ===== E116 =====

    fn call_method(&self) -> Option<Fix> {
        let body = self.body()?;
        // Naming a method through its type has the same code; it needs a
        // receiver, not a call.
        self.expr(&body, |e| matches!(e, HirExpr::Field { .. }))?;
        let end = self.range.end;
        Some(Fix::only(
            "Call the method",
            vec![self.replace(end..end, "()")],
        ))
    }

    // ===== E200, E203 =====

    fn make_variable(&self) -> Option<Fix> {
        let body = self.body()?;
        let expr = semantic::expr_at(self.world, body.entity, &body.lowered, self.range.start)?;
        let HirExpr::Local(local, _) = body.lowered.body.exprs[expr] else {
            return None;
        };
        let keyword = self.let_keyword_of(&body, local)?.text_range();
        let name = &body.lowered.body.locals[local].name;
        Some(Fix::only(
            format!("Change 'let' to 'var' for '{name}'"),
            vec![self.replace(keyword.start().into()..keyword.end().into(), "var")],
        ))
    }

    /// The `let` of the statement that declares `local`. `None` when no
    /// `let` statement does (a parameter, a pattern binding, a `var`, or a
    /// local the source does not spell).
    fn let_keyword_of(
        &self,
        body: &InBody,
        local: kestrel_hir::res::LocalId,
    ) -> Option<SyntaxToken> {
        let binding = body.lowered.source_map.local_source(local)?.binding;
        let decl = binding
            .to_node(&self.syntax)
            .ancestors()
            .find_map(ast::VariableDeclaration::cast)?;
        // The binding must be the declaration's own pattern, not one nested
        // in its initializer (a closure parameter, a match arm).
        let own_pattern = decl.pattern()?.syntax().text_range();
        own_pattern
            .contains_range(binding.text_range())
            .then(|| decl.let_token())?
    }

    // ===== E305 =====

    /// Add an arm for each value the match misses, or one for the rest.
    fn add_missing_arms(&self) -> Vec<Fix> {
        let mut fixes = Vec::new();
        let Some((matched, missing)) = self.incomplete_match() else {
            return fixes;
        };
        if !missing.is_empty() && missing.iter().all(is_writable) {
            let arms = missing.iter().map(|w| w.to_string()).collect();
            fixes.extend(self.add_arms(&matched, "Add the missing cases", arms));
        }
        fixes.extend(self.add_arms(&matched, "Add a '_' arm", vec!["_".into()]));
        fixes
    }

    fn incomplete_match(&self) -> Option<(ast::ExprMatch, Vec<Witness>)> {
        let body = self.body()?;
        let id = self.expr(&body, |e| matches!(e, HirExpr::Match { .. }))?;
        let hir = &body.lowered.body;
        let HirExpr::Match {
            scrutinee, arms, ..
        } = &hir.exprs[id]
        else {
            return None;
        };
        let ctx = self.world.query_context();
        let typed = ctx.query(InferBody {
            entity: body.entity,
            root: self.root,
        })?;
        let ty = typed.expr_types.get(scrutinee)?;
        let site = MatchSite::of(&ctx, self.root, body.entity);
        let missing = check_match(hir, &ctx, site, ty, arms).missing_patterns;
        Some((ast::ExprMatch::cast(self.expr_node(&body, id)?)?, missing))
    }

    fn add_arms(
        &self,
        matched: &ast::ExprMatch,
        title: &str,
        patterns: Vec<String>,
    ) -> Option<Fix> {
        let mut edits = Vec::new();
        if let Some(last) = matched.match_arms().last() {
            let range = last.syntax().text_range();
            let comma = last
                .syntax()
                .siblings_with_tokens(rowan::Direction::Next)
                .skip(1)
                .find(|e| !e.kind().is_trivia());
            let ends_with_comma = comma.is_some_and(|e| e.kind() == K::Comma)
                || last_token(last.syntax()).is_some_and(|t| t.kind() == K::Comma);
            if !ends_with_comma {
                let end = usize::from(range.end());
                edits.push(self.replace(end..end, ","));
            }
        }
        let arms: Vec<String> = patterns
            .iter()
            .map(|p| format!("{p} => fatalError(\"TODO\"),"))
            .collect();
        edits.push(self.insert_before_brace(&matched.r_brace_token()?, &arms, false));
        Some(Fix {
            title: title.into(),
            edits,
            preferred: false,
        })
    }

    // ===== E454 =====

    /// Copy the requirement `message` says is missing into the type.
    fn implement_requirement(&self, message: &str) -> Option<Fix> {
        let mut quoted = message.split('\'').skip(1).step_by(2);
        let (_, method, protocol) = (quoted.next()?, quoted.next()?, quoted.next()?);
        let decl = self.declaration()?;
        let requirement = self.requirement(decl, protocol, method)?;
        let stub = self.stub(requirement)?;

        let node = self.world.get::<CstNode>(decl)?.0.to_node(&self.syntax);
        let brace = node
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .filter(|t| t.kind() == K::RBrace)
            .last()?;
        let is_public = node
            .children()
            .any(|n| n.kind() == K::Visibility && n.text().to_string().trim() == "public");
        let visibility = if is_public { "public " } else { "" };
        let member = format!("{visibility}{stub} {{ fatalError(\"TODO\") }}");
        Some(Fix::only(
            format!("Implement '{method}' from '{protocol}'"),
            vec![self.insert_before_brace(&brace, &[member], true)],
        ))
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

    /// `method` of the `protocol` that `decl` conforms to, or one of the
    /// protocols that one refines. `None` when it has several: the message
    /// doesn't say which is missing.
    fn requirement(&self, decl: Entity, protocol: &str, method: &str) -> Option<Entity> {
        let ctx = self.world.query_context();
        let conformances = |e: Entity| {
            let list = self.world.get::<kestrel_ast_builder::Conformances>(e);
            let items = list.map(|l| l.0.as_slice()).unwrap_or_default();
            items
                .iter()
                .filter_map(|item| {
                    let ConformanceItem::Positive(ty, ..) = item else {
                        return None;
                    };
                    match resolve_annotation(&ctx, ty, e, self.root) {
                        TypeResolution::Found(p) => Some(p),
                        _ => None,
                    }
                })
                .collect::<Vec<_>>()
        };
        let named = |e: Entity, name: &str| self.world.get::<Name>(e).is_some_and(|n| n.0 == name);

        let mut pending = conformances(decl);
        let mut seen = Vec::new();
        while let Some(p) = pending.pop() {
            if seen.contains(&p) {
                continue;
            }
            seen.push(p);
            if named(p, protocol) {
                let is_method = |e: Entity| match self.world.get::<NodeKind>(e) {
                    Some(NodeKind::Function) => named(e, method),
                    Some(NodeKind::Initializer) => method == "init",
                    _ => false,
                };
                let mut found =
                    (self.world.children_of(p).iter().copied()).filter(|&e| is_method(e));
                let (Some(only), None) = (found.next(), found.next()) else {
                    return None;
                };
                return Some(only);
            }
            pending.extend(conformances(p));
        }
        None
    }

    /// A requirement as written, without its attributes, comments and `;`.
    fn stub(&self, requirement: Entity) -> Option<String> {
        let file = self.world.get::<FileId>(requirement)?.0;
        let text = file_root(self.world, file)?.text().to_string();
        let declared = text.get(self.world.get::<DeclSpan>(requirement)?.0.range())?;
        Some(declared.trim().trim_end_matches(';').trim_end().to_string())
    }

    // ===== E461, E904 =====

    fn respell_attribute(&self) -> Option<Fix> {
        let token = self.identifier()?;
        self.respell(&token, suggest(token.text(), registry::names())?)
    }

    fn respell_attribute_label(&self) -> Option<Fix> {
        let token = self.identifier()?;
        let attribute = token
            .parent_ancestors()
            .find(|n| n.kind() == K::Attribute)?;
        let name = attribute
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .find(|t| t.kind() == K::Identifier)?;
        let labels = registry::lookup(name.text())?.params.iter();
        self.respell(
            &token,
            suggest(token.text(), labels.filter_map(|p| p.label))?,
        )
    }

    fn respell(&self, token: &SyntaxToken, name: &str) -> Option<Fix> {
        let range = token.text_range();
        Some(Fix::only(
            format!("Change to '{name}'"),
            vec![self.replace(range.start().into()..range.end().into(), name)],
        ))
    }

    // ===== E908, E913 =====

    /// Use what `replacement:` says, when it is a plain name.
    fn use_replacement(&self) -> Option<Fix> {
        let names = FileNames::new(self.world, self.root, self.file)?;
        let ctx = self.world.query_context();
        names
            .identifiers()
            .filter(|t| {
                let at = t.text_range();
                self.range.start <= at.start().into() && usize::from(at.end()) <= self.range.end
            })
            .find_map(|token| {
                let Role::Symbol(Target::Entity(entity)) = names.role(&token) else {
                    return None;
                };
                let replacement = ctx.query(UseRestrictionOf { entity })?.replacement?;
                let is_name = |c: char| c.is_alphanumeric() || c == '_';
                (replacement.chars().all(is_name)).then(|| self.respell(&token, &replacement))?
            })
            .map(|fix| Fix {
                title: fix.title.replace("Change to", "Use"),
                ..fix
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

/// Whether a missing value can be written as the pattern that matches it.
fn is_writable(witness: &Witness) -> bool {
    match witness {
        Witness::Any | Witness::Bool(_) | Witness::Literal(_) => true,
        Witness::EnumCase { args, .. } | Witness::Tuple(args) => args.iter().all(is_writable),
        Witness::Array(_) | Witness::Struct { .. } | Witness::Range { .. } => false,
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
