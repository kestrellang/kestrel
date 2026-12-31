//! Shared utilities for analyzers.
//!
//! Span extraction helpers for HIR nodes and entity info helpers.
//! When writing a new analyzer, use these instead of creating local versions.
//! If you need a new utility, add it here and update AGENTS.md.

use kestrel_ast_builder::{DeclSpan, Name, NodeKind, Valued};
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::body::*;
use kestrel_hir::res::LocalId;
use kestrel_span::Span;
use kestrel_syntax_tree::{SyntaxElement, SyntaxKind};
use kestrel_type_infer::result::ResolvedTy;

use crate::context::BodyContext;

// ===== Mutability =====

/// True if `local` is a closure parameter whose convention was inferred to
/// `MutBorrow` (#106) — a mutable binding even without a `mutating` annotation
/// (the convention came from the expected type). Explicitly-`mutating` params
/// already carry `Local.is_mut == true`, so this only adds the inferred case.
///
/// Single source of truth for the inferred-mutability relaxation shared by the
/// assignment (E200/E201) and access-mode (E203) analyzers.
pub fn is_mut_borrow_param(cx: &BodyContext<'_>, local: LocalId) -> bool {
    for (id, expr) in cx.hir.exprs.iter() {
        let HirExpr::Closure { params, .. } = expr else {
            continue;
        };
        let Some(j) = params.iter().position(|p| p.local == local) else {
            continue;
        };
        // A literal with its own type is called as its `sig`.
        let sig = match cx.typed.expr_types.get(&id) {
            Some(ResolvedTy::Closure { sig, .. }) => Some(sig.as_ref()),
            other => other,
        };
        return matches!(
            sig,
            Some(ResolvedTy::Function { conventions, .. })
                if conventions.get(j) == Some(&kestrel_ast::ParamConvention::MutBorrow)
        );
    }
    false
}

/// Which assignments of this body fill an empty place, and what needs a place
/// filled before it is (`kestrel_type_infer::init_flow`).
pub fn init_flow(cx: &BodyContext<'_>) -> std::sync::Arc<kestrel_type_infer::InitFlowMap> {
    cx.query.query(kestrel_type_infer::InitFlow {
        entity: cx.entity,
        root: cx.root,
    })
}

/// The stored field `expr` names on `self`, in an initializer (`self.x`).
pub fn init_self_field(cx: &BodyContext<'_>, expr: HirExprId) -> Option<Entity> {
    if cx.query.get::<NodeKind>(cx.entity) != Some(&NodeKind::Initializer) {
        return None;
    }
    let HirExpr::Field { base, .. } = &cx.hir.exprs[expr] else {
        return None;
    };
    let on_self = matches!(&cx.hir.exprs[*base], HirExpr::Local(l, _)
        if cx.hir.params.first() == Some(l));
    let field = *cx.typed.resolutions.get(&expr)?;
    let stored = cx
        .query
        .get::<kestrel_ast_builder::FieldClass>(field)
        .is_some_and(|c| c.is_stored_instance());
    (on_self && stored).then_some(field)
}

/// Whether `assign` points an initializer's still-empty reference field at its
/// value, which it then borrows rather than moves. A later assignment writes
/// through the reference.
pub fn sets_ref_field(cx: &BodyContext<'_>, assign: HirExprId, target: HirExprId) -> bool {
    init_self_field(cx, target).is_some()
        && ref_place(cx, target).is_some()
        && init_flow(cx).kind(assign) == kestrel_type_infer::AssignKind::Fill
}

/// Stage-1 references: is this expression a reference-typed PLACE, and is it
/// mutable? `Some(true)` = `&mutating T`, `Some(false)` = shared `&T`,
/// `None` = not a ref. Single source of truth for the ref-place fact shared
/// by the access-mode (E207) and assignment analyzers.
///
/// Two signals, either suffices: the recorded expression type (sufficient
/// but NOT necessary — solver ordering can pin a ret_borrow call's result
/// var to the pointee type before the member resolves), and the resolved
/// callee's `CallableRefReturn` (entity-keyed ground truth).
pub fn ref_place(cx: &BodyContext<'_>, expr_id: HirExprId) -> Option<bool> {
    // A member with a `mutating ref` accessor (`xs(at: i)`, `box.value`) is a
    // place like a stored field, not a reference value: its writability
    // follows its base. Its read type is the `ref` accessor's `&T`, which
    // would otherwise make `xs(at: 0).x = 1` look like a write through `&T`.
    if member_has_mutating_ref(cx, expr_id) {
        return None;
    }
    if let Some(ResolvedTy::Ref { mutating, .. }) = cx.typed.expr_types.get(&expr_id) {
        return Some(*mutating);
    }
    let callee_entity = match &cx.hir.exprs[expr_id] {
        HirExpr::MethodCall { .. } => cx.typed.resolutions.get(&expr_id).copied(),
        // Computed-property getter (`p.mutatingValue`) — resolves to the
        // getter callable, which may be ref-returning.
        HirExpr::Field { .. } => cx.typed.resolutions.get(&expr_id).copied(),
        HirExpr::Call { callee, .. } => match &cx.hir.exprs[*callee] {
            HirExpr::Def(entity, _, _) => Some(*entity),
            _ => cx.typed.resolutions.get(callee).copied(),
        },
        _ => None,
    }?;
    cx.query
        .query(kestrel_hir_lower::CallableRefReturn {
            entity: callee_entity,
            root: cx.root,
        })
        .map(|r| r.mutating)
}

