//! Inverse of go-to-definition: every place in the program that names a
//! symbol.
//!
//! [`uses`] asks [`FileNames`] what each identifier spelled like the symbol
//! names, so references and definition can't disagree, and a site is always
//! exactly the identifier. A file that never spells the name is skipped
//! unread, and only bodies that spell it are inferred.
//!
//! A few uses spell nothing: `a + b` calls `add`, `for` calls `next`,
//! `Point(x: 1)` calls an initializer. Those come from inference's
//! `resolutions` ([`unspelled_uses`]), and only for declarations that can be
//! used that way.

use std::collections::HashSet;

use kestrel_ast_builder::{DeclSpan, FilePath, Name, NodeKind, Valued};
use kestrel_compiler::SourceText;
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::{HirExpr, HirExprId};
use kestrel_hir::res::LocalId;
use kestrel_hir_lower::LoweredBody;
use kestrel_name_res::resolve_builtin::BuiltinIndex;
use kestrel_span::Span;
use kestrel_syntax_tree::utils::get_name_span;
use kestrel_syntax_tree::{SyntaxKind, SyntaxNode, SyntaxToken};
use kestrel_type_infer::InferBody;

use crate::names::{FileNames, Role};
use crate::semantic::{Target, entity_file, hir_expr_span, local_name_site, lowered_body};

/// One place a symbol is named: the name itself, or the operator or call that
/// uses it unnamed.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ReferenceSite {
    pub file: Entity,
    pub span: Span,
}

/// Every site that names `target`, and its declaration when asked, in file
/// and source order: in `only`, or in the whole program.
pub fn sites(
    world: &World,
    root: Entity,
    target: &Target,
    include_declaration: bool,
    only: Option<Entity>,
) -> Vec<ReferenceSite> {
    let in_scope = |file: Entity| only.is_none_or(|f| f == file);
    let mut sites = match target {
        Target::Entity(e) => references_in(world, root, *e, in_scope),
        Target::Local { body, id } => local_references(world, *body, root, *id),
    };
    if include_declaration {
        sites.extend(declaration_site(world, root, target).filter(|s| in_scope(s.file)));
    }
    in_order(sites)
}

/// Where `target` is declared: its name, or the whole declaration of one
/// that has none (`init`). `None` for a local the source does not spell.
pub fn declaration_site(world: &World, root: Entity, target: &Target) -> Option<ReferenceSite> {
    let (file, span) = match target {
        Target::Local { body, id } => local_name_site(world, root, *body, *id)?,
        Target::Entity(e) => {
            let decl = world.get::<DeclSpan>(*e)?.0.clone();
            let name = kestrel_ast_builder::syntax::cst_node(world, *e)
                .and_then(|cst| get_name_span(&cst, decl.file_id));
            (entity_file(world, *e)?, name.unwrap_or(decl))
        },
    };
    Some(ReferenceSite { file, span })
}

fn in_order(mut sites: Vec<ReferenceSite>) -> Vec<ReferenceSite> {
    sites.sort_by_key(|s| (s.file.index(), s.span.start, s.span.end));
    sites.dedup();
    sites
}

/// Find every reference to `target` in the program.
pub fn references_to(world: &World, root: Entity, target: Entity) -> Vec<ReferenceSite> {
    references_in(world, root, target, |_| true)
}

fn references_in(
    world: &World,
    root: Entity,
    target: Entity,
    in_scope: impl Fn(Entity) -> bool,
) -> Vec<ReferenceSite> {
    let mut sites = Vec::new();
    if let Some(name) = world.get::<Name>(target) {
        for (file, source) in world.iter_component::<SourceText>() {
            if world.has::<FilePath>(file) && in_scope(file) && source.0.contains(&name.0) {
                sites.extend(spelled_uses(world, root, file, &name.0, target));
            }
        }
    }
    if can_be_used_unspelled(world, root, target) {
        sites.extend(unspelled_uses(world, root, target, in_scope));
    }
    in_order(sites)
}

/// The identifiers in `file` that name `target`: those spelled `name`, or
/// spelled as an alias an import gives it.
fn spelled_uses(
    world: &World,
    root: Entity,
    file: Entity,
    name: &str,
    target: Entity,
) -> Vec<ReferenceSite> {
    let Some(names) = FileNames::new(world, root, file) else {
        return Vec::new();
    };
    let own_name = declaration_site(world, root, &Target::Entity(target));
    let aliases = import_aliases(&names, name);
    names
        .identifiers()
        .filter(|t| t.text() == name || aliases.contains(t.text()))
        .filter(|t| names.role(t) == Role::Symbol(Target::Entity(target)))
        .map(|t| token_site(file, &t))
        .filter(|site| own_name.as_ref() != Some(site))
        .collect()
}

