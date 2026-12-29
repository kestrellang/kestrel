//! `textDocument/inlayHint` — what the source leaves out.
//!
//! - The inferred type of a binding written without one: `let x`, a `for`
//!   loop's variable, a closure's parameter. The bindings of a destructuring
//!   get none, which would crowd the pattern.
//! - The parameter an unlabeled literal fills (`resize(width: 3, height: 4)`
//!   where the declaration takes no labels). Other arguments usually say
//!   what they are.

use kestrel_ast_builder::arg_binding::BindArg;
use kestrel_ast_builder::{Callable, FileId, Valued};
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::{HirCallArg, HirExpr, HirExprId};
use kestrel_hir_lower::{LocalSource, LoweredBody};
use kestrel_syntax_tree::{SyntaxKind, SyntaxNode};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::{ResolvedTy, TypedBody};
use tower_lsp_server::ls_types::{InlayHint, InlayHintKind, InlayHintLabel, InlayHintParams};

use crate::request::{DocumentCx, in_document};
use crate::semantic::{hir_expr_span, lowered_body};
use crate::server::SharedState;
use crate::ty_format::format_ty;

pub async fn handle(state: SharedState, params: InlayHintParams) -> Option<Vec<InlayHint>> {
    let uri = params.text_document.uri;
    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            file,
            line_index,
            ..
        } = cx;
        let visible = cx.offset(params.range.start)..=cx.offset(params.range.end);
        let hints = hints_in(world, root, file)
            .into_iter()
            .filter(|h| visible.contains(&h.offset))
            .map(|h| InlayHint {
                position: line_index.offset_to_position(h.offset),
                label: InlayHintLabel::String(h.label),
                kind: Some(h.kind),
                text_edits: None,
                tooltip: None,
                padding_left: Some(false),
                padding_right: Some(h.kind == InlayHintKind::PARAMETER),
                data: None,
            });
        Some(hints.collect())
    })
    .await
}

struct Hint {
    offset: usize,
    label: String,
    kind: InlayHintKind,
}

/// Every hint in `file`.
fn hints_in(world: &World, root: Entity, file: Entity) -> Vec<Hint> {
    let mut hints = Vec::new();
    let bodies = world
        .iter_component::<Valued>()
        .filter(|(e, _)| world.get::<FileId>(*e).is_some_and(|f| f.0 == file));
    for (body, _) in bodies {
        let typed = world
            .query_context()
            .query(InferBody { entity: body, root });
        let (Some(lowered), Some(typed)) = (lowered_body(world, root, body), typed) else {
            continue;
        };
        hints.extend(type_hints(world, root, body, &lowered, &typed));
        hints.extend(parameter_hints(world, &lowered, &typed));
    }
    hints
}

/// `: Int64` after each binding that has no type of its own in the source.
/// The source map has no entry for a local the source does not spell
/// (`$iter`, an implicit `it`), so those never get a hint.
fn type_hints<'a>(
    world: &'a World,
    root: Entity,
    body: Entity,
    lowered: &'a LoweredBody,
    typed: &'a TypedBody,
) -> impl Iterator<Item = Hint> + 'a {
    lowered.body.locals.iter().filter_map(move |(id, _)| {
        let source = lowered.source_map.local_source(id)?;
        let ty = typed.local_types.get(&id)?;
        if matches!(ty, ResolvedTy::Error) || !lacks_type(world, body, source) {
            return None;
        }
        Some(Hint {
            offset: source.name.end().into(),
            label: format!(": {}", format_ty(world, root, ty)),
            kind: InlayHintKind::TYPE,
        })
    })
}

/// Whether `source` is the whole pattern of a `let`, `for` or closure
/// parameter that declares no type.
fn lacks_type(world: &World, body: Entity, source: &LocalSource) -> bool {
    let binding = kestrel_ast_builder::syntax::resolve(world, body, &source.binding);
    let owner = binding.and_then(|binding| {
        if binding.kind() != SyntaxKind::BindingPattern {
            return Some(binding);
        }
        let pattern = binding.parent()?;
        (pattern.kind() == SyntaxKind::Pattern).then(|| pattern.parent())?
    });
    let has_type = |n: &SyntaxNode| n.children().any(|c| c.kind() == SyntaxKind::Ty);
    owner.is_some_and(|n| {
        matches!(
            n.kind(),
            SyntaxKind::VariableDeclaration | SyntaxKind::ForPattern | SyntaxKind::ClosureParam
        ) && !has_type(&n)
    })
}