/// The base a place reaches a STORED REFERENCE field through: `v` for
/// `v.p` and for the field subscript `v.base(i)`, when `p` / `base` is a
/// stored instance field of type `&T` / `&mutating T`. `None` otherwise.
///
/// A `&mutating` field gives no interior mutability: writing through it is
/// a write to the holder, so it needs the same mutable base a write to any
/// other field does (`let v: View` or a borrowing `self` can only read
/// through `v.p`). Shared by the assignment (E201) and access-mode (E204)
/// analyzers, which gate a `&mutating` [`ref_place`] /
/// [`field_subscript_ref`] answer on this base's mutability.
pub fn stored_ref_field_base(cx: &BodyContext<'_>, expr_id: HirExprId) -> Option<HirExprId> {
    let (field, base) = match &cx.hir.exprs[expr_id] {
        HirExpr::Field { base, .. } => (*cx.typed.resolutions.get(&expr_id)?, *base),
        HirExpr::MethodCall { receiver, .. } => {
            (*cx.typed.field_subscripts.get(&expr_id)?, *receiver)
        },
        _ => return None,
    };
    let stored = cx
        .query
        .get::<kestrel_ast_builder::FieldClass>(field)
        .is_some_and(|c| c.is_stored_instance());
    let ann = cx.query.get::<kestrel_ast_builder::TypeAnnotation>(field)?;
    (stored && matches!(ann.0, kestrel_ast::AstType::Ref { .. })).then_some(base)
}

/// A subscript on a stored REFERENCE field (`self.base(i)` with
/// `let base: &mutating Array[T]`): the place lives in the referent, so its
/// mutability is the field's reference kind — not the field's `let`/`var`
/// or its base's. `Some(true)` = through `&mutating`, `Some(false)` = through
/// shared `&`, `None` = not a field subscript, or the field isn't a ref.
/// Shared by the assignment (E201/E202/E208) and access-mode (E204/E207)
/// analyzers, mirroring how a plain `self.base` field read is classified by
/// [`ref_place`].
pub fn field_subscript_ref(cx: &BodyContext<'_>, expr_id: HirExprId) -> Option<bool> {
    if !matches!(cx.hir.exprs[expr_id], HirExpr::MethodCall { .. }) {
        return None;
    }
    let field = *cx.typed.field_subscripts.get(&expr_id)?;
    // Gate the forced lowering on the syntax (see `ast_contains_ref`).
    let ann = cx.query.get::<kestrel_ast_builder::TypeAnnotation>(field)?;
    if !matches!(ann.0, kestrel_ast::AstType::Ref { .. }) {
        return None;
    }
    match cx.query.query(kestrel_hir_lower::LowerTypeAnnotation {
        entity: field,
        root: cx.root,
    })? {
        kestrel_hir::ty::HirTy::Ref { mutating, .. } => Some(mutating),
        _ => None,
    }
}

/// Stage 1.5 accessor places: when `expr` is a member expression (`x(i)`,
/// `x.first`) whose member has a WRITE provider — a `mutating ref` accessor
/// OR a setter (the get→op→set writeback fallback) — return the BASE
/// expression: the member is a place PROJECTION and its mutability is the
/// base's. Returns None for read-only members, non-member exprs, stored
/// fields (no accessor children; the Field classify arm handles them), and
/// static members (their base is a type reference, not a place). Shared by
/// the access-mode classifier (which must consult this BEFORE the
/// `ref_place` type signal — a ref-provider member's read types `&T` and
/// would wrongly classify SharedRef) and the assignment analyzer's
/// compound-assign check.
pub fn accessor_place_mut_base(cx: &BodyContext<'_>, expr_id: HirExprId) -> Option<HirExprId> {
    let base = match &cx.hir.exprs[expr_id] {
        HirExpr::Call { callee, .. } => *callee,
        HirExpr::Field { base, .. } => *base,
        _ => return None,
    };
    let member = cx.typed.resolutions.get(&expr_id).copied()?;
    if !matches!(
        cx.query.get::<NodeKind>(member),
        Some(NodeKind::Subscript | NodeKind::Field)
    ) {
        return None;
    }
    if cx.query.has::<kestrel_ast_builder::Static>(member) {
        return None;
    }
    member_has_write_provider(cx, expr_id).then_some(base)
}

