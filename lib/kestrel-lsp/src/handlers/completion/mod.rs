//! `textDocument/completion`.
//!
//! [`place`] says from the tokens before the cursor what may be written
//! there; each place then gets its own list:
//!
//! * after `receiver.`: the members of its type, or what a module declares;
//! * after a bare `.`: the cases of the enum expected there;
//! * after `@`: the attributes, from the registry the compiler checks them
//!   against;
//! * in an `import`: modules, and inside its `(…)` what they declare;
//! * elsewhere: argument labels, names in scope, keywords, and names that an
//!   import would bring in, in that order.

mod keywords;
#[cfg(test)]
mod listing_tests;
mod place;

use std::collections::{HashMap, HashSet};

use kestrel_ast_builder::attrs::registry;
use kestrel_ast_builder::{
    Callable, FieldClass, FileId, Name, NodeKind, Static, TypeParams, Valued,
};
use kestrel_hecs::{Entity, QueryContext, World};
use kestrel_hir::body::{HirBody, HirExpr, HirPat};
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::{LowerBody, LowerCallableTypes};
use kestrel_ide::imports::{Importable, import_edit, importable, is_type};
use kestrel_name_res::{IsVisibleFrom, Scope, ScopeFor, TypeMembersByName};
use kestrel_syntax_tree::{SyntaxKind, SyntaxNode, SyntaxToken};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::{ResolvedTy, TypedBody};
use tower_lsp_server::ls_types::{
    CompletionItem, CompletionItemKind, CompletionItemLabelDetails, CompletionItemTag,
    CompletionList, CompletionParams, CompletionResponse, Documentation, InsertTextFormat,
    MarkupContent, MarkupKind, TextEdit,
};

use self::keywords::{keyword_item, keywords, top_level_snippets};
use self::place::{Container, Place, place_at};
use crate::handlers::signature_help::call_site_at;
use crate::names::FileNames;
use crate::request::{DocumentCx, in_document};
use crate::semantic::{self, Target};
use crate::server::SharedState;
use crate::syntax;

/// How many characters must be typed before names that need an import are
/// offered: with fewer there are hundreds.
const IMPORT_PREFIX: usize = 2;

pub async fn handle(state: SharedState, params: CompletionParams) -> Option<CompletionResponse> {
    let uri = params.text_document_position.text_document.uri;
    let pos = params.text_document_position.position;
    let snippets = state.lock().await.client.snippets;

    let list = in_document(&state, &uri, move |cx| {
        let mut list = complete(cx, cx.offset(pos))?;
        let is_snippet =
            |item: &CompletionItem| item.insert_text_format == Some(InsertTextFormat::SNIPPET);
        list.items.retain(|item| snippets || !is_snippet(item));
        Some(list)
    })
    .await?;

    Some(CompletionResponse::List(list))
}

/// What fits at `offset`, given the part of a word before it. `None` where
/// nothing does.
fn complete(cx: DocumentCx<'_>, offset: usize) -> Option<CompletionList> {
    let prefix = syntax::identifier_prefix(cx.line_index.text(), offset);
    let syntax = semantic::file_cst(cx.compiler, cx.file);
    let place = place_at(&syntax, offset - prefix.len());
    let ctx = cx.world.query_context();
    let mut is_incomplete = false;
    let mut items = match &place {
        Place::Nothing => return None,
        Place::Attribute => attributes(),
        Place::AttributeCase(def) => def.cases().map(enum_case).collect(),
        Place::Import => import_path(cx, offset - prefix.len()),
        Place::Member { receiver } => declared_in(cx, receiver)
            .or_else(|| member_completion(&ctx, cx.world, cx.root, cx.file, offset, prefix))
            .unwrap_or_default(),
        Place::ImplicitMember => implicit_members(cx, offset),
        Place::Accessor | Place::Operator => Vec::new(),
        Place::Declaration(Container::File) => top_level_snippets(),
        Place::Declaration(_) => Vec::new(),
        Place::Statement(_) | Place::Expression | Place::Type => {
            // The list for one letter leaves out what a second would add.
            is_incomplete = prefix.len() < IMPORT_PREFIX;
            names(cx, &place, prefix, offset)
        },
    };
    // A snippet stands in for its keyword only where the client takes them.
    items.extend(keywords(&place).into_iter().map(|word| {
        let item = keyword_item(word);
        ranked(item, Rank::Keyword)
    }));
    items.retain(|item| item.label.starts_with(prefix));
    Some(CompletionList {
        is_incomplete,
        items,
    })
}

/// Which group an item is listed in, first to last.
#[derive(Clone, Copy)]
enum Rank {
    Label = 0,
    Name = 1,
    Keyword = 2,
    Import = 3,
}

fn ranked(item: CompletionItem, rank: Rank) -> CompletionItem {
    CompletionItem {
        sort_text: Some(format!("{}{}", rank as u8, item.label)),
        ..item
    }
}

/// Labels, names in scope and names to import.
fn names(cx: DocumentCx<'_>, place: &Place, prefix: &str, offset: usize) -> Vec<CompletionItem> {
    let ctx = cx.world.query_context();
    let types_only = matches!(place, Place::Type);
    let enclosing = semantic::enclosing_decl_at(cx.world, cx.root, cx.file, offset);
    let mut items = if matches!(place, Place::Expression) {
        argument_labels(cx, offset - prefix.len())
    } else {
        Vec::new()
    };
    let mut in_scope =
        scope_completion(&ctx, cx.world, cx.root, prefix, enclosing, offset, cx.file);
    if types_only {
        in_scope.retain(|item| item.kind.is_some_and(names_a_type));
    }
    items.extend(in_scope.into_iter().map(|item| ranked(item, Rank::Name)));

    let context = enclosing.filter(|_| prefix.len() >= IMPORT_PREFIX);
    let names = context.and_then(|_| FileNames::new(cx.world, cx.root, cx.file));
    if let (Some(context), Some(names)) = (context, names) {
        let found = importable(cx.world, cx.root, context, |n| n.starts_with(prefix));
        items.extend(
            found
                .into_iter()
                .filter(|i| !types_only || is_type(cx.world, i.entity))
                .filter_map(|i| import_item(cx, &ctx, &names, i, prefix)),
        );
    }
    items
}

/// What completes a type: a type, or a module on the way to one.
fn names_a_type(kind: CompletionItemKind) -> bool {
    matches!(
        kind,
        CompletionItemKind::CLASS
            | CompletionItemKind::INTERFACE
            | CompletionItemKind::TYPE_PARAMETER
            | CompletionItemKind::MODULE
    )
}