/// `width:` before each literal that fills a parameter without a label.
fn parameter_hints<'a>(
    world: &'a World,
    lowered: &'a LoweredBody,
    typed: &'a TypedBody,
) -> impl Iterator<Item = Hint> + 'a {
    let exprs = &lowered.body.exprs;
    exprs.iter().flat_map(move |(id, expr)| {
        let (callee, args): (Option<Entity>, &[HirCallArg]) = match expr {
            HirExpr::Call { callee, args, .. } => (called(lowered, typed, id, *callee), args),
            HirExpr::MethodCall { args, .. } => (typed.resolutions.get(&id).copied(), args),
            _ => (None, &[]),
        };
        let bound: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let params = callee
            .and_then(|e| world.get::<Callable>(e))
            .map(|c| c.arg_params(&bound))
            .unwrap_or_default();
        args.iter().zip(params).filter_map(|(arg, param)| {
            let name = &param?.name;
            let literal = matches!(exprs[arg.value], HirExpr::Literal { .. });
            (literal && arg.label.is_none() && !name.is_empty()).then(|| Hint {
                offset: hir_expr_span(&exprs[arg.value]).start,
                label: format!("{name}:"),
                kind: InlayHintKind::PARAMETER,
            })
        })
    })
}

/// The declaration a `Call` calls: the one inference picked, else the one
/// its callee names.
fn called(
    lowered: &LoweredBody,
    typed: &TypedBody,
    call: HirExprId,
    callee: HirExprId,
) -> Option<Entity> {
    let resolved = typed.resolutions.get(&call).copied();
    resolved.or(match &lowered.body.exprs[callee] {
        HirExpr::Def(entity, _, _) => Some(*entity),
        _ => None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    fn collect_hints(src: &str) -> Vec<(usize, String)> {
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/inlay.ks", src.into());
        c.build(f);
        let driver = kestrel_compiler_driver::CompilerDriver::new(&c);
        let _ = driver.infer_all();
        hints_in(c.world(), c.root(), f)
            .into_iter()
            .map(|h| (h.offset, h.label))
            .collect()
    }

    #[test]
    fn hint_for_simple_let() {
        // Without stdlib loaded, integer literal defaulting falls back to
        // Error — drive the type via a known-typed parameter instead.
        let src = "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P) { let x = p; }\n";
        let hints = collect_hints(src);
        assert_eq!(hints.len(), 1, "{:?}", hints);
        let name_end = src.find("let x =").unwrap() + "let x".len();
        assert_eq!(hints[0].0, name_end);
        assert!(hints[0].1.contains("P"), "label = {:?}", hints[0].1);
    }

    #[test]
    fn hint_for_var_binding() {
        let src = "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P) { var x = p; }\n";
        let hints = collect_hints(src);
        assert_eq!(hints.len(), 1, "{:?}", hints);
        assert!(hints[0].1.contains("P"), "{:?}", hints[0].1);
    }

    #[test]
    fn no_hint_when_type_annotated() {
        let src = "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P) { let x: P = p; }\n";
        let hints = collect_hints(src);
        assert!(hints.is_empty(), "{:?}", hints);
    }

    #[test]
    fn no_hint_for_destructured_let() {
        let src =
            "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P, q: P) { let (a, b) = (p, q); }\n";
        let hints = collect_hints(src);
        assert!(hints.is_empty(), "{:?}", hints);
    }

    #[test]
    fn hint_for_closure_parameter() {
        let src = "module T\nfunc apply(f: (lang.i64) -> lang.i64) -> lang.i64 { f(1) }\n\
                   func g() -> lang.i64 { apply({ (n) in n }) }\n";
        let at = src.find("(n)").unwrap() + "(n".len();
        let hints = collect_hints(src);
        assert!(hints.contains(&(at, ": lang.i64".to_string())), "{hints:?}");
    }

    #[test]
    fn literals_name_the_parameter_they_fill() {
        let src = "module T\nfunc size(width: lang.i64, by height: lang.i64) {}\n\
                   func g(n: lang.i64) { size(3, by: 4); size(n, by: 4) }\n";
        let labels: Vec<(usize, String)> = collect_hints(src);
        assert_eq!(labels, [(src.find("3,").unwrap(), "width:".to_string())]);
    }
}