/// The effectful member a member expression resolves to, if any: failable
/// (`var first?: T`, `subscript(...)? -> T`) or throwing (`-> T throws E`).
/// Such a place may not exist (see `kestrel_ast_builder::is_effectful_place`).
pub fn failable_member(cx: &BodyContext<'_>, expr_id: HirExprId) -> Option<kestrel_hecs::Entity> {
    if !matches!(
        cx.hir.exprs[expr_id],
        HirExpr::Field { .. } | HirExpr::Call { .. } | HirExpr::MethodCall { .. }
    ) {
        return None;
    }
    let member = cx.typed.resolutions.get(&expr_id).copied()?;
    kestrel_ast_builder::is_effectful_place(cx.query, member).then_some(member)
}

/// Does the member `expr_id` resolves to (a subscript or computed property)
/// have a `mutating ref` accessor.
pub fn member_has_mutating_ref(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    if !matches!(
        cx.hir.exprs[expr_id],
        HirExpr::Field { .. } | HirExpr::Call { .. } | HirExpr::MethodCall { .. }
    ) {
        return false;
    }
    let Some(&member) = cx.typed.resolutions.get(&expr_id) else {
        return false;
    };
    cx.query
        .query(kestrel_hir_lower::PlaceAccessors { entity: member })
        .is_some_and(|info| info.mutating_ref_accessor.is_some())
}

/// Does the member `expr_id` resolves to (a subscript or computed property)
/// have a WRITE provider: a `mutating ref` accessor or a setter.
pub fn member_has_write_provider(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    let Some(&member) = cx.typed.resolutions.get(&expr_id) else {
        return false;
    };
    let has_mutating_ref = cx
        .query
        .query(kestrel_hir_lower::PlaceAccessors { entity: member })
        .is_some_and(|info| info.mutating_ref_accessor.is_some());
    has_mutating_ref || has_setter_child(cx, member)
}

/// Does `member` (a subscript or computed property) declare a `set`.
pub fn has_setter_child(cx: &BodyContext<'_>, member: kestrel_hecs::Entity) -> bool {
    cx.query
        .children_of(member)
        .iter()
        .any(|&c| cx.query.get::<NodeKind>(c) == Some(&NodeKind::Setter))
}

/// Syntactic pre-check: does this annotation mention a reference type
/// anywhere? Used to GATE forced lowering queries (ref analyzers must not
/// force `LowerTypeAnnotation`/`LowerCallableReturnType` on arbitrary
/// signatures — the forced lowering accumulates name-resolution diagnostics
/// for annotations nothing else lowers, e.g. protocol requirements in
/// no-stdlib tests).
pub fn ast_contains_ref(ty: &kestrel_ast::AstType) -> bool {
    use kestrel_ast::AstType;
    match ty {
        AstType::Ref { .. } => true,
        AstType::Named { segments, .. } => segments
            .iter()
            .any(|s| s.type_args.iter().any(ast_contains_ref)),
        AstType::Tuple(elems, _) => elems.iter().any(ast_contains_ref),
        AstType::Function {
            params,
            return_type,
            ..
        } => params.iter().any(ast_contains_ref) || ast_contains_ref(return_type),
        AstType::Array(inner, _) | AstType::Optional(inner, _) => ast_contains_ref(inner),
        AstType::Dictionary(k, v, _) => ast_contains_ref(k) || ast_contains_ref(v),
        AstType::Result { ok, err, .. } => ast_contains_ref(ok) || ast_contains_ref(err),
        AstType::Some { bounds, .. } => bounds.iter().any(ast_contains_ref),
        AstType::Any { .. } => ty.any_children().into_iter().any(ast_contains_ref),
        AstType::Unit(_) | AstType::Never(_) | AstType::Inferred(_) | AstType::Builtin(..) => false,
    }
}

// ===== Span extraction =====