/// A name from another module, with the edit that imports it.
fn import_item(
    cx: DocumentCx<'_>,
    ctx: &QueryContext<'_>,
    names: &FileNames<'_>,
    importable: Importable,
    prefix: &str,
) -> Option<CompletionItem> {
    let edit = import_edit(names, &importable)?;
    let item = CompletionItem {
        label_details: Some(CompletionItemLabelDetails {
            detail: None,
            description: Some(importable.module.clone()),
        }),
        additional_text_edits: Some(vec![TextEdit {
            range: cx.line_index.range_for(edit.range.start, edit.range.end),
            new_text: edit.new_text,
        }]),
        ..decl_item(ctx, cx.world, importable.entity, prefix)?
    };
    Some(ranked(item, Rank::Import))
}

// ===== Attributes =====

fn attributes() -> Vec<CompletionItem> {
    let item = |def: &registry::AttrDef| CompletionItem {
        label: def.name.into(),
        kind: Some(CompletionItemKind::KEYWORD),
        documentation: Some(Documentation::MarkupContent(MarkupContent {
            kind: MarkupKind::Markdown,
            value: def.doc.into(),
        })),
        ..Default::default()
    };
    registry::REGISTRY.iter().map(item).collect()
}

fn enum_case(name: &str) -> CompletionItem {
    CompletionItem {
        label: name.into(),
        kind: Some(CompletionItemKind::ENUM_MEMBER),
        ..Default::default()
    }
}

// ===== Modules =====

/// What the module that `name` names declares. `None` if it names no module.
fn declared_in(cx: DocumentCx<'_>, name: &SyntaxToken) -> Option<Vec<CompletionItem>> {
    let names = FileNames::new(cx.world, cx.root, cx.file)?;
    let at = usize::from(name.text_range().start());
    let Target::Entity(module) = names.target_at(at)? else {
        return None;
    };
    (cx.world.get::<NodeKind>(module) == Some(&NodeKind::Module))
        .then(|| module_items(cx, &names, module, |_| true))
}

/// The next part of the `import` path that ends at `start`.
fn import_path(cx: DocumentCx<'_>, start: usize) -> Vec<CompletionItem> {
    let Some(names) = FileNames::new(cx.world, cx.root, cx.file) else {
        return Vec::new();
    };
    // The words since `import`, and whether they lead into a `(…)`.
    let mut path = Vec::new();
    let mut in_list = false;
    for token in names.tokens() {
        if usize::from(token.text_range().end()) > start {
            break;
        }
        match token.kind() {
            SyntaxKind::Import => {
                path.clear();
                in_list = false;
            },
            SyntaxKind::LParen => in_list = true,
            SyntaxKind::Identifier if !in_list => path.push(token),
            _ => {},
        }
    }
    let Some(module) = names.module_named(path) else {
        return Vec::new();
    };
    module_items(cx, &names, module, |kind| {
        in_list != (*kind == NodeKind::Module)
    })
}

/// The declarations of `module` that `wanted` accepts and this file may use.
fn module_items(
    cx: DocumentCx<'_>,
    names: &FileNames<'_>,
    module: Entity,
    wanted: impl Fn(&NodeKind) -> bool,
) -> Vec<CompletionItem> {
    let ctx = cx.world.query_context();
    let context = names.module().unwrap_or(cx.root);
    let mut seen = HashSet::new();
    cx.world
        .children_of(module)
        .iter()
        .copied()
        .filter(|&child| cx.world.get::<NodeKind>(child).is_some_and(&wanted))
        .filter(|&target| ctx.query(IsVisibleFrom { target, context }))
        .filter_map(|child| decl_item(&ctx, cx.world, child, ""))
        .filter(|item| seen.insert(item.label.clone()))
        .collect()
}

// ===== Argument labels =====

/// `label: ` for each parameter the argument that starts at `start` may fill.
fn argument_labels(cx: DocumentCx<'_>, start: usize) -> Vec<CompletionItem> {
    let Some(call) = call_site_at(cx.world, cx.file, start, cx.root) else {
        return Vec::new();
    };
    // Only the start of an argument may be a label.
    let before = tokens_before(&call.arguments, start).last();
    let starts_argument =
        before.is_some_and(|t| matches!(t.kind(), SyntaxKind::LParen | SyntaxKind::Comma));
    if !starts_argument {
        return Vec::new();
    }
    // An unlabelled argument may stand for any parameter, so go by position.
    let active = call.active as usize;
    let mut labels: Vec<String> = Vec::new();
    for candidate in call.candidates {
        for label in open_labels(cx, candidate, active) {
            if !labels.contains(&label) {
                labels.push(label);
            }
        }
    }
    let item = |label: String| CompletionItem {
        label: format!("{label}:"),
        insert_text: Some(format!("{label}: ")),
        kind: Some(CompletionItemKind::FIELD),
        ..Default::default()
    };
    let labels = labels.into_iter().map(item);
    labels.map(|item| ranked(item, Rank::Label)).collect()
}

/// The tokens of `node` that end by `offset`, without whitespace.
fn tokens_before(node: &SyntaxNode, offset: usize) -> impl Iterator<Item = SyntaxToken> {
    node.descendants_with_tokens()
        .filter_map(|e| e.into_token())
        .filter(|t| !t.kind().is_trivia())
        .take_while(move |t| usize::from(t.text_range().end()) <= offset)
}

/// The labels of `callee`'s parameters from number `active` on, as far as one
/// can get by leaving out defaulted ones.
fn open_labels(cx: DocumentCx<'_>, callee: Entity, active: usize) -> Vec<String> {
    let mut labels = Vec::new();
    for callable in signatures(cx, callee) {
        for (label, has_default) in callable.into_iter().skip(active) {
            labels.extend(label);
            if !has_default {
                break;
            }
        }
    }
    labels
}