/// The names `import … as` gives to something called `name` in this file.
fn import_aliases(names: &FileNames<'_>, name: &str) -> HashSet<String> {
    let mut aliases = HashSet::new();
    let mut last = None::<SyntaxToken>;
    for token in names.identifiers() {
        let parent = token.parent();
        let item = parent.filter(|p| {
            matches!(
                p.kind(),
                SyntaxKind::ImportItem | SyntaxKind::ImportDeclaration
            )
        });
        if item.is_some() && last.as_ref().is_some_and(|l| l.text() == name) {
            aliases.insert(token.text().to_string());
        }
        last = Some(token);
    }
    aliases
}

fn token_site(file: Entity, token: &SyntaxToken) -> ReferenceSite {
    ReferenceSite {
        file,
        span: Span::new(file.index(), token.text_range().into()),
    }
}

/// Whether source can use `target` without writing its name: an initializer
/// or subscript is called through its type or value, and a `@builtin`
/// requirement (`add`, `next`, …) through the syntax that desugars to it. A
/// witness shares its requirement's name, which is how conformance matches
/// them.
fn can_be_used_unspelled(world: &World, root: Entity, target: Entity) -> bool {
    match world.get::<NodeKind>(target) {
        Some(NodeKind::Initializer | NodeKind::Subscript | NodeKind::Setter) => true,
        Some(NodeKind::Function) => {
            let builtins = world.query_context().query(BuiltinIndex { root });
            let name = world.get::<Name>(target);
            builtins.0.values().any(|b| {
                world.get::<NodeKind>(*b) == Some(&NodeKind::Function)
                    && world.get::<Name>(*b) == name
            })
        },
        _ => false,
    }
}

/// The calls that inference resolved to `target`.
fn unspelled_uses(
    world: &World,
    root: Entity,
    target: Entity,
    in_scope: impl Fn(Entity) -> bool,
) -> Vec<ReferenceSite> {
    let ctx = world.query_context();
    let mut sites = Vec::new();
    for (body, _) in world.iter_component::<Valued>() {
        if !entity_file(world, body).is_some_and(&in_scope) {
            continue;
        }
        let Some(typed) = ctx.query(InferBody { entity: body, root }) else {
            continue;
        };
        let calls = typed.resolutions.iter().filter(|(_, e)| **e == target);
        for (&call, _) in calls {
            sites.extend(call_site(world, root, body, call));
        }
    }
    sites
}

/// The part of `call` that stands for what it calls: the last name of the
/// callee, or the operator.
fn call_site(world: &World, root: Entity, body: Entity, call: HirExprId) -> Option<ReferenceSite> {
    let lowered = lowered_body(world, root, body)?;
    Some(ReferenceSite {
        file: entity_file(world, body)?,
        span: callee_span(world, body, &lowered, call),
    })
}

/// See [`call_site`]; the whole expression when neither applies.
pub fn callee_span(world: &World, body: Entity, lowered: &LoweredBody, call: HirExprId) -> Span {
    let whole = hir_expr_span(&lowered.body.exprs[call]);
    let node = lowered
        .source_map
        .expr_syntax(call)
        .and_then(|ptr| kestrel_ast_builder::syntax::resolve(world, body, &ptr));
    node.and_then(|n| callee_token(&n))
        .map_or(whole.clone(), |t| {
            Span::new(whole.file_id, t.text_range().into())
        })
}

fn callee_token(node: &SyntaxNode) -> Option<SyntaxToken> {
    let tokens = |n: &SyntaxNode| {
        n.children_with_tokens()
            .filter_map(|e| e.into_token())
            .filter(|t| !t.kind().is_trivia())
    };
    match node.kind() {
        SyntaxKind::Expression | SyntaxKind::ExprCall => callee_token(
            &node
                .children()
                .find(|n| n.kind() != SyntaxKind::ArgumentList)?,
        ),
        SyntaxKind::ExprPath => tokens(node)
            .filter(|t| t.kind() == SyntaxKind::Identifier)
            .last(),
        SyntaxKind::ExprImplicitMemberAccess => node
            .children()
            .find(|n| n.kind() == SyntaxKind::Name)
            .and_then(|n| tokens(&n).next()),
        SyntaxKind::ExprBinary
        | SyntaxKind::ExprUnary
        | SyntaxKind::ExprPostfix
        | SyntaxKind::ExprCompoundAssignment => tokens(node).next(),
        _ => None,
    }
}