/// Extract the span from any HirExpr variant.
pub fn expr_span(hir: &HirBody, id: HirExprId) -> Span {
    match &hir.exprs[id] {
        HirExpr::Literal { span, .. }
        | HirExpr::Local(_, span)
        | HirExpr::Def(_, _, span)
        | HirExpr::TypeRef { span, .. }
        | HirExpr::OverloadSet { span, .. }
        | HirExpr::Borrow { span, .. }
        | HirExpr::Field { span, .. }
        | HirExpr::TupleIndex { span, .. }
        | HirExpr::ImplicitMember { span, .. }
        | HirExpr::Call { span, .. }
        | HirExpr::MethodCall { span, .. }
        | HirExpr::ProtocolCall { span, .. }
        | HirExpr::If { span, .. }
        | HirExpr::Loop { span, .. }
        | HirExpr::Match { span, .. }
        | HirExpr::Break { span, .. }
        | HirExpr::Continue { span, .. }
        | HirExpr::Return { span, .. }
        | HirExpr::Assign { span, .. }
        | HirExpr::Tuple { span, .. }
        | HirExpr::Array { span, .. }
        | HirExpr::Dict { span, .. }
        | HirExpr::Closure { span, .. }
        | HirExpr::Block { span, .. }
        | HirExpr::Error { span }
        | HirExpr::TakePayload { span, .. }
        | HirExpr::Sugar { span, .. } => span.clone(),
    }
}

/// Extract the span from any HirStmt variant.
pub fn stmt_span(hir: &HirBody, id: HirStmtId) -> Span {
    match &hir.stmts[id] {
        HirStmt::Let { span, .. } | HirStmt::Expr { span, .. } | HirStmt::Deinit { span, .. } => {
            span.clone()
        },
    }
}

/// Extract the span from any HirPat variant.
pub fn pat_span(hir: &HirBody, id: HirPatId) -> Span {
    match &hir.pats[id] {
        HirPat::Wildcard { span, .. }
        | HirPat::Binding { span, .. }
        | HirPat::Tuple { span, .. }
        | HirPat::Literal { span, .. }
        | HirPat::Range { span, .. }
        | HirPat::Variant { span, .. }
        | HirPat::ImplicitVariant { span, .. }
        | HirPat::Struct { span, .. }
        | HirPat::Array { span, .. }
        | HirPat::Or { span, .. }
        | HirPat::At { span, .. }
        | HirPat::TypeTest { span, .. }
        | HirPat::Error { span, .. } => span.clone(),
    }
}

// ===== Child walks =====

/// Direct children of `parent` with the given `NodeKind`, in declaration order.
pub fn children_of_kind(ctx: &QueryContext<'_>, parent: Entity, kind: NodeKind) -> Vec<Entity> {
    ctx.children_of(parent)
        .iter()
        .filter(|&&child| ctx.get::<NodeKind>(child) == Some(&kind))
        .copied()
        .collect()
}

/// Direct children of `parent` with the given `NodeKind` and a `Name` equal to
/// `name`, in declaration order (multiple matches possible — overloads).
/// Entities without a `Name` component never match; callers that need the
/// `entity_name` "<anonymous>" fallback or `init`/`subscript` sentinel names
/// must filter `children_of_kind` themselves.
pub fn children_named_of_kind(
    ctx: &QueryContext<'_>,
    parent: Entity,
    name: &str,
    kind: NodeKind,
) -> Vec<Entity> {
    children_of_kind(ctx, parent, kind)
        .into_iter()
        .filter(|&child| ctx.get::<Name>(child).is_some_and(|n| n.0 == name))
        .collect()
}

// ===== Entity info =====

/// Get a human-readable name for an entity from its Name component.
/// Falls back to "<anonymous>" if no Name is set.
pub fn entity_name(ctx: &QueryContext<'_>, entity: Entity) -> String {
    ctx.get::<Name>(entity)
        .map(|n| n.0.clone())
        .unwrap_or_else(|| "<anonymous>".into())
}

/// Get the declaration span for an entity from its DeclSpan component.
/// Falls back to a synthetic span if no DeclSpan is set.
pub fn entity_span(ctx: &QueryContext<'_>, entity: Entity) -> Span {
    ctx.get::<DeclSpan>(entity)
        .map(|s| s.0.clone())
        .unwrap_or_else(|| Span::synthetic(0))
}