/// Each way to call `callee`: its parameters' labels, and whether each may be
/// left out. A type is called through its initializers, or, for a struct with
/// none, with a value for each field.
fn signatures(cx: DocumentCx<'_>, callee: Entity) -> Vec<Vec<(Option<String>, bool)>> {
    let world = cx.world;
    let of_callable = |entity: Entity| {
        let callable = world.get::<Callable>(entity)?;
        let label = |label: &Option<String>| label.clone().filter(|l| l != "_");
        let params = callable.params.iter();
        Some(
            params
                .map(|p| (label(&p.label), p.default_entity.is_some()))
                .collect(),
        )
    };
    if !matches!(
        world.get::<NodeKind>(callee),
        Some(NodeKind::Struct | NodeKind::Enum)
    ) {
        return of_callable(callee).into_iter().collect();
    }
    let inits = world.query_context().query(TypeMembersByName {
        type_entity: callee,
        name: "init".into(),
        context: cx.file,
        root: cx.root,
    });
    if !inits.is_empty() {
        return inits.iter().filter_map(|m| of_callable(m.entity)).collect();
    }
    let fields = world.children_of(callee).iter().filter(|&&field| {
        world
            .get::<FieldClass>(field)
            .is_some_and(FieldClass::is_declared_storage)
    });
    let memberwise = fields.map(|&field| {
        let name = world.get::<Name>(field).map(|n| n.0.clone());
        (name, world.has::<Valued>(field))
    });
    vec![memberwise.collect()]
}

// ===== Implicit members =====

/// The cases of the enum that is expected at `offset`, for `.|`, and the
/// type's static members.
fn implicit_members(cx: DocumentCx<'_>, offset: usize) -> Vec<CompletionItem> {
    let Some(body) = semantic::body_entity_at(cx.world, cx.file, offset) else {
        return Vec::new();
    };
    let expected = expected_type(cx, body, offset)
        .or_else(|| parameter_type(cx, offset).map(|entity| (entity, false)));
    let Some((entity, is_pattern)) = expected else {
        return Vec::new();
    };
    let ctx = cx.world.query_context();
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let members = ctx.query(kestrel_name_res::TypeMembers {
        type_entity: entity,
        root: cx.root,
    });
    for member in members.iter().map(|m| m.entity) {
        let is_case = cx.world.get::<NodeKind>(member) == Some(&NodeKind::EnumCase);
        if is_case || (!is_pattern && cx.world.has::<Static>(member)) {
            push_member_if_visible(
                &ctx, cx.world, cx.root, member, body, "", &mut out, &mut seen,
            );
        }
    }
    out
}

/// The nominal type of the parameter that the argument at `offset` fills.
/// Inference types an argument before it looks at the parameter, so an
/// unfinished `.` has no type there.
fn parameter_type(cx: DocumentCx<'_>, offset: usize) -> Option<Entity> {
    let call = call_site_at(cx.world, cx.file, offset, cx.root)?;
    let ctx = cx.world.query_context();
    call.candidates.into_iter().find_map(|entity| {
        let types = ctx.query(LowerCallableTypes {
            entity,
            root: cx.root,
        })?;
        match types.get(call.active as usize)?.as_ref()? {
            HirTy::Struct { entity, .. } | HirTy::Enum { entity, .. } => Some(*entity),
            _ => None,
        }
    })
}

/// The nominal type inference expects of the `.name` at `offset` in `body`,
/// and whether it is a pattern.
fn expected_type(cx: DocumentCx<'_>, body: Entity, offset: usize) -> Option<(Entity, bool)> {
    let lowered = semantic::lowered_body(cx.world, cx.root, body)?;
    let typed = cx.world.query_context().query(InferBody {
        entity: body,
        root: cx.root,
    })?;
    let nominal = |ty: &ResolvedTy| match ty {
        ResolvedTy::Named { entity, .. } => Some(*entity),
        ResolvedTy::Ref { pointee, .. } => match pointee.as_ref() {
            ResolvedTy::Named { entity, .. } => Some(*entity),
            _ => None,
        },
        _ => None,
    };
    let hir = &lowered.body;
    let around = |span: &kestrel_span::Span| span.start <= offset && offset <= span.end;

    let pattern = hir
        .pats
        .iter()
        .filter(|(_, pat)| matches!(pat, HirPat::ImplicitVariant { .. }))
        .filter(|(_, pat)| around(&semantic::hir_pat_span(pat)))
        .min_by_key(|(_, pat)| {
            let span = semantic::hir_pat_span(pat);
            span.end - span.start
        });
    if let Some((id, _)) = pattern {
        return Some((nominal(typed.implicit_variant_types.get(&id)?)?, true));
    }
    let (id, _) = hir
        .exprs
        .iter()
        .filter(|(_, expr)| matches!(expr, HirExpr::ImplicitMember { .. }))
        .filter(|(_, expr)| around(&semantic::hir_expr_span(expr)))
        .min_by_key(|(_, expr)| {
            let span = semantic::hir_expr_span(expr);
            span.end - span.start
        })?;
    Some((nominal(typed.expr_types.get(&id)?)?, false))
}

// ===== Member completion =====

/// Returns `Some(items)` when the cursor is at a member-access position
/// (the smallest HIR expression covering it is a `Field`). `None` means
/// the caller should fall through to scope completion.
///
/// `prefix` is the partial identifier already typed; we filter the
/// member list against it for client-side parity with scope completion.
fn member_completion(
    ctx: &QueryContext<'_>,
    world: &World,
    root: Entity,
    file_entity: Entity,
    offset: usize,
    prefix: &str,
) -> Option<Vec<CompletionItem>> {
    let body_entity = semantic::body_entity_at(world, file_entity, offset)?;
    let hir = ctx.query(LowerBody {
        entity: body_entity,
        root,
    })?;
    let typed = ctx.query(InferBody {
        entity: body_entity,
        root,
    })?;

    // Two paths: the HIR-Field path handles `foo.|` cleanly when the
    // parser produced a Field with HirName::Missing. The CST-Dot path
    // handles `foo.|\n    bar.x` where the parser greedily fuses the
    // newline-separated identifier into the path (so the HIR sees one
    // long Field chain whose spans don't cover the cursor).
    // Try the HIR-Field path first; treat ResolvedTy::Error like a miss so
    // we fall back to the CST-Dot locator. Error commonly arises when the
    // parser greedily fused the trailing dot into a longer expression
    // (e.g. `g().` followed by another statement → fused into a Call), and
    // the CST locator can still recover the real receiver.
    let receiver_ty = receiver_type_at_dot(&hir, &typed, world, root, ctx, offset)
        .filter(|ty| !matches!(ty, ResolvedTy::Error))
        .or_else(|| receiver_type_via_cst_dot(world, &hir, &typed, body_entity, offset))?;

    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    // `body_entity` is the visibility context: the enclosing body is where
    // the member is being named from. Same convention `signature_help` uses
    // when it passes `context` to `TypeMembersByName`.
    push_members_for_type(
        ctx,
        world,
        root,
        &receiver_ty,
        body_entity,
        prefix,
        &mut out,
        &mut seen,
    );
    if !prefix.is_empty() {
        out.retain(|it| it.label.starts_with(prefix));
    }
    Some(out)
}