/// Find references to a local within its owning body: every identifier the
/// body's source map records as naming it. Locals don't escape, so this
/// never crosses body boundaries. The declaration is not a reference (see
/// [`declaration_site`]).
pub fn local_references(
    world: &World,
    body_entity: Entity,
    root: Entity,
    local: LocalId,
) -> Vec<ReferenceSite> {
    let Some(file) = entity_file(world, body_entity) else {
        return Vec::new();
    };
    let Some(lowered) = lowered_body(world, root, body_entity) else {
        return Vec::new();
    };
    let names_local =
        |expr: HirExprId| matches!(lowered.body.exprs[expr], HirExpr::Local(id, _) if id == local);
    in_order(
        lowered
            .source_map
            .name_refs()
            .filter(|(_, expr)| names_local(*expr))
            .map(|(range, _)| ReferenceSite {
                file,
                span: Span::new(file.index(), range.into()),
            })
            .collect(),
    )
}

pub fn is_ident_char(c: char) -> bool {
    c == '_' || c.is_alphanumeric()
}

/// Does `span` literally spell `name` in `source`?
///
/// The single fail-closed predicate for "is this span actually the identifier
/// it claims to name?". Renaming rewrites the bytes under a span, so any span
/// that does not spell its own name will corrupt source when edited. Rename
/// takes a local's span from its body's source map (the declaring
/// identifier), never from `Local::span` — which covers a whole `let`
/// statement, is `Span::synthetic(0)` for a parameter, and borrows the
/// construct's span for a desugaring temporary — so this is defence in depth.
///
/// Deliberately *not* a `is_synthetic() || name.starts_with('$')` heuristic:
/// closure-destructure params (`_cparam_N`) get a real, non-synthetic span
/// (the closure's) and a name with no `$`, so both heuristics wave them
/// through. Text equality is the property we actually need, and it stays
/// correct for spans and synthetic names that don't exist yet.
pub fn span_spells_name(source: &str, span: &Span, name: &str) -> bool {
    source.get(span.start..span.end) == Some(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;
    use kestrel_hir_lower::LowerBody;

    /// Find the entity for a top-level decl named `name` in `file`.
    fn find_decl(world: &World, file: Entity, name: &str) -> Entity {
        use kestrel_ast_builder::{FileId as F, Name};
        for (e, n) in world.iter_component::<Name>() {
            if n.0 != name {
                continue;
            }
            if let Some(fid) = world.get::<F>(e)
                && fid.0 == file
            {
                return e;
            }
        }
        panic!("decl `{name}` not found in file");
    }

    #[test]
    fn references_to_function_picks_up_calls() {
        let mut c = Compiler::new();
        let src = "module Test\n\
                   func target() -> lang.i64 { 1 }\n\
                   func caller() -> lang.i64 { target() }\n";
        let f = c.set_source("/tmp/refs.ks", src.into());
        c.build(f);

        let target = find_decl(c.world(), f, "target");
        let refs = references_to(c.world(), c.root(), target);

        let texts: Vec<&str> = refs
            .iter()
            .map(|r| &src[r.span.start..r.span.end])
            .collect();
        assert!(
            texts.contains(&"target"),
            "expected `target` reference; got {texts:?}"
        );
    }

    #[test]
    fn references_to_function_excludes_unrelated_names() {
        let mut c = Compiler::new();
        let src = "module Test\n\
                   func a() -> lang.i64 { 1 }\n\
                   func b() -> lang.i64 { 2 }\n\
                   func c() -> lang.i64 { a() }\n";
        let f = c.set_source("/tmp/refs2.ks", src.into());
        c.build(f);

        let a = find_decl(c.world(), f, "a");
        let refs = references_to(c.world(), c.root(), a);
        assert_eq!(
            refs.len(),
            1,
            "expected exactly one reference to `a`, got {refs:?}"
        );
    }

    #[test]
    fn local_references_finds_within_body() {
        let mut c = Compiler::new();
        let src = "module Test\n\
                   func foo() -> lang.i64 {\n  \
                     let x = 1;\n  \
                     let y = x + x;\n  \
                     y\n\
                   }\n";
        let f = c.set_source("/tmp/local_refs.ks", src.into());
        c.build(f);

        let foo = find_decl(c.world(), f, "foo");
        let world = c.world();
        let ctx = world.query_context();
        let hir = ctx
            .query(LowerBody {
                entity: foo,
                root: c.root(),
            })
            .expect("hir");

        // Locate local `x` by name.
        let x_id = hir
            .locals
            .iter()
            .find(|(_, l)| l.name == "x")
            .map(|(id, _)| id)
            .expect("local x");

        let refs = local_references(world, foo, c.root(), x_id);
        // `x + x` lowers to a protocol call with two `Local(x)` operands. Two refs.
        assert_eq!(refs.len(), 2, "expected 2 refs to x, got {refs:?}");
    }
}