/// Span of the closing `}` of an entity's block body (from the `Valued`
/// component's CodeBlock CST node). Returns `None` for expression bodies
/// or entities without a `Valued` component.
pub fn body_close_brace_span(ctx: &QueryContext<'_>, entity: Entity) -> Option<Span> {
    if ctx.get::<Valued>(entity)?.0.kind() != SyntaxKind::CodeBlock {
        return None;
    }
    let node = kestrel_ast_builder::syntax::valued_node(ctx, entity)?;
    let file_id = ctx
        .get::<DeclSpan>(entity)
        .map(|s| s.0.file_id)
        .unwrap_or(0);
    for elem in node.children_with_tokens() {
        if let SyntaxElement::Token(tok) = elem
            && tok.kind() == SyntaxKind::RBrace
        {
            let r = tok.text_range();
            return Some(Span::new(
                file_id,
                usize::from(r.start())..usize::from(r.end()),
            ));
        }
    }
    None
}

/// THE exception to label-only overloading: same-name, same-label callables
/// may coexist only when each witnesses a DIFFERENT requirement slot — a
/// different protocol's requirement, or the same requirement of a different
/// instantiation of one parameterized protocol (`Int64: Convertible[Int8],
/// Convertible[Int16]` — one `init(from:)` each). `owners` lists the
/// declaration (type body or extension) holding each callable, one entry per
/// callable. Allowed when every owner writes a conformance whose protocol
/// declares a `name(labels)` requirement, and those conformances give at least
/// `owners.len()` distinct slots (protocol + args, defaults applied). A
/// same-label overload beside a single witness is a duplicate.
pub fn same_label_witnesses_allowed(
    ctx: &QueryContext<'_>,
    root: Entity,
    type_entity: Entity,
    owners: &[Entity],
    name: &str,
    labels: &[Option<String>],
) -> bool {
    let insts = ctx.query(kestrel_name_res::ConformingProtocolInstantiations {
        entity: type_entity,
        root,
    });
    let slots: Vec<(Entity, Entity, Vec<kestrel_hir::ty::HirTy>)> = insts
        .iter()
        // An inherited protocol's entry is attributed to the protocol that
        // refines it (`Numeric` via `SignedInteger`); its witness is still the
        // type's own, so it counts for every owner.
        .filter(|(protocol, source, _)| {
            let inherited = ctx.get::<NodeKind>(*source) == Some(&NodeKind::Protocol);
            (owners.contains(source) || inherited)
                && declares_requirement(ctx, *protocol, name, labels)
        })
        .map(|(protocol, source, ast_args)| {
            let args = kestrel_hir_lower::conformance_protocol_args(
                ctx, root, *protocol, *source, ast_args,
            );
            (*protocol, *source, args)
        })
        .collect();
    let every_owner = owners.iter().all(|o| slots.iter().any(|(_, s, _)| s == o));
    let mut distinct: Vec<(Entity, &Vec<kestrel_hir::ty::HirTy>)> = Vec::new();
    for (protocol, _, args) in &slots {
        let same = |(p, seen): &(Entity, &Vec<kestrel_hir::ty::HirTy>)| {
            p == protocol
                && seen.len() == args.len()
                && seen.iter().zip(args).all(|(a, b)| a.same_type(b))
        };
        if !distinct.iter().any(same) {
            distinct.push((*protocol, args));
        }
    }
    every_owner && distinct.len() >= owners.len().max(2)
}

/// Does `protocol` declare a function (or, for `"init"`, an initializer)
/// requirement named `name` with exactly these `labels`?
fn declares_requirement(
    ctx: &QueryContext<'_>,
    protocol: Entity,
    name: &str,
    labels: &[Option<String>],
) -> bool {
    let is_init = name == "init";
    let kind = if is_init {
        NodeKind::Initializer
    } else {
        NodeKind::Function
    };
    children_of_kind(ctx, protocol, kind)
        .into_iter()
        // entity_name (not the Name component) — keys for anonymous
        // functions carry the "<anonymous>" fallback and must still match.
        .filter(|&c| is_init || entity_name(ctx, c) == name)
        .any(|c| {
            ctx.get::<kestrel_ast_builder::Callable>(c)
                .is_some_and(|callable| {
                    callable
                        .params
                        .iter()
                        .map(|p| p.label.clone())
                        .eq(labels.iter().cloned())
                })
        })
}

/// The requirement a `ProtocolCall` (`expr`) dispatches through — what every
/// body analyzer asks of a desugared call. A `?.` bind's is the mode
/// inference settled on; a tagged desugaring names its own; only an untagged
/// call (no stdlib tag) is matched by written name AND call-site labels.
pub fn protocol_call_method(cx: &BodyContext<'_>, expr: HirExprId) -> Option<Entity> {
    kestrel_type_infer::mutating_use::protocol_call_method(
        cx.query, cx.typed, cx.hir, cx.root, expr,
    )
}