/// Locate the smallest `HirExpr::Field` covering `offset` and return the
/// resolved type of its base expression. Returns `None` when the cursor
/// isn't at a member-access position (no Field in scope) or the base
/// type wasn't inferable (poisoned to `Error`, no entry in `expr_types`).
fn receiver_type_at_dot(
    hir: &HirBody,
    typed: &TypedBody,
    world: &World,
    root: Entity,
    ctx: &QueryContext<'_>,
    offset: usize,
) -> Option<ResolvedTy> {
    let field_id = smallest_field_at(hir, offset)?;
    let HirExpr::Field { base, .. } = &hir.exprs[field_id] else {
        return None;
    };
    let base_ty = typed.expr_types.get(base)?;

    // For static-member completion (`Foo.|`), the base expression is a
    // `Def(entity)` referring to a type — `expr_types` records that as a
    // first-class type value (e.g. the type itself, not an instance). We
    // unwrap that into a `Named { entity, args: [] }` so push_members
    // sees the type and lists its statics.
    if let HirExpr::Def(entity, _, _) = &hir.exprs[*base]
        && matches!(
            world.get::<NodeKind>(*entity),
            Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol | NodeKind::TypeAlias)
        )
    {
        let _ = (root, ctx);
        return Some(ResolvedTy::Named {
            entity: *entity,
            args: vec![],
        });
    }

    Some(base_ty.clone())
}

/// CST-based fallback for `receiver.|` when the parser greedily fused
/// the newline after the dot into a longer path expression. We find the
/// `.` token at or just before `offset`, take the preceding token range
/// (the path element to its left — `arr` in `arr.|`), and pull the
/// matching HIR expression out by exact-end-of-span.
fn receiver_type_via_cst_dot(
    world: &World,
    hir: &HirBody,
    typed: &TypedBody,
    body_entity: Entity,
    offset: usize,
) -> Option<ResolvedTy> {
    use kestrel_ast_builder::Valued;
    use kestrel_syntax_tree::SyntaxKind;
    use rowan::TextSize;

    world.get::<Valued>(body_entity)?;
    let cst = kestrel_ast_builder::syntax::valued_node(world, body_entity)?;
    let pos = TextSize::from(offset as u32);
    // Find the smallest Dot token whose end == cursor (or whose range
    // contains the cursor).
    let mut dot_end: Option<usize> = None;
    for tok in cst.descendants_with_tokens().filter_map(|e| e.into_token()) {
        if tok.kind() != SyntaxKind::Dot {
            continue;
        }
        let r = tok.text_range();
        if r.end() == pos || (r.start() <= pos && pos <= r.end()) {
            dot_end = Some(r.end().into());
            break;
        }
    }
    let dot_end = dot_end?;
    // Receiver = HIR expression whose span ends just before the dot.
    // We walk all expressions and find the one whose end == dot_start.
    let dot_start = dot_end - 1;
    let mut best: Option<(kestrel_hir::body::HirExprId, usize)> = None;
    for (id, expr) in hir.exprs.iter() {
        let s = semantic::hir_expr_span(expr);
        if s.end == dot_start {
            let len = s.end - s.start;
            if best.map(|(_, l)| len > l).unwrap_or(true) {
                best = Some((id, len));
            }
        }
    }
    let (recv_id, _) = best?;
    typed.expr_types.get(&recv_id).cloned()
}

/// Find the smallest `HirExpr::Field` whose span covers `offset`. Walks
/// every Field in the body — bodies are small enough that this is cheap;
/// avoids needing a parent-pointer in the HIR.
fn smallest_field_at(hir: &HirBody, offset: usize) -> Option<kestrel_hir::body::HirExprId> {
    let mut best: Option<(kestrel_hir::body::HirExprId, usize)> = None;
    for (id, expr) in hir.exprs.iter() {
        let HirExpr::Field { span, .. } = expr else {
            continue;
        };
        if span.start <= offset && offset <= span.end {
            let len = span.end - span.start;
            if best.map(|(_, l)| len < l).unwrap_or(true) {
                best = Some((id, len));
            }
        }
    }
    best.map(|(id, _)| id)
}

fn body_entity_containing(
    world: &World,
    file_entity: Entity,
    mut entity: Entity,
) -> Option<Entity> {
    loop {
        if world.get::<Valued>(entity).is_some()
            && world
                .get::<FileId>(entity)
                .map(|f| f.0 == file_entity)
                .unwrap_or(false)
        {
            return Some(entity);
        }
        entity = world.parent_of(entity)?;
    }
}

/// Push every member of `ty` that is visible from `context`.
///
/// Member discovery is delegated to name-res rather than hand-rolled: the
/// old walk (direct children + extension children) missed every
/// protocol-extension default on a concrete conformer — `map`/`filter` on
/// an `Iterator` type, the whole `Comparable` family, etc.
///
/// Only `ResolvedTy::Named` is handled. Type-parameter, opaque and `&T`
/// receivers are a separate gap (`TypeMembers` measures empty for a bare
/// type parameter) and are deliberately out of scope here.
fn push_members_for_type(
    ctx: &QueryContext<'_>,
    world: &World,
    root: Entity,
    ty: &ResolvedTy,
    context: Entity,
    prefix: &str,
    out: &mut Vec<CompletionItem>,
    seen: &mut HashSet<String>,
) {
    let entity = match ty {
        ResolvedTy::Named { entity, .. } => *entity,
        _ => return,
    };

    // Nested type declarations first: neither member query carries them
    // (`TypeMembers` accepts Callable/Gettable/TypeAlias/EnumCase,
    // `ProtocolMembers` only Callable/Gettable), so `Outer.Inner` would
    // vanish without this pass. Direct children only — the grammar makes a
    // nested type in an extension body unparseable (`ExtensionBodyItem` =
    // Function | Subscript | Initializer | TypeAlias | Field).
    for &child in world.children_of(entity) {
        if matches!(
            world.get::<NodeKind>(child),
            Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol)
        ) {
            push_member_if_visible(ctx, world, root, child, context, prefix, out, seen);
        }
    }

    // Two queries, deliberately not unified: they disagree on
    // `include_parent_direct_children`. A protocol inherits its parents'
    // *direct* requirements (`ProtocolMembers(Comparable)` includes
    // `Equatable::isEqual`); a conforming type does not — it only picks up
    // protocol-*extension* defaults. Routing a protocol through
    // `TypeMembers` would silently drop inherited requirements.
    if matches!(world.get::<NodeKind>(entity), Some(&NodeKind::Protocol)) {
        let members = ctx.query(kestrel_name_res::ProtocolMembers {
            protocol: entity,
            root,
        });
        for member in members.iter() {
            push_member_if_visible(ctx, world, root, member.entity, context, prefix, out, seen);
        }
        return;
    }

    // Emission order is Direct → Extension → ProtocolExtension and `seen`
    // keeps the first entry per key, so a type's own member shadows an
    // inherited default of the same name.
    let members = ctx.query(kestrel_name_res::TypeMembers {
        type_entity: entity,
        root,
    });
    for member in members.iter() {
        push_member_if_visible(ctx, world, root, member.entity, context, prefix, out, seen);
    }
}

/// The single visibility choke point for member completion.
///
/// `TypeMembers` / `ProtocolMembers` are deliberately unfiltered ("the
/// union of every candidate"); the filter normally lives in the
/// `*MembersByName` wrappers via `filter_members_by_name`. Since we consume
/// the unfiltered maps directly, the `IsVisibleFrom` check has to be
/// re-applied here — otherwise `private` / `fileprivate` members leak into
/// cross-module completion. `@sugarOnly` members are left out the same way
/// inference rejects them.
#[allow(clippy::too_many_arguments)]
fn push_member_if_visible(
    ctx: &QueryContext<'_>,
    world: &World,
    root: Entity,
    entity: Entity,
    context: Entity,
    prefix: &str,
    out: &mut Vec<CompletionItem>,
    seen: &mut HashSet<String>,
) {
    if !ctx.query(kestrel_name_res::IsVisibleFrom {
        target: entity,
        context,
    }) || kestrel_name_res::sugar_only_hidden(ctx, entity, context, root).is_some()
    {
        return;
    }
    push_member_entity(ctx, world, entity, prefix, out, seen);
}

fn push_member_entity(
    ctx: &QueryContext<'_>,
    world: &World,
    entity: Entity,
    prefix: &str,
    out: &mut Vec<CompletionItem>,
    seen: &mut HashSet<String>,
) {
    let Some(name) = world.get::<Name>(entity) else {
        return;
    };
    let Some(tags) = completion_tags(ctx, entity, prefix) else {
        return;
    };
    let kind = world.get::<NodeKind>(entity).cloned();
    if !seen.insert(format!("{}::{:?}", name.0, kind)) {
        return;
    }
    let item_kind = match kind {
        Some(NodeKind::Function) => CompletionItemKind::METHOD,
        Some(NodeKind::Field) => CompletionItemKind::FIELD,
        Some(NodeKind::Initializer) => CompletionItemKind::CONSTRUCTOR,
        Some(NodeKind::TypeAlias) => CompletionItemKind::TYPE_PARAMETER,
        Some(NodeKind::EnumCase) => CompletionItemKind::ENUM_MEMBER,
        Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol) => CompletionItemKind::CLASS,
        _ => return,
    };
    let detail = signature_detail(world, entity);
    out.push(CompletionItem {
        label: name.0.clone(),
        kind: Some(item_kind),
        detail,
        tags,
        ..Default::default()
    });
}

/// How completion shows a declaration. `None` leaves it out: it is
/// `@doc(.Hidden)` and the typed prefix doesn't already spell at least three
/// characters of its name (the caller has checked the prefix matches).
/// Otherwise the item's tags: `@deprecated` (or `@unavailable`) strikes it
/// through.
fn completion_tags(
    ctx: &QueryContext<'_>,
    entity: Entity,
    prefix: &str,
) -> Option<Option<Vec<CompletionItemTag>>> {
    if prefix.len() < 3 && kestrel_ast_builder::attrs::is_doc_hidden(ctx, entity) {
        return None;
    }
    let restricted = ctx
        .query(kestrel_ast_builder::attrs::UseRestrictionOf { entity })
        .is_some();
    Some(restricted.then(|| vec![CompletionItemTag::DEPRECATED]))
}

/// Build a one-line signature for `detail` — function arity, field type, etc.
/// Best-effort: skips heavy lifting and is empty when we can't tell cheaply.
fn signature_detail(world: &World, entity: Entity) -> Option<String> {
    if let Some(callable) = world.get::<Callable>(entity) {
        let params = callable
            .params
            .iter()
            .map(|p| {
                if let Some(label) = &p.label {
                    format!("{}: {}", label, p.name)
                } else {
                    p.name.clone()
                }
            })
            .collect::<Vec<_>>()
            .join(", ");
        return Some(format!("({})", params));
    }
    None
}

// ===== Scope completion =====

fn scope_completion(
    ctx: &QueryContext<'_>,
    world: &World,
    root: Entity,
    prefix: &str,
    enclosing: Option<Entity>,
    offset: usize,
    file_entity: Entity,
) -> Vec<CompletionItem> {
    let mut items: HashMap<String, CompletionItem> = HashMap::new();

    // 1. Locals in the enclosing body that are in scope at `offset`.
    if let Some(body_entity) = enclosing.and_then(|e| body_entity_containing(world, file_entity, e))
        && let Some(hir) = ctx.query(LowerBody {
            entity: body_entity,
            root,
        })
    {
        for (_id, local) in hir.locals.iter() {
            if local.span.start > offset {
                continue; // not yet in scope
            }
            if !local.name.starts_with(prefix) {
                continue;
            }
            items
                .entry(local.name.clone())
                .or_insert_with(|| CompletionItem {
                    label: local.name.clone(),
                    kind: Some(CompletionItemKind::VARIABLE),
                    ..Default::default()
                });
        }
    }

    // 2. Walk the ScopeFor chain from enclosing → root, collecting visible
    //    names. ScopeFor handles imports + auto-imports of std for us.
    let mut cursor = enclosing;
    while let Some(scope_entity) = cursor {
        let scope: std::sync::Arc<Scope> = ctx.query(ScopeFor {
            entity: scope_entity,
            root,
        });
        push_scope_names(ctx, world, &scope, prefix, &mut items);
        // Wildcard imports: walk their immediate children and offer names.
        for &source in &scope.wildcard_imports {
            for &child in world.children_of(source) {
                push_decl_name(ctx, world, child, prefix, &mut items);
            }
        }
        cursor = scope.parent;
    }

    // 3. Type parameters of any enclosing decl that has them (struct / func /
    //    extension): walk parent chain.
    let mut cursor = enclosing;
    while let Some(e) = cursor {
        if let Some(tps) = world.get::<TypeParams>(e) {
            for &tp in &tps.0 {
                push_decl_name(ctx, world, tp, prefix, &mut items);
            }
        }
        cursor = world.parent_of(e);
    }

    items.into_values().collect()
}

fn push_scope_names(
    ctx: &QueryContext<'_>,
    world: &World,
    scope: &Scope,
    prefix: &str,
    out: &mut HashMap<String, CompletionItem>,
) {
    for (name, entities) in &scope.declarations {
        if !name.starts_with(prefix) {
            continue;
        }
        let entity = entities[0];
        push_decl_name(ctx, world, entity, prefix, out);
        let _ = name;
    }
    for (name, entities) in &scope.selective_imports {
        if !name.starts_with(prefix) {
            continue;
        }
        let entity = entities[0];
        push_decl_name(ctx, world, entity, prefix, out);
        let _ = name;
    }
}

fn push_decl_name(
    ctx: &QueryContext<'_>,
    world: &World,
    entity: Entity,
    prefix: &str,
    out: &mut HashMap<String, CompletionItem>,
) {
    if let Some(item) = decl_item(ctx, world, entity, prefix) {
        out.entry(item.label.clone()).or_insert(item);
    }
}

/// How a declaration is listed outside its type. `None` for one that is not
/// (see [`completion_tags`]) or doesn't start with `prefix`.
fn decl_item(
    ctx: &QueryContext<'_>,
    world: &World,
    entity: Entity,
    prefix: &str,
) -> Option<CompletionItem> {
    let name = world.get::<Name>(entity)?;
    if !name.0.starts_with(prefix) || name.is_root() {
        return None;
    }
    let tags = completion_tags(ctx, entity, prefix)?;
    let kind = match world.get::<NodeKind>(entity) {
        Some(NodeKind::Function) => CompletionItemKind::FUNCTION,
        Some(NodeKind::Struct | NodeKind::Enum) => CompletionItemKind::CLASS,
        Some(NodeKind::Protocol) => CompletionItemKind::INTERFACE,
        Some(NodeKind::TypeAlias | NodeKind::TypeParameter) => CompletionItemKind::TYPE_PARAMETER,
        Some(NodeKind::Module) => CompletionItemKind::MODULE,
        Some(NodeKind::EnumCase) => CompletionItemKind::ENUM_MEMBER,
        _ => CompletionItemKind::VARIABLE,
    };
    Some(CompletionItem {
        label: name.0.clone(),
        kind: Some(kind),
        detail: signature_detail(world, entity),
        tags,
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    /// Phase 5 verification: `foo.|` (cursor right after the dot, no member
    /// typed) must produce member completions. Phases 1–3 made the parser
    /// recover the missing identifier as `HirName::Missing`, lowered the
    /// chain to a `HirExpr::Field` whose base is the receiver, and
    /// short-circuited inference to leave the base type intact. This test
    /// confirms the LSP picks up that base type and lists fields.
    #[test]
    fn member_completion_after_trailing_dot_lists_struct_fields() {
        let mut c = Compiler::new();
        let src = "module Test\n\
                   struct P { var x: lang.i64; var y: lang.i64 }\n\
                   func foo(p: P) { p. }\n";
        let f = c.set_source("/tmp/p.ks", src.into());
        c.build(f);

        // Cursor right after the dot in `p.`.
        let dot = src.rfind("p.").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();

        let items = member_completion(&ctx, world, root, f, dot, "")
            .expect("member completion should fire on `p.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x") && labels.contains("y"),
            "expected fields `x` and `y` in {:?}",
            labels
        );
    }

    /// Regression: typing `let z = p` (no semicolon) inside a function body
    /// must not bail out of the entire FunctionDeclaration. Parser recovery
    /// should keep the FunctionBody / CodeBlock structure intact so the
    /// LSP's `enclosing_decl_at` lands on the Function (not the Module),
    /// preventing top-level snippets (`protocol`, `extend`) from leaking
    /// in. Companion fix: a single missing-semicolon should not corrupt the
    /// surrounding body.
    #[test]
    fn malformed_statement_does_not_kill_function_decl() {
        use kestrel_syntax_tree::SyntaxKind;
        let src = "module Demo\nstruct P { var x: lang.i64 }\nfunc foo(p: P) {\n    let z = p\n}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/repro.ks", src.into());
        c.build(f);
        let cst = c.parse(f).tree();
        let kinds: Vec<_> = cst.descendants().map(|n| n.kind()).collect();
        assert!(
            kinds.contains(&SyntaxKind::FunctionBody),
            "FunctionBody must survive a missing-semicolon recovery; got {kinds:?}"
        );
    }

    /// Recovery diagnostics: parser-synthesised closing tokens (`;`, `}`,
    /// `)`) must surface as `expected …` diagnostics so the editor still
    /// shows the missing-token squiggle. Walks the compiler's reported
    /// diagnostics for each scenario.
    #[test]
    fn missing_token_recovery_emits_diagnostics() {
        let cases: &[(&str, &str, &str)] = &[
            (
                "missing `;`",
                "module D\nfunc f() {\n    let z = 42\n}\n",
                "expected `;`",
            ),
            (
                "missing `}` (function body)",
                "module D\nfunc f() {\n    let z = 42;\n",
                "expected `}`",
            ),
            (
                "missing `)`",
                "module D\nfunc f() {\n    let z = (42;\n}\n",
                "expected `)`",
            ),
            (
                "missing `}` (closure)",
                "module D\nfunc f() {\n    let g = { 42\n}\n",
                "expected `}`",
            ),
        ];
        for (label, src, want) in cases {
            // Exact LSP path: rebuild_compiler builds via set_source +
            // compiler.build, then driver runs infer_all/analyze_all, then
            // compiler.diagnostics() collects everything.
            let mut c = Compiler::new();
            let f = c.set_source("/tmp/diag.ks", (*src).into());
            c.build(f);
            let driver = kestrel_compiler_driver::CompilerDriver::new(&c);
            let _ = driver.infer_all();
            let _ = driver.analyze_all(false);
            let diags = c.diagnostics();
            let msgs: Vec<String> = diags.iter().map(|d| d.message.clone()).collect();
            // Diagnostic must carry the sink's file_id, not the chumsky
            // span's default `0` — the LSP's file_id → URL map drops
            // any diagnostic whose label points at a file_id it doesn't know.
            assert!(
                diags
                    .iter()
                    .all(|d| d.labels.iter().all(|l| l.file_id == f.index())),
                "[{label}] expected diagnostic file_id == {} for {msgs:?}",
                f.index()
            );
            assert!(
                msgs.iter().any(|m| m.contains(want)),
                "[{label}] expected compiler diagnostic containing {want:?}; got {msgs:?}"
            );
        }
    }

    /// Regression: `arr.|` followed by `arr.chunks();` on the next line.
    /// The parser greedily fuses both into one path expression, so HIR
    /// Field spans don't cover the cursor. The CST-Dot fallback in
    /// `receiver_type_via_cst_dot` finds the receiver via the `.` token's
    /// left sibling instead of relying on `smallest_field_at`.
    #[test]
    fn member_completion_with_following_statement() {
        let src = "module Demo\nstruct P { var x: lang.i64; var y: lang.i64 }\nfunc f(p: P) {\n    p.\n    p.x;\n}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/i1a.ks", src.into());
        c.build(f);
        let cur = src.find("p.\n").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `p.` even with following stmt");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x") && labels.contains("y"),
            "expected fields x, y; got {:?}",
            labels
        );
    }

    /// Companion: with the missing-semicolon parser recovery in place, the
    /// trailing-dot in `let z = p.` should still resolve to a Field over
    /// the `p` receiver, so member completion lists struct fields rather
    /// than falling through to scope/snippet completion.
    #[test]
    fn member_completion_after_dot_in_let_rhs() {
        let src = "module Demo\nstruct P { var x: lang.i64; var y: lang.i64 }\nfunc foo(p: P) {\n    let z = p.\n}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/letrhs.ks", src.into());
        c.build(f);
        let cur = src.find("p.").unwrap() + 2; // right after the dot
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire for `let z = p.|`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x") && labels.contains("y"),
            "expected fields x, y in {:?}",
            labels
        );
    }

    /// Method-chain receiver: `a.b.c.|` must complete on `c`'s type.
    #[test]
    fn member_completion_on_chained_receiver() {
        let src = "module T\nstruct C { var z: lang.i64 }\nstruct B { var c: C }\nstruct A { var b: B }\nfunc f(a: A) { a.b.c. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/chain.ks", src.into());
        c.build(f);
        let cur = src.find("a.b.c.").unwrap() + "a.b.c.".len();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `a.b.c.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("z"),
            "expected field z on C; got {:?}",
            labels
        );
    }

    /// Call-receiver: `g().|` must complete on the return type of `g`.
    #[test]
    fn member_completion_on_call_receiver() {
        let src = "module T\nstruct R { var x: lang.i64 }\nfunc g() -> R { R(x: 1) }\nfunc h() { g(). }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/call.ks", src.into());
        c.build(f);
        let cur = src.find("g().").unwrap() + "g().".len();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `g().`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x"),
            "expected field x on R; got {:?}",
            labels
        );
    }

    /// Parenthesised receiver: `(a.b).|` must complete on `b`'s type.
    #[test]
    fn member_completion_on_paren_receiver() {
        let src = "module T\nstruct C { var z: lang.i64 }\nstruct B { var c: C }\nstruct A { var b: B }\nfunc f(a: A) { (a.b). }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/paren.ks", src.into());
        c.build(f);
        let cur = src.find("(a.b).").unwrap() + "(a.b).".len();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `(a.b).`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("c"),
            "expected field c on B; got {:?}",
            labels
        );
    }

    /// Method-chain receiver followed by another statement: parser greedily
    /// fuses the chain into the next line. CST-Dot fallback must locate the
    /// trailing `.` and find the `a.b.c` receiver to its left.
    #[test]
    fn member_completion_on_chain_with_following_stmt() {
        let src = "module T\nstruct C { var z: lang.i64 }\nstruct B { var c: C }\nstruct A { var b: B }\nfunc f(a: A) {\n    a.b.c.\n    a.b.c.z;\n}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/chain_follow.ks", src.into());
        c.build(f);
        let cur = src.find("a.b.c.\n").unwrap() + "a.b.c.".len();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `a.b.c.|` with following stmt");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("z"),
            "expected field z on C; got {:?}",
            labels
        );
    }

    /// Call receiver followed by another statement.
    #[test]
    fn member_completion_on_call_with_following_stmt() {
        let src = "module T\nstruct R { var x: lang.i64 }\nfunc g() -> R { R(x: 1) }\nfunc h() {\n    g().\n    g().x;\n}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/call_follow.ks", src.into());
        c.build(f);
        let cur = src.find("g().\n").unwrap() + "g().".len();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `g().|` with following stmt");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x"),
            "expected field x on R; got {:?}",
            labels
        );
    }

    /// F39: a protocol-extension default must show up on a concrete
    /// conformer. The old hand-rolled walk only looked at the type's own
    /// children and extensions targeting the type itself, so every
    /// `extend SomeProtocol { ... }` default (`Comparable`'s comparison
    /// family, all ~16 `extend Iterator` combinators) was invisible.
    #[test]
    fn member_completion_includes_protocol_extension_default() {
        let src = "module T\n\
                   protocol Greeter { func name() -> lang.i64 }\n\
                   extend Greeter { public func greet() -> lang.i64 { 7 } }\n\
                   struct P: Greeter {\n\
                   \x20   var x: lang.i64;\n\
                   \x20   func name() -> lang.i64 { 1 }\n\
                   }\n\
                   func f(p: P) { p. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/protoext.ks", src.into());
        c.build(f);
        let cur = src.rfind("p. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `p.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("greet"),
            "protocol-extension default `greet` must be offered on conformer P; got {:?}",
            labels
        );
        assert!(
            labels.contains("x") && labels.contains("name"),
            "direct members must still be offered; got {:?}",
            labels
        );
    }

    /// F39: the protocol-extension default must flow through *inherited*
    /// protocols too — `ConformingProtocols` is transitive, so a default on
    /// `Base` reaches a type that only declares conformance to `Derived`.
    #[test]
    fn member_completion_includes_inherited_protocol_extension_default() {
        let src = "module T\n\
                   protocol Base { func baseFn() -> lang.i64 }\n\
                   extend Base { public func baseDefault() -> lang.i64 { 3 } }\n\
                   protocol Derived: Base { func derivedFn() -> lang.i64 }\n\
                   struct S: Derived {\n\
                   \x20   var x: lang.i64;\n\
                   \x20   func baseFn() -> lang.i64 { 1 }\n\
                   \x20   func derivedFn() -> lang.i64 { 2 }\n\
                   }\n\
                   func f(s: S) { s. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/inherited.ks", src.into());
        c.build(f);
        let cur = src.rfind("s. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `s.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("baseDefault"),
            "inherited protocol-extension default `baseDefault` must be offered; got {:?}",
            labels
        );
    }

    /// F39: `TypeMembers` is deliberately *not* visibility-filtered (it is
    /// "the union of every candidate"), so completion has to apply
    /// `IsVisibleFrom` itself. Completing from another module must not
    /// offer `private` / `fileprivate` members.
    #[test]
    fn member_completion_hides_cross_module_private_and_fileprivate() {
        let a_src = "module A\n\
                     public struct S {\n\
                     \x20   public var x: lang.i64;\n\
                     \x20   private func hidden() -> lang.i64 { 1 }\n\
                     \x20   fileprivate func fp() -> lang.i64 { 2 }\n\
                     }\n";
        let b_src = "module B\n\
                     import A.(S)\n\
                     func f(s: S) { s. }\n";
        let mut c = Compiler::new();
        let fa = c.set_source("/tmp/f39_a.ks", a_src.into());
        c.build(fa);
        let fb = c.set_source("/tmp/f39_b.ks", b_src.into());
        c.build(fb);
        let cur = b_src.rfind("s. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, fb, cur, "")
            .expect("member completion should fire on `s.` across modules");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("x"),
            "public field `x` must be offered; got {:?}",
            labels
        );
        assert!(
            !labels.contains("hidden"),
            "private member must not leak across modules; got {:?}",
            labels
        );
        assert!(
            !labels.contains("fp"),
            "fileprivate member must not leak across files; got {:?}",
            labels
        );
    }

    /// F39 guard: neither `TypeMembers` nor `ProtocolMembers` accepts a
    /// nested Struct/Enum/Protocol child (their filters are
    /// Callable/Gettable/TypeAlias/EnumCase and Callable/Gettable), so the
    /// dedicated nested-types pass is load-bearing — a naive swap to the
    /// member queries would silently drop `Outer.Inner`.
    #[test]
    fn member_completion_includes_nested_type() {
        let src = "module T\n\
                   struct Outer {\n\
                   \x20   var x: lang.i64;\n\
                   \x20   struct Inner { var y: lang.i64 }\n\
                   }\n\
                   func f(o: Outer) { o. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/nested.ks", src.into());
        c.build(f);
        let cur = src.rfind("o. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `o.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            labels.contains("Inner"),
            "nested type `Inner` must be offered; got {:?}",
            labels
        );
        assert!(
            labels.contains("x"),
            "direct field `x` must still be offered; got {:?}",
            labels
        );
    }

    /// F39: `TypeMembers` emits Direct → Extension → ProtocolExtension and
    /// `seen` keeps the first entry per `name::kind` key, so a type's own
    /// method shadows a same-named protocol-extension default — exactly
    /// once, with the direct declaration's signature.
    #[test]
    fn member_completion_direct_member_shadows_protocol_default() {
        let src = "module T\n\
                   protocol Greeter { func name() -> lang.i64 }\n\
                   extend Greeter { public func greet() -> lang.i64 { 7 } }\n\
                   struct P: Greeter {\n\
                   \x20   var x: lang.i64;\n\
                   \x20   func name() -> lang.i64 { 1 }\n\
                   \x20   func greet(loudly: lang.i64) -> lang.i64 { loudly }\n\
                   }\n\
                   func f(p: P) { p. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/shadow.ks", src.into());
        c.build(f);
        let cur = src.rfind("p. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `p.`");
        let greets: Vec<&CompletionItem> = items.iter().filter(|i| i.label == "greet").collect();
        assert_eq!(
            greets.len(),
            1,
            "exactly one `greet` item expected; got {:?}",
            greets
        );
        // The struct's own `greet` takes a parameter; the protocol default
        // takes none. Direct-wins means we see the parameterised signature.
        assert_eq!(
            greets[0].detail.as_deref(),
            Some("(loudly)"),
            "the direct declaration must win over the protocol-extension default"
        );
    }

    /// Sanity: outside of a member-access position (cursor in a bare
    /// identifier), `member_completion` must return `None` so the caller
    /// falls through to scope completion.
    #[test]
    fn member_completion_returns_none_for_bare_identifier() {
        let mut c = Compiler::new();
        let src = "module Test\nfunc foo() { let x = 42; x }\n";
        let f = c.set_source("/tmp/q.ks", src.into());
        c.build(f);
        let cursor = src.rfind("x").unwrap();
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cursor, "");
        assert!(items.is_none(), "should fall through to scope: {:?}", items);
    }

    /// `@doc(.Hidden)` members stay out of completion until the typed prefix
    /// spells three characters of the name; `@deprecated` ones are offered
    /// with the deprecated tag.
    #[test]
    fn member_completion_hides_doc_hidden_and_tags_deprecated() {
        let src = "module T\n\
                   struct P {\n\
                   \x20   var x: lang.i64;\n\
                   \x20   @doc(.Hidden) func secretHook() -> lang.i64 { 1 }\n\
                   \x20   @deprecated func oldName() -> lang.i64 { 2 }\n\
                   }\n\
                   func f(p: P) { p. }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hidden.ks", src.into());
        c.build(f);
        let cur = src.rfind("p. ").unwrap() + 2;
        let world = c.world();
        let root = c.root();
        let ctx = world.query_context();
        let items = member_completion(&ctx, world, root, f, cur, "")
            .expect("member completion should fire on `p.`");
        let labels: HashSet<String> = items.iter().map(|i| i.label.clone()).collect();
        assert!(
            !labels.contains("secretHook"),
            "hidden member offered: {:?}",
            labels
        );
        let old = items
            .iter()
            .find(|i| i.label == "oldName")
            .expect("oldName offered");
        assert_eq!(old.tags, Some(vec![CompletionItemTag::DEPRECATED]));

        let typed = member_completion(&ctx, world, root, f, cur, "sec").unwrap_or_default();
        assert!(
            typed.iter().any(|i| i.label == "secretHook"),
            "a 3-character prefix match must offer the hidden member"
        );
    }
}
