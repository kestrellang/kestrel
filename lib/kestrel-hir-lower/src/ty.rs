//! Type lowering: AstType → HirTy.
//!
//! Resolves type paths to entities and expands sugar types
//! (Array, Optional, Dictionary, Result) into Struct types.
//!
//! The standalone `lower_ast_type` function is the shared implementation
//! used both during body lowering (via LowerCtx) and by type inference
//! for declaration-level types (Callable params, TypeAnnotation, etc.).

use kestrel_ast::{AnyBound, AssocTypeBinding, AstType, PathSegment};
use kestrel_ast_builder::{
    Callable, Computed, DeclSpan, ExtensionTarget, Gettable, MutatingAccessor, Name, NodeKind,
    Settable, TypeAnnotation, TypeParams,
};
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir::Builtin;
use kestrel_hir::ty::{HirAssocBinding, HirTy};
use kestrel_name_res::{
    ExtensionTargetEntity, ProtocolAssociatedTypes, ResolveBuiltin, ResolveTypePath, TypeResolution,
};
use kestrel_reporting::{Diagnostic, Label};
use kestrel_span::Span;

use crate::ctx::LowerCtx;

// ===== Standalone type lowering =====

thread_local! {
    /// Trivial aliases currently being expanded by `lower_ast_type` (a
    /// re-entry is a cycle). Pushes nest strictly; popped on unwind too.
    static EXPANDING_ALIASES: std::cell::RefCell<Vec<Entity>> =
        const { std::cell::RefCell::new(Vec::new()) };
}

/// Lower an AstType to HirTy using name resolution.
///
/// This is the shared core used by both body lowering (LowerCtx::lower_type)
/// and declaration-level type queries (LowerTypeAnnotation, LowerCallableTypes).
pub fn lower_ast_type(ctx: &QueryContext<'_>, owner: Entity, root: Entity, ty: &AstType) -> HirTy {
    match ty {
        // A value position: a protocol here is an error (E144), not a type.
        AstType::Named { segments, span } => {
            let ty = lower_named_type(ctx, owner, root, segments, span);
            reject_bare_protocol(ctx, ty, segments)
        },
        AstType::Any {
            box_ty,
            bounds,
            span,
        } => lower_any_type(ctx, owner, root, box_ty.as_deref(), bounds, span),
        other => lower_structural_type(ctx, owner, root, other),
    }
}

/// A protocol bound (`some P`, `any P`, an `extend P` target, the `P` of a
/// qualified `P.Item`): lowered like
/// a named type, but a protocol is exactly what is wanted, so there is no
/// E144.
pub fn lower_bound_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    ty: &AstType,
) -> HirTy {
    match ty {
        AstType::Named { segments, span } => lower_named_type(ctx, owner, root, segments, span),
        // `some consuming (A) -> R`: the bound names a calling tier, not an
        // erased closure.
        AstType::Function { .. } => lower_fn_type(ctx, owner, root, ty, false),
        other => lower_ast_type(ctx, owner, root, other),
    }
}

/// E144: a protocol is not a type. It names a boxed existential only with
/// `any`, or an opaque type with `some`.
fn reject_bare_protocol(ctx: &QueryContext<'_>, ty: HirTy, segments: &[PathSegment]) -> HirTy {
    let HirTy::Protocol { span, .. } = &ty else {
        return ty;
    };
    let name = segments
        .iter()
        .map(|s| s.name.as_str())
        .collect::<Vec<_>>()
        .join(".");
    ctx.accumulate(
        Diagnostic::error()
            .with_code("E144")
            .with_message(format!(
                "protocol '{name}' cannot be used as a type; write 'any {name}' for a boxed \
                 existential or 'some {name}' for an opaque type"
            ))
            .with_labels(vec![
                Label::primary(span.file_id, span.range()).with_message("a protocol, not a type"),
            ]),
    );
    HirTy::Error(span.clone())
}

/// E115 for a bare name that failed only because the declaration it names
/// is `private` / `fileprivate` to another file of the module. `None` when
/// nothing was hidden: the caller reports its own "not found".
pub(crate) fn hidden_declaration_error(
    ctx: &QueryContext<'_>,
    name: &str,
    owner: Entity,
    root: Entity,
    span: &Span,
) -> Option<Diagnostic<usize>> {
    let hidden = ctx.query(kestrel_name_res::HiddenDeclaration {
        name: name.to_string(),
        context: owner,
        root,
    })?;
    let vis = kestrel_name_res::effective_vis(ctx, hidden);
    let mut labels = vec![
        Label::primary(span.file_id, span.range())
            .with_message(format!("{} to another file", vis.keyword())),
    ];
    if let Some(decl) = ctx.get::<kestrel_ast_builder::DeclSpan>(hidden) {
        labels.push(Label::secondary(decl.0.file_id, decl.0.range()).with_message("declared here"));
    }
    Some(
        Diagnostic::error()
            .with_code("E115")
            .with_message(format!(
                "'{name}' is {} and not accessible from this scope",
                vis.keyword()
            ))
            .with_labels(labels),
    )
}

/// Resolve a type path to its `HirTy`, reporting an unknown or non-type
/// name. Shared by value positions and protocol bounds.
fn lower_named_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    segments: &[PathSegment],
    span: &Span,
) -> HirTy {
    {
        {
            let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
            let result = ctx.query(ResolveTypePath {
                segments: seg_names,
                context: owner,
                root,
            });

            match result {
                TypeResolution::Found(entity) => {
                    build_hir_ty_for_entity(ctx, owner, root, entity, segments, span)
                },
                TypeResolution::SelfType => {
                    if let Some(ty) = lower_self_hir_ty(ctx, owner, root, span) {
                        ty
                    } else {
                        ctx.accumulate(
                            Diagnostic::error()
                                .with_code("E138")
                                .with_message("'Self' is not valid in this scope")
                                .with_labels(vec![Label::primary(span.file_id, span.range())]),
                        );
                        HirTy::Error(span.clone())
                    }
                },
                TypeResolution::NotFound(ref seg) => {
                    if let [segment] = segments
                        && let Some(diag) =
                            hidden_declaration_error(ctx, &segment.name, owner, root, span)
                    {
                        ctx.accumulate(diag);
                        return HirTy::Error(span.clone());
                    }
                    let type_name = segments
                        .iter()
                        .map(|s| s.name.as_str())
                        .collect::<Vec<_>>()
                        .join(".");
                    ctx.accumulate(
                        Diagnostic::error()
                            .with_code("E476")
                            .with_message(format!("cannot find type '{type_name}' in this scope"))
                            .with_labels(vec![
                                Label::primary(span.file_id, span.range())
                                    .with_message(format!("not found (failed at '{seg}')")),
                            ]),
                    );
                    HirTy::Error(span.clone())
                },
                TypeResolution::NotAType(entity) => {
                    let type_name = segments
                        .iter()
                        .map(|s| s.name.as_str())
                        .collect::<Vec<_>>()
                        .join(".");
                    let mut labels = vec![
                        Label::primary(span.file_id, span.range()).with_message("expected a type"),
                    ];
                    if let Some(decl) = ctx.get::<DeclSpan>(entity) {
                        let kind = ctx
                            .get::<NodeKind>(entity)
                            .map(|k| format!("{k:?}"))
                            .unwrap_or_else(|| "symbol".to_string());
                        labels.push(
                            Label::secondary(decl.0.file_id, decl.0.range())
                                .with_message(format!("'{type_name}' is a {kind}, not a type")),
                        );
                    }
                    ctx.accumulate(
                        Diagnostic::error()
                            .with_code("E139")
                            .with_message(format!("'{type_name}' is not a type"))
                            .with_labels(labels),
                    );
                    HirTy::Error(span.clone())
                },
            }
        }
    }
}

/// Every type form other than paths and `any`: tuples, functions, sugar,
/// `some`, references.
fn lower_structural_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    ty: &AstType,
) -> HirTy {
    match ty {
        AstType::Named { .. } | AstType::Any { .. } => lower_ast_type(ctx, owner, root, ty),

        AstType::Tuple(types, span) => {
            let lowered: Vec<HirTy> = types
                .iter()
                .map(|t| lower_ast_type(ctx, owner, root, t))
                .collect();
            HirTy::Tuple(lowered, span.clone())
        },

        AstType::Function { .. } => lower_fn_type(ctx, owner, root, ty, true),

        // Sugar types → resolve standard library entity + Struct.
        // The `Builtin` is the `@builtin(.XTypeOperator)` lang item that binds
        // the syntax; the string only names it in the E141 message.
        AstType::Array(elem, span) => lower_sugar_type(
            ctx,
            owner,
            root,
            Builtin::ArrayTypeOperator,
            "Array",
            &[elem.as_ref()],
            span,
        ),
        AstType::Optional(inner, span) => lower_sugar_type(
            ctx,
            owner,
            root,
            Builtin::OptionalTypeOperator,
            "Optional",
            &[inner.as_ref()],
            span,
        ),
        AstType::Dictionary(key, val, span) => lower_sugar_type(
            ctx,
            owner,
            root,
            Builtin::DictionaryTypeOperator,
            "Dictionary",
            &[key.as_ref(), val.as_ref()],
            span,
        ),
        AstType::Result { ok, err, span } => lower_sugar_type(
            ctx,
            owner,
            root,
            Builtin::ResultTypeOperator,
            "Result",
            &[ok.as_ref(), err.as_ref()],
            span,
        ),
        AstType::Unit(span) => HirTy::Tuple(Vec::new(), span.clone()),
        AstType::Never(span) => HirTy::Never(span.clone()),
        AstType::Inferred(span) => HirTy::Infer(span.clone()),
        AstType::Builtin(builtin, span) => lower_builtin_type(ctx, root, *builtin, span),
        AstType::Some {
            bounds,
            negative,
            span,
        } => {
            let hir_bounds: Vec<HirTy> = bounds
                .iter()
                .map(|b| lower_bound_type(ctx, owner, root, b))
                .collect();
            // The legal negative bounds are the implicit builtins: `Copyable`,
            // `Static` and `Sized` (`some Iterable and not Static and not
            // Sized` takes a borrowed slice view; the param desugar turns each
            // into a where-clause bound). Only `not Copyable` changes the
            // opaque itself. Recovery sets the flag so a bad negative doesn't
            // cascade into "underlier must be Copyable".
            let mut not_copyable = false;
            for neg in negative {
                if [Builtin::Static, Builtin::Sized]
                    .into_iter()
                    .any(|b| negative_bound_is(ctx, owner, root, neg, b))
                {
                    continue;
                }
                not_copyable = true;
                if negative_bound_is(ctx, owner, root, neg, Builtin::Copyable) {
                    continue;
                }
                let neg_span = ast_type_span(neg);
                ctx.accumulate(
                    Diagnostic::error()
                        .with_code("E140")
                        .with_message(
                            "negative bound on an opaque type must be 'Copyable', 'Static' or 'Sized'",
                        )
                        .with_labels(vec![
                            Label::primary(neg_span.file_id, neg_span.range()).with_message(
                                "only 'not Copyable', 'not Static' and 'not Sized' are supported here",
                            ),
                        ])
                        .with_notes(vec![
                            "`not` is only legal on builtin protocols with implicit \
                             conformance (e.g. `Copyable`)"
                                .into(),
                        ]),
                );
            }
            // A function-type bound (`some (A) -> R`) hides a closure, whose
            // environment may be move-only: callers treat it as one.
            let not_copyable = not_copyable
                || hir_bounds
                    .iter()
                    .any(|b| matches!(b, HirTy::Function { .. }));
            HirTy::Opaque {
                bounds: hir_bounds,
                not_copyable,
                span: span.clone(),
            }
        },

        // Lowered structurally so the pointee still gets name resolution
        // (and its diagnostics); the Ref itself is rejected and rewritten to
        // Error by `reject_ref_types` at every lowering-query boundary.
        AstType::Ref {
            inner,
            mutating,
            span,
        } => HirTy::Ref {
            inner: Box::new(lower_ast_type(ctx, owner, root, inner)),
            mutating: *mutating,
            span: span.clone(),
        },
    }
}

/// `any[B] P and Q` → `B[RawExistential { P, Q }]`; plain `any` uses the
/// `@builtin(.AnyBox)` box. Nothing after HIR lowering knows `any`
/// was written: an existential is an ordinary box instantiation.
fn lower_any_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    box_ty: Option<&AstType>,
    bounds: &[AnyBound],
    span: &Span,
) -> HirTy {
    let Some(box_entity) = resolve_existential_box(ctx, owner, root, box_ty, bounds, span) else {
        return HirTy::Error(span.clone());
    };
    let mut lowered: Vec<(Entity, HirTy, Vec<HirAssocBinding>)> = Vec::new();
    for bound in bounds {
        let ty = lower_bound_type(ctx, owner, root, &bound.protocol);
        let HirTy::Protocol { entity, .. } = &ty else {
            if !matches!(ty, HirTy::Error(_)) {
                report_non_protocol_any_bound(ctx, &bound.protocol);
            }
            return HirTy::Error(span.clone());
        };
        let protocol = *entity;
        let Some(bindings) = lower_assoc_bindings(ctx, owner, root, protocol, &bound.bindings)
        else {
            return HirTy::Error(span.clone());
        };
        lowered.push((protocol, ty, bindings));
    }
    // Canonical order: `any P and Q` is the same type as `any Q and P`. By
    // qualified name, not entity index: the order is the composition table's
    // layout, which must not depend on how entities happen to be numbered.
    lowered.sort_by_cached_key(|(entity, ..)| kestrel_ast_builder::qualified_name(ctx, *entity));
    let mut bindings: Vec<HirAssocBinding> = Vec::new();
    let mut hir_bounds = Vec::with_capacity(lowered.len());
    for (_, ty, pins) in lowered {
        hir_bounds.push(ty);
        bindings.extend(pins);
    }
    bindings.sort_by_cached_key(|b| kestrel_ast_builder::qualified_name(ctx, b.assoc));
    let raw = HirTy::RawExistential {
        bounds: hir_bounds,
        bindings,
        span: span.clone(),
    };
    // The box's other params (its allocator) take their defaults.
    HirTy::Struct {
        entity: box_entity,
        args: fill_type_arg_defaults(ctx, root, box_entity, vec![raw]),
        span: span.clone(),
    }
}

/// A function type. `erase` lowers the boxed kinds (`any (A) -> R`, `any
/// consuming (A) -> R`) to their existential; a `some` bound keeps the
/// function type, whose kind is the calling tier.
fn lower_fn_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    ty: &AstType,
    erase: bool,
) -> HirTy {
    let AstType::Function {
        kind,
        erased,
        params,
        param_conventions,
        return_type,
        span,
    } = ty
    else {
        return lower_ast_type(ctx, owner, root, ty);
    };
    let lowered_params: Vec<HirTy> = params
        .iter()
        .map(|t| lower_ast_type(ctx, owner, root, t))
        .collect();
    let lowered_ret = lower_ast_type(ctx, owner, root, return_type);
    if erase && *erased {
        let box_builtin = erased_fn_box(*kind);
        return lower_erased_fn_type(
            ctx,
            root,
            *kind,
            box_builtin,
            lowered_params,
            param_conventions,
            lowered_ret,
            span,
        );
    }
    HirTy::Function {
        kind: *kind,
        params: lowered_params,
        param_conventions: param_conventions.clone(),
        ret: Box::new(lowered_ret),
        span: span.clone(),
    }
}

/// The box an erased function type is written in: `any (A) -> R` and `any
/// mutating (A) -> R` share their environment (`ClosureBox`), `any
/// consuming (A) -> R` owns it (`ConsumingClosureBox`).
fn erased_fn_box(kind: kestrel_ast::FnTypeKind) -> Builtin {
    match kind {
        kestrel_ast::FnTypeKind::Consuming => Builtin::ConsumingClosureBox,
        _ => Builtin::ClosureBox,
    }
}

/// `any (A, mutating B) -> R` → `ClosureBox[RawExistential { Callable,
/// Args = (A, &mutating B), Result = R }]`: an erased closure is an
/// ordinary existential of its calling protocol
/// (docs/plans/closure-types/closure-types-design.md). The box, protocol
/// and associated types are found by their `@builtin` tags.
#[allow(clippy::too_many_arguments)]
fn lower_erased_fn_type(
    ctx: &QueryContext<'_>,
    root: Entity,
    kind: kestrel_ast::FnTypeKind,
    box_builtin: Builtin,
    params: Vec<HirTy>,
    conventions: &[kestrel_ast::ParamConvention],
    ret: HirTy,
    span: &Span,
) -> HirTy {
    let resolve = |builtin| ctx.query(ResolveBuiltin { builtin, root });
    let (Some(box_entity), Some(protocol), Some(args_assoc), Some(result_assoc)) = (
        resolve(box_builtin),
        resolve(kind.calling_protocol()),
        resolve(Builtin::CallableArgs),
        resolve(Builtin::CallableResult),
    ) else {
        ctx.accumulate(
            Diagnostic::error()
                .with_code("E141")
                .with_message("the closure box or calling protocols are not defined")
                .with_labels(vec![Label::primary(span.file_id, span.range())])
                .with_notes(vec![
                    "'any (A) -> R' needs the standard library; is it imported?".to_string(),
                ]),
        );
        return HirTy::Error(span.clone());
    };
    // A `mutating` parameter is a `&mutating A` element of `Args`.
    let elems = params
        .into_iter()
        .enumerate()
        .map(|(i, ty)| match conventions.get(i) {
            Some(kestrel_ast::ParamConvention::MutBorrow) => HirTy::Ref {
                inner: Box::new(ty),
                mutating: true,
                span: span.clone(),
            },
            _ => ty,
        })
        .collect();
    let mut bindings = vec![
        HirAssocBinding {
            assoc: args_assoc,
            ty: HirTy::Tuple(elems, span.clone()),
        },
        HirAssocBinding {
            assoc: result_assoc,
            ty: ret,
        },
    ];
    // Same canonical order as a written `any P[A = X]`.
    bindings.sort_by_cached_key(|b| kestrel_ast_builder::qualified_name(ctx, b.assoc));
    let raw = HirTy::RawExistential {
        bounds: vec![HirTy::Protocol {
            entity: protocol,
            args: Vec::new(),
            span: span.clone(),
        }],
        bindings,
        span: span.clone(),
    };
    HirTy::Struct {
        entity: box_entity,
        args: fill_type_arg_defaults(ctx, root, box_entity, vec![raw]),
        span: span.clone(),
    }
}

/// The box entity of `any[B] P` (or the default box). `B` is written
/// unapplied, so it resolves as a path, not through type lowering (which
/// would demand its type arguments). E404 for a malformed box argument.
fn resolve_existential_box(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    box_ty: Option<&AstType>,
    bounds: &[AnyBound],
    span: &Span,
) -> Option<Entity> {
    let Some(box_ty) = box_ty else {
        let found = ctx.query(ResolveBuiltin {
            builtin: Builtin::AnyBox,
            root,
        });
        if found.is_none() {
            ctx.accumulate(
                Diagnostic::error()
                    .with_code("E141")
                    .with_message("AnyBox is not defined")
                    .with_labels(vec![Label::primary(span.file_id, span.range())])
                    .with_notes(vec![
                        "'any P' needs the standard library's default box; is the standard \
                         library imported? Or name a box: 'any[B] P'"
                            .to_string(),
                    ]),
            );
        }
        return found;
    };
    let AstType::Named {
        segments,
        span: box_span,
    } = box_ty
    else {
        report_bad_box(
            ctx,
            ast_type_span(box_ty),
            "the box in 'any[...]' must name a box type",
        );
        return None;
    };
    if segments.iter().any(|s| !s.type_args.is_empty()) {
        let bare = AstType::Named {
            segments: segments
                .iter()
                .map(|s| PathSegment {
                    type_args: Vec::new(),
                    ..s.clone()
                })
                .collect(),
            span: box_span.clone(),
        };
        let suggestion = kestrel_ast::pretty::format_type(&AstType::Any {
            box_ty: Some(Box::new(bare)),
            bounds: bounds.to_vec(),
            span: span.clone(),
        });
        report_bad_box(
            ctx,
            box_span.clone(),
            &format!("the box in 'any[...]' is written without type arguments: '{suggestion}'"),
        );
        return None;
    }
    let names = segments.iter().map(|s| s.name.clone()).collect();
    match ctx.query(ResolveTypePath {
        segments: names,
        context: owner,
        root,
    }) {
        TypeResolution::Found(entity) => Some(entity),
        // Let the ordinary path lowering report the unknown or non-type name.
        _ => {
            lower_named_type(ctx, owner, root, segments, box_span);
            None
        },
    }
}

fn report_bad_box(ctx: &QueryContext<'_>, span: Span, message: &str) {
    ctx.accumulate(
        Diagnostic::error()
            .with_code("E404")
            .with_message(message.to_string())
            .with_labels(vec![Label::primary(span.file_id, span.range())]),
    );
}

/// E154: an `any` bound must be a protocol.
fn report_non_protocol_any_bound(ctx: &QueryContext<'_>, bound: &AstType) {
    let span = ast_type_span(bound);
    let name = kestrel_ast::pretty::format_type(bound);
    ctx.accumulate(
        Diagnostic::error()
            .with_code("E154")
            .with_message(format!("'{name}' in an 'any' bound is not a protocol"))
            .with_labels(vec![
                Label::primary(span.file_id, span.range()).with_message("expected a protocol"),
            ]),
    );
}

/// Resolve `Item = Int64` pins against the protocol's associated types
/// (its own and inherited). E150 for a name that isn't one; `None` then.
fn lower_assoc_bindings(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    protocol: Entity,
    pins: &[AssocTypeBinding],
) -> Option<Vec<HirAssocBinding>> {
    if pins.is_empty() {
        return Some(Vec::new());
    }
    let assoc_types = ctx.query(ProtocolAssociatedTypes { protocol, root });
    let mut out = Vec::with_capacity(pins.len());
    let mut ok = true;
    for pin in pins {
        let assoc = assoc_types
            .iter()
            .map(|m| m.entity)
            .find(|&e| ctx.get::<Name>(e).is_some_and(|n| n.0 == pin.name));
        let Some(assoc) = assoc else {
            let protocol_name = ctx
                .get::<Name>(protocol)
                .map_or_else(|| "protocol".to_string(), |n| n.0.clone());
            ctx.accumulate(
                Diagnostic::error()
                    .with_code("E150")
                    .with_message(format!(
                        "'{protocol_name}' has no associated type named '{}'",
                        pin.name
                    ))
                    .with_labels(vec![Label::primary(pin.span.file_id, pin.span.range())]),
            );
            ok = false;
            continue;
        };
        out.push(HirAssocBinding {
            assoc,
            ty: lower_ast_type(ctx, owner, root, &pin.ty),
        });
    }
    ok.then_some(out)
}

/// Build a HirTy for a resolved entity, dispatching on NodeKind.
///
/// - `TypeParameter` → `HirTy::Param`
/// - `TypeAlias` whose parent is a Protocol → `HirTy::AssocProjection` (abstract associated type)
/// - `TypeAlias` otherwise → `HirTy::AliasUse` (regular alias; inference reduces)
/// - `Struct` / `Enum` / `Protocol` → corresponding variant
///
/// Shared between the Found and SelfType resolution branches.
fn build_hir_ty_for_entity(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    entity: Entity,
    segments: &[kestrel_ast::PathSegment],
    span: &Span,
) -> HirTy {
    let kind = ctx.get::<NodeKind>(entity).cloned();

    // Type parameter: no args, no projection.
    if kind == Some(NodeKind::TypeParameter) {
        if let Some(nested) = nested_type_capturing_param(ctx, owner, root, entity) {
            report_outer_param_in_nested_type(ctx, nested, entity, segments, span);
            return HirTy::Error(span.clone());
        }
        return HirTy::Param(entity, span.clone());
    }

    // Lower type arguments from all segments. Applies to Struct/Enum/Protocol/AliasUse.
    let args: Vec<HirTy> = segments
        .iter()
        .flat_map(|s| s.type_args.iter())
        .map(|a| lower_ast_type(ctx, owner, root, a))
        .collect();

    // Validate arity for non-alias, non-associated entities.
    let args = match validate_arity(ctx, entity, args, segments, span) {
        Ok(args) => args,
        Err(err) => return err,
    };
    let args = fill_type_arg_defaults(ctx, root, entity, args);

    match kind {
        Some(NodeKind::TypeAlias) => {
            // An associated type (TypeAlias whose parent is a Protocol) must
            // carry its base so the solver can project it through the concrete
            // receiver. This stays true even when the associated type has a
            // default annotation: conforming types may override that default,
            // so uses in protocol requirements must remain projections.
            let parent_is_protocol = ctx
                .parent_of(entity)
                .and_then(|p| ctx.get::<NodeKind>(p).cloned())
                == Some(NodeKind::Protocol);
            if parent_is_protocol {
                let base = build_assoc_projection_base(ctx, owner, root, segments, span);
                return HirTy::AssocProjection {
                    base: Box::new(base),
                    assoc: entity,
                    span: span.clone(),
                };
            }
            expand_alias(ctx, root, entity, args, span)
        },
        Some(NodeKind::Enum) => HirTy::Enum {
            entity,
            args,
            span: span.clone(),
        },
        Some(NodeKind::Protocol) => HirTy::Protocol {
            entity,
            args,
            span: span.clone(),
        },
        // Struct is the default for Typed entities without a more specific kind
        // (covers Struct, Module-owned foreign types, lang.* intrinsics, etc.).
        _ => HirTy::Struct {
            entity,
            args,
            span: span.clone(),
        },
    }
}

/// A type-naming RHS that may itself BE a ref (stage 2d): an assoc-type
/// binding (`type Item = &T`) or a where-clause equality RHS
/// (`where I.Item = &Int64`). Keeps a top-level ref (mirror of the
/// function-return carve) and walks everything else with the aggregate
/// policy — bare refs in nested non-aggregate positions still reject.
pub fn reject_ref_types_allowing_top_ref(ctx: &QueryContext<'_>, ty: HirTy) -> HirTy {
    if let HirTy::Ref {
        inner,
        mutating,
        span,
    } = ty
    {
        let inner = reject_ref_types(ctx, *inner, RefPosition::Other, RefPolicy::AllowAggregate);
        return HirTy::Ref {
            inner: Box::new(inner),
            mutating,
            span,
        };
    }
    reject_ref_types(ctx, ty, RefPosition::Other, RefPolicy::AllowAggregate)
}

/// True if the annotation is spelled literally `Self` (one bare segment, no
/// args). Used to recognize params whose top-level ref came from Self
/// SUBSTITUTION inside a ref-target extension rather than a written `&T`.
fn is_bare_self_ast(ty: &AstType) -> bool {
    matches!(
        ty,
        AstType::Named { segments, .. }
            if segments.len() == 1
                && segments[0].name == "Self"
                && segments[0].type_args.is_empty()
    )
}

/// True if an alias entity is trivial — has no type params, no protocol bounds,
/// no where clause. These aliases can be safely expanded at HIR lowering.
/// Expand a use of type alias `alias` with `args`: its definition, lowered in
/// its own scope, with its type parameters replaced by `args`. This is the
/// only place an alias name becomes a type, and `HirTy::Alias` cannot be
/// built without the expansion, so no later stage ever sees an unexpanded
/// alias. A bounded alias keeps its name and arguments in that wrapper for
/// the bound check; an alias with no definition is an abstract associated
/// type.
fn expand_alias(
    ctx: &QueryContext<'_>,
    root: Entity,
    alias: Entity,
    args: Vec<HirTy>,
    span: &Span,
) -> HirTy {
    let Some(ann) = ctx.get::<TypeAnnotation>(alias) else {
        return HirTy::AbstractAssoc {
            entity: alias,
            span: span.clone(),
        };
    };
    // A cyclic alias (`type A = B; type B = A`) would expand forever; the
    // E447 analyzer reports it, so stop here.
    if EXPANDING_ALIASES.with(|s| s.borrow().contains(&alias)) {
        return HirTy::Error(span.clone());
    }
    EXPANDING_ALIASES.with(|s| s.borrow_mut().push(alias));
    let _guard = kestrel_hecs::guard::OnDrop::new(|| {
        EXPANDING_ALIASES.with(|s| {
            s.borrow_mut().pop();
        });
    });
    let definition = lower_ast_type(ctx, alias, root, &ann.0);
    let params: Vec<Entity> = ctx
        .get::<TypeParams>(alias)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let subs: Vec<(Entity, HirTy)> = params.iter().copied().zip(args.iter().cloned()).collect();
    let expanded = definition.substitute_params(&subs);
    // Only a bounded alias keeps a wrapper (inference checks the bounds);
    // any other is exactly its expansion, so code that reads a type's shape
    // (`-> Item` with `type Item = &T` is a reference return) sees it as is.
    if !alias_has_bounds(ctx, alias) {
        return expanded;
    }
    HirTy::Alias {
        alias,
        args,
        expanded: Box::new(expanded),
        span: span.clone(),
    }
}

/// Whether an alias states bounds (`type Keyed[K] where K: Equatable = ...`
/// or a conformance list), which inference must check at every use.
fn alias_has_bounds(ctx: &QueryContext<'_>, alias: Entity) -> bool {
    ctx.get::<kestrel_ast_builder::WhereClause>(alias).is_some()
        || ctx
            .get::<kestrel_ast_builder::Conformances>(alias)
            .is_some()
}

/// Whether an alias is non-generic and carries no bounds of its own (no
/// conformances, no `where` clause).
fn is_trivial_alias(ctx: &QueryContext<'_>, entity: Entity) -> bool {
    let has_type_params = ctx
        .get::<TypeParams>(entity)
        .is_some_and(|tp| !tp.0.is_empty());
    if has_type_params {
        return false;
    }
    if ctx
        .get::<kestrel_ast_builder::Conformances>(entity)
        .is_some()
    {
        return false;
    }
    if ctx
        .get::<kestrel_ast_builder::WhereClause>(entity)
        .is_some()
    {
        return false;
    }
    true
}

/// Build the `base` of an AssocProjection when we've resolved a path to an
/// associated type (TypeAlias inside a Protocol).
///
/// - Multi-segment (`T.Item`, `Self.Item`): lower segments[..last] as a type path.
/// - Single-segment (`Item` used bare inside the owning protocol): base = Self.
fn build_assoc_projection_base(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    segments: &[kestrel_ast::PathSegment],
    span: &Span,
) -> HirTy {
    if segments.len() >= 2 {
        // Lower segments[..last] as a standalone path, spanning only those
        // segments (`B` in `B.Item`), so each node's span says which segment
        // names which entity — LSP hover/definition on a `TypeRef` read it
        // (G26). A synthesized path whose segment spans fall outside `span`
        // keeps the whole span.
        let prefix_segments = &segments[..segments.len() - 1];
        let (first, last) = (
            &prefix_segments[0],
            &prefix_segments[prefix_segments.len() - 1],
        );
        let prefix_span = if span.start <= first.span.start
            && first.span.start <= last.span.end
            && last.span.end <= span.end
        {
            Span {
                file_id: span.file_id,
                start: first.span.start,
                end: last.span.end,
            }
        } else {
            span.clone()
        };
        let prefix = AstType::Named {
            segments: prefix_segments.to_vec(),
            span: prefix_span,
        };
        // The prefix may name the protocol itself (`Iterator.Item`), which
        // is a bound-like use, not a value type — no E144.
        lower_bound_type(ctx, owner, root, &prefix)
    } else {
        // Bare `Item` inside the protocol — base is Self.
        lower_self_hir_ty(ctx, owner, root, span).unwrap_or_else(|| HirTy::Error(span.clone()))
    }
}

/// Lower `Self` (in type position) to a fully-parameterized `HirTy`.
///
/// Walks up from `owner` to the nearest Struct/Enum/Protocol or Extension.
/// Returns `None` only if `Self` appears outside any type/extension/protocol
/// scope — the caller emits the diagnostic.
///
/// Critically, the resulting `HirTy` carries the *right* type args:
///   - `extend Box[lang.i64] { ... Self ... }` → `Box[i64]`
///   - `extend Box[T] { ... Self ... }`        → `Box[T]` (T = extension's type param)
///   - `struct Box[T] { ... Self ... }`        → `Box[T]` (T = struct's type param)
///   - `protocol P { ... Self ... }`           → `HirTy::SelfType(P)` (abstract; witness substitutes)
///
/// Without these args, `-> Self` in a generic-target extension lowers to the
/// bare entity (e.g. `Box`) and unifies as the unparameterized type, producing
/// "expected Box got Box[i64]" at call sites.
fn lower_self_hir_ty(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    span: &Span,
) -> Option<HirTy> {
    let mut current = Some(owner);
    while let Some(entity) = current {
        match ctx.get::<NodeKind>(entity).cloned() {
            Some(NodeKind::Extension) => {
                // Lower the extension's target AstType directly — it already
                // carries any type args from the source (e.g. `Box[lang.i64]`
                // or `Box[T]`). Resolve in the extension's own scope so its
                // type parameters are visible.
                let target = ctx.get::<ExtensionTarget>(entity)?;
                let target_ast = target.0.clone();
                // A protocol target (`extend Iterator`) names the protocol
                // itself, so it lowers like a bound, without E144.
                let mut ty = lower_bound_type(ctx, entity, root, &target_ast);
                // Override the span so diagnostics point at the `Self` use site
                // rather than the extension header.
                override_span(&mut ty, span);
                // Protocol target: emit SelfType, not Protocol — Self in a
                // protocol-extension body must remain abstract for witness
                // substitution.
                if let HirTy::Protocol { entity: p, .. } = ty {
                    return Some(HirTy::SelfType(p, span.clone()));
                }
                return Some(ty);
            },
            Some(NodeKind::Struct) => {
                return Some(HirTy::Struct {
                    entity,
                    args: self_param_args(ctx, entity, span),
                    span: span.clone(),
                });
            },
            Some(NodeKind::Enum) => {
                return Some(HirTy::Enum {
                    entity,
                    args: self_param_args(ctx, entity, span),
                    span: span.clone(),
                });
            },
            Some(NodeKind::Protocol) => {
                return Some(HirTy::SelfType(entity, span.clone()));
            },
            _ => current = ctx.parent_of(entity),
        }
    }
    None
}

/// Type-param entities of `entity` lifted to `HirTy::Param` so that
/// `Self` inside a generic struct/enum body refers to the parameterized
/// shape (`Box[T]`), not the bare entity.
fn self_param_args(ctx: &QueryContext<'_>, entity: Entity, span: &Span) -> Vec<HirTy> {
    ctx.get::<TypeParams>(entity)
        .map(|tp| {
            tp.0.iter()
                .map(|&p| HirTy::Param(p, span.clone()))
                .collect()
        })
        .unwrap_or_default()
}

/// Replace the top-level span of `ty` with `span`. Used when reusing a
/// lowered AstType (e.g. an extension target) as the body of `Self`.
fn override_span(ty: &mut HirTy, span: &Span) {
    match ty {
        HirTy::Struct { span: s, .. }
        | HirTy::Enum { span: s, .. }
        | HirTy::Protocol { span: s, .. }
        | HirTy::Alias { span: s, .. }
        | HirTy::AbstractAssoc { span: s, .. }
        | HirTy::Tuple(_, s)
        | HirTy::Function { span: s, .. }
        | HirTy::Param(_, s)
        | HirTy::SelfType(_, s)
        | HirTy::AssocProjection { span: s, .. }
        | HirTy::Error(s)
        | HirTy::Infer(s)
        | HirTy::Never(s)
        | HirTy::Opaque { span: s, .. }
        | HirTy::RawExistential { span: s, .. }
        | HirTy::Ref { span: s, .. } => *s = span.clone(),
    }
}

// ===== Reference-type rejection (stage 0.5) =====

/// The type position a reference type occurs in — reported if the type
/// handed to `reject_ref_types` is itself a `Ref`. Callers pass the
/// outermost position; the walk sets nested positions (tuple element,
/// generic arg, function-type param/return) structurally as it descends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RefPosition {
    /// Parameter position. A param may spell its access mode with a ref
    /// type (`x: &T`) instead of a keyword — the AST builder strips that ref
    /// from the written type — so a ref still here was combined with
    /// `mutating` / `consuming`, or came through a type alias.
    Param,
    /// Return position — carved out (made legal) in stage 1.
    Return,
    /// `var`/`let` annotation.
    Binding,
    /// Struct/enum field (incl. enum case payload).
    Field,
    /// Tuple element (set by the walk).
    TupleElement,
    /// Generic type argument (`Array[&T]`; set by the walk).
    GenericArg,
    /// Function-type return (`() -> &T`; set by the walk).
    FunctionReturn,
    /// Anything else (alias RHS, where-clause, protocol bound, ...).
    Other,
}

impl RefPosition {
    fn code_and_message(self) -> (&'static str, &'static str) {
        match self {
            RefPosition::Param => (
                "E480",
                "a reference-typed parameter must be written `x: &T` or `x: &mutating T`: without a `mutating` / `consuming` keyword, and not through a type alias",
            ),
            RefPosition::Return => ("E481", "reference return types are not supported yet"),
            RefPosition::Binding => ("E482", "references cannot be stored in bindings"),
            RefPosition::Field => ("E483", "references cannot be stored in fields"),
            RefPosition::TupleElement => ("E484", "references cannot be stored in tuples"),
            RefPosition::GenericArg => ("E485", "references cannot be used as type arguments"),
            RefPosition::FunctionReturn => (
                "E486",
                "reference returns are not supported in function types yet",
            ),
            RefPosition::Other => ("E489", "reference types cannot be used here"),
        }
    }
}

/// Whether the walk ACCEPTS refs at aggregate positions (stage 2b) or
/// rejects every position (stage 0.5). The policy is per ENTRY POINT, not
/// per position: a Strict entry (alias RHS, assoc-type default, protocol
/// bound, extension target, where-clause type) rejects refs even inside
/// nested type args, because those whole annotations feed machinery that
/// has no ref story yet.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RefPolicy {
    Strict,
    /// Refs are legal at {Field, TupleElement, GenericArg} positions —
    /// enum payloads route as Field. Bare-position rules (E480 param,
    /// E482 binding, E486 fn-type return, E487 nesting, E489 other) and
    /// the protocol-arg rejection still hold.
    AllowAggregate,
}

/// THE type-position walk (stage 0.5): rejects `HirTy::Ref` with a
/// position-specific diagnostic and rewrites it to `HirTy::Error`. Called
/// at every lowering-query boundary. Stage 1 carved out only
/// `RefPosition::Return`; stage 2b accepts aggregate positions under
/// `RefPolicy::AllowAggregate`.
pub fn reject_ref_types(
    ctx: &QueryContext<'_>,
    ty: HirTy,
    pos: RefPosition,
    policy: RefPolicy,
) -> HirTy {
    match ty {
        HirTy::Ref {
            inner,
            mutating,
            span,
        } => {
            let nested = matches!(*inner, HirTy::Ref { .. });
            // Stage 2b carve: a ref in an aggregate slot is an honest type.
            // Nesting (`& &T`) stays banned; the pointee subtree is still
            // walked (its own aggregate args may carry refs; its bare
            // positions still reject).
            if !nested
                && policy == RefPolicy::AllowAggregate
                && matches!(
                    pos,
                    RefPosition::Field | RefPosition::TupleElement | RefPosition::GenericArg
                )
            {
                let inner = reject_ref_types(ctx, *inner, RefPosition::Other, policy);
                return HirTy::Ref {
                    inner: Box::new(inner),
                    mutating,
                    span,
                };
            }
            let (code, message) = if nested {
                // `&&T` / `&mutating &T`: one diagnostic for the whole
                // cluster — fixing the nesting then surfaces the positional
                // error, if any (E-REF-08).
                ("E487", "a reference cannot reference a reference")
            } else {
                pos.code_and_message()
            };
            ctx.accumulate(
                Diagnostic::error()
                    .with_code(code)
                    .with_message(message)
                    .with_labels(vec![Label::primary(span.file_id, span.range())]),
            );
            // Peel any nested refs without further positional noise, then
            // keep walking the pointee so deeper refs still get diagnosed.
            let mut core = *inner;
            while let HirTy::Ref { inner, .. } = core {
                core = *inner;
            }
            reject_ref_types(ctx, core, RefPosition::Other, policy);
            HirTy::Error(span)
        },
        HirTy::Struct { entity, args, span } => HirTy::Struct {
            entity,
            args: reject_ref_args(ctx, args, policy),
            span,
        },
        HirTy::Enum { entity, args, span } => HirTy::Enum {
            entity,
            args: reject_ref_args(ctx, args, policy),
            span,
        },
        // Protocol type args stay Strict regardless of policy: a ref
        // protocol arg instantiates witnesses at the ref (2d, not 2b).
        HirTy::Protocol { entity, args, span } => HirTy::Protocol {
            entity,
            args: reject_ref_args(ctx, args, RefPolicy::Strict),
            span,
        },
        // Aliases are expanded before this walk, so the positional rules see
        // the real type. A bounded alias's args stay Strict as well: they are
        // also checked against the alias's bounds, which never admit a ref.
        HirTy::Alias {
            alias,
            args,
            expanded,
            span,
        } => HirTy::Alias {
            alias,
            args: reject_ref_args(ctx, args, RefPolicy::Strict),
            expanded: Box::new(reject_ref_types(ctx, *expanded, pos, policy)),
            span,
        },
        HirTy::Tuple(elems, span) => HirTy::Tuple(
            elems
                .into_iter()
                .map(|e| reject_ref_types(ctx, e, RefPosition::TupleElement, policy))
                .collect(),
            span,
        ),
        HirTy::Function {
            kind,
            params,
            param_conventions,
            ret,
            span,
        } => HirTy::Function {
            kind,
            params: params
                .into_iter()
                .map(|p| reject_ref_types(ctx, p, RefPosition::Param, policy))
                .collect(),
            param_conventions,
            ret: Box::new(reject_ref_types(
                ctx,
                *ret,
                RefPosition::FunctionReturn,
                policy,
            )),
            span,
        },
        HirTy::AssocProjection { base, assoc, span } => HirTy::AssocProjection {
            base: Box::new(reject_ref_types(ctx, *base, RefPosition::Other, policy)),
            assoc,
            span,
        },
        HirTy::Opaque {
            bounds,
            not_copyable,
            span,
        } => HirTy::Opaque {
            bounds: bounds
                .into_iter()
                .map(|b| reject_ref_types(ctx, b, RefPosition::Other, RefPolicy::Strict))
                .collect(),
            not_copyable,
            span,
        },
        // Protocol bounds and pinned associated types are Strict, like
        // protocol type args.
        HirTy::RawExistential {
            bounds,
            bindings,
            span,
        } => HirTy::RawExistential {
            bounds: bounds
                .into_iter()
                .map(|b| reject_ref_types(ctx, b, RefPosition::Other, RefPolicy::Strict))
                .collect(),
            bindings: bindings
                .into_iter()
                .map(|b| HirAssocBinding {
                    assoc: b.assoc,
                    ty: reject_binding_refs(ctx, b.assoc, b.ty),
                })
                .collect(),
            span,
        },
        leaf @ (HirTy::Param(..)
        | HirTy::AbstractAssoc { .. }
        | HirTy::SelfType(..)
        | HirTy::Never(_)
        | HirTy::Infer(_)
        | HirTy::Error(_)) => leaf,
    }
}

/// A pinned associated type is Strict, except a calling protocol's `Args`
/// tuple: its elements are an erased closure's parameters, and a borrowed /
/// `mutating` parameter is a `&T` / `&mutating T` element (as for a
/// function type's parameters, refs there are conventions, not stored refs).
fn reject_binding_refs(ctx: &QueryContext<'_>, assoc: Entity, ty: HirTy) -> HirTy {
    let is_args =
        ctx.query(kestrel_name_res::EntityBuiltin { entity: assoc }) == Some(Builtin::CallableArgs);
    let HirTy::Tuple(elems, span) = ty else {
        return reject_ref_types(ctx, ty, RefPosition::GenericArg, RefPolicy::Strict);
    };
    if !is_args {
        let ty = HirTy::Tuple(elems, span);
        return reject_ref_types(ctx, ty, RefPosition::GenericArg, RefPolicy::Strict);
    }
    let elems = elems
        .into_iter()
        .map(|e| match e {
            HirTy::Ref {
                inner,
                mutating,
                span,
            } if !matches!(*inner, HirTy::Ref { .. }) => HirTy::Ref {
                inner: Box::new(reject_ref_types(
                    ctx,
                    *inner,
                    RefPosition::Param,
                    RefPolicy::Strict,
                )),
                mutating,
                span,
            },
            e => reject_ref_types(ctx, e, RefPosition::Param, RefPolicy::Strict),
        })
        .collect();
    HirTy::Tuple(elems, span)
}

fn reject_ref_args(ctx: &QueryContext<'_>, args: Vec<HirTy>, policy: RefPolicy) -> Vec<HirTy> {
    args.into_iter()
        .map(|a| reject_ref_types(ctx, a, RefPosition::GenericArg, policy))
        .collect()
}

/// Validate that the number of type arguments matches the entity's TypeParams.
/// Returns `Err(HirTy::Error)` with an accumulated diagnostic on mismatch.
fn validate_arity(
    ctx: &QueryContext<'_>,
    entity: Entity,
    args: Vec<HirTy>,
    segments: &[kestrel_ast::PathSegment],
    span: &Span,
) -> Result<Vec<HirTy>, HirTy> {
    if args.is_empty() {
        return Ok(args);
    }
    let Some(tp) = ctx.get::<TypeParams>(entity) else {
        return Ok(args);
    };
    let total = tp.0.len();
    let required =
        tp.0.iter()
            .filter(|&&p| ctx.get::<TypeAnnotation>(p).is_none())
            .count();
    if args.len() < required {
        let type_name = segments
            .iter()
            .map(|s| s.name.as_str())
            .collect::<Vec<_>>()
            .join(".");
        ctx.accumulate(
            Diagnostic::error()
                .with_code("E438")
                .with_message(format!("too few type arguments for '{type_name}'"))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message(format!("expected at least {required}, got {}", args.len())),
                ]),
        );
        Err(HirTy::Error(span.clone()))
    } else if args.len() > total {
        let type_name = segments
            .iter()
            .map(|s| s.name.as_str())
            .collect::<Vec<_>>()
            .join(".");
        ctx.accumulate(
            Diagnostic::error()
                .with_code("E438")
                .with_message(format!("too many type arguments for '{type_name}'"))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message(format!("expected at most {total}, got {}", args.len())),
                ]),
        );
        Err(HirTy::Error(span.clone()))
    } else {
        Ok(args)
    }
}

/// Lower a sugar type (Array, Optional, etc.) by resolving the std type entity.
fn lower_sugar_type(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    builtin: Builtin,
    name: &str,
    type_args: &[&AstType],
    span: &Span,
) -> HirTy {
    let lowered_args: Vec<HirTy> = type_args
        .iter()
        .map(|t| lower_ast_type(ctx, owner, root, t))
        .collect();

    match kestrel_name_res::resolve_sugar_type(ctx, root, builtin) {
        Some(entity) => {
            let args = fill_type_arg_defaults(ctx, root, entity, lowered_args);
            nominal_hir_ty(ctx, entity, args, span)
        },
        None => undefined_lang_type(ctx, name, span),
    }
}

/// A compiler-generated reference to a lang item by its `@builtin` tag
/// (`AstType::Builtin`). No path is looked up, so nothing can shadow it.
fn lower_builtin_type(
    ctx: &QueryContext<'_>,
    root: Entity,
    builtin: Builtin,
    span: &Span,
) -> HirTy {
    match ctx.query(kestrel_name_res::ResolveBuiltin { builtin, root }) {
        Some(entity) => {
            let args = fill_type_arg_defaults(ctx, root, entity, Vec::new());
            nominal_hir_ty(ctx, entity, args, span)
        },
        None => undefined_lang_type(ctx, builtin.name(), span),
    }
}

/// The HIR type naming nominal `entity`, by its kind: Optional is an enum,
/// Array/Dictionary are structs, `Copyable` is a protocol.
fn nominal_hir_ty(ctx: &QueryContext<'_>, entity: Entity, args: Vec<HirTy>, span: &Span) -> HirTy {
    let span = span.clone();
    match ctx.get::<NodeKind>(entity).cloned() {
        Some(NodeKind::Enum) => HirTy::Enum { entity, args, span },
        Some(NodeKind::Protocol) => HirTy::Protocol { entity, args, span },
        _ => HirTy::Struct { entity, args, span },
    }
}

/// E141: a type the language names (sugar or a lang item) has no declaration.
fn undefined_lang_type(ctx: &QueryContext<'_>, name: &str, span: &Span) -> HirTy {
    ctx.accumulate(
        Diagnostic::error()
            .with_code("E141")
            .with_message(format!("{name} is not defined"))
            .with_labels(vec![Label::primary(span.file_id, span.range())])
            .with_notes(vec!["is the standard library imported?".to_string()]),
    );
    HirTy::Error(span.clone())
}

/// Fill in default type arguments for type parameters beyond user-provided args.
/// Defaults are stored as `TypeAnnotation` on the type param entity and lowered in
/// the defining scope so e.g. `H = DefaultHasher` resolves in the declaring module.
/// Stops on the first type param without a default (defaults must be trailing).
fn fill_type_arg_defaults(
    ctx: &QueryContext<'_>,
    root: Entity,
    entity: Entity,
    mut args: Vec<HirTy>,
) -> Vec<HirTy> {
    let Some(tp) = ctx.get::<TypeParams>(entity) else {
        return args;
    };
    if args.len() >= tp.0.len() {
        return args;
    }
    let type_params = tp.0.clone();
    for &param in type_params.iter().skip(args.len()) {
        match ctx.query(LowerTypeAnnotation {
            entity: param,
            root,
        }) {
            Some(default_ty) => args.push(default_ty),
            None => break,
        }
    }
    args
}

// ===== LowerCtx delegation =====

impl LowerCtx<'_> {
    /// Lower an AST type to an HIR type. Delegates to the standalone function.
    /// In-body types here are overwhelmingly expression type arguments
    /// (`make[T]()`), so refs default to the generic-arg rejection; binding
    /// annotations and closure params use `lower_type_in` instead.
    pub fn lower_type(&mut self, ty: &AstType) -> HirTy {
        self.lower_type_in(ty, RefPosition::GenericArg)
    }

    /// Lower an AST type, classifying a top-level `&T` by `pos`. In-body
    /// positions accept aggregate refs (stage 2b): explicit `f[&T]` type
    /// args and `let o: Optional[&T]` annotations are legal; the bare
    /// positions (E482 binding, E480 closure param) still reject by `pos`.
    pub fn lower_type_in(&mut self, ty: &AstType, pos: RefPosition) -> HirTy {
        let lowered = lower_ast_type(self.ctx, self.owner, self.root, ty);
        reject_ref_types(self.ctx, lowered, pos, RefPolicy::AllowAggregate)
    }
}

/// A conformance's protocol arguments — the `written` ones lowered in the
/// declaring `source`'s scope, then each remaining protocol type param's
/// declared default (`: Addable` is `: Addable[Self]`, `: LeftShift` is
/// `: LeftShift[Int64]`). A default's `Self` stays `HirTy::SelfType(protocol)`
/// for the caller to read as the conformer. Stops at the first param with
/// neither. THE one place conformance args are completed with defaults.
pub fn conformance_protocol_args(
    ctx: &QueryContext<'_>,
    root: Entity,
    protocol: Entity,
    source: Entity,
    written: &[AstType],
) -> Vec<HirTy> {
    let mut args: Vec<HirTy> = written
        .iter()
        .map(|ast| lower_ast_type(ctx, source, root, ast))
        .collect();
    let params = ctx
        .get::<kestrel_ast_builder::TypeParams>(protocol)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    for &param in params.iter().skip(args.len()) {
        let Some(default) = ctx.query(LowerTypeAnnotation {
            entity: param,
            root,
        }) else {
            break;
        };
        args.push(default);
    }
    args
}

// ===== Queries =====

/// Query: lower a declaration entity's TypeAnnotation to HirTy.
///
/// Reads the `TypeAnnotation` component and resolves the AstType
/// to an HirTy using name resolution in the entity's scope.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct LowerTypeAnnotation {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for LowerTypeAnnotation {
    type Output = Option<HirTy>;

    fn describe(&self) -> String {
        format!("LowerTypeAnnotation(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<HirTy> {
        let type_ann = ctx.get::<TypeAnnotation>(self.entity)?;
        let nk = ctx.get::<NodeKind>(self.entity);

        // E490: `throws` desugars the return to `Result` sugar — a ref can
        // never ride an effect wrapper (the ret_borrow ABI is not
        // expressible in an enum payload). Two shapes: `Result{ok: Ref}`
        // (init effect) and `Ref{inner: Result}` (`-> &T throws E` — the
        // `&` prefix binds looser than the throws tail, wrapping the
        // sugar). Checked on the AST so the wording names the sugar, not a
        // generic nested-arg error. An explicit `&Result[T, E]` annotation
        // spells the generic by NAME and is untouched.
        let throws_ref = match &type_ann.0 {
            AstType::Result { ok, span, .. } if matches!(ok.as_ref(), AstType::Ref { .. }) => {
                Some(span)
            },
            AstType::Ref { inner, span, .. }
                if matches!(inner.as_ref(), AstType::Result { .. }) =>
            {
                Some(span)
            },
            _ => None,
        };
        if matches!(nk, Some(NodeKind::Function))
            && let Some(span) = throws_ref
        {
            ctx.accumulate(
                Diagnostic::error()
                    .with_code("E490")
                    .with_message("a throwing function cannot return a reference")
                    .with_labels(vec![
                        Label::primary(span.file_id, span.range()).with_message(
                            "`throws` wraps the return in `Result` — a reference \
                                       cannot live in an enum payload",
                        ),
                    ]),
            );
            return Some(HirTy::Error(span.clone()));
        }

        let lowered = lower_ast_type(ctx, self.entity, self.root, &type_ann.0);

        // E481 carve-out (stage 1): a ref RETURN is legal for functions and
        // computed-property GETTERS (the Pointer-bridge `var value: &T`
        // shape — Field + Computed + Gettable, NOT Settable: a settable
        // property pairs with a setter, which is the call-as-place world of
        // stage 1.5). Subscripts stay rejected for the same reason;
        // init/deinit never return. The pointee subtree is still walked
        // (E487 nesting, E480 fn-type params, ...).
        // Stage 1.5: RefAccessor entities carry the SYNTHESIZED `&T` /
        // `&mutating T` return built by `spawn_ref_accessor` — always legal
        // (the user-facing rule is unchanged: a ref type never appears in a
        // subscript/property SOURCE signature).
        let is_computed_getter = matches!(nk, Some(NodeKind::Field))
            && ctx.get::<Computed>(self.entity).is_some()
            && ctx.get::<Gettable>(self.entity).is_some()
            && ctx.get::<Settable>(self.entity).is_none();
        if (matches!(nk, Some(NodeKind::Function | NodeKind::RefAccessor)) || is_computed_getter)
            && let HirTy::Ref {
                inner,
                mutating,
                span,
            } = lowered
        {
            let inner =
                reject_ref_types(ctx, *inner, RefPosition::Other, RefPolicy::AllowAggregate);
            return Some(HirTy::Ref {
                inner: Box::new(inner),
                mutating,
                span,
            });
        }

        // Stage 2d: an ASSOC-TYPE BINDING (`type Item = &T` in a struct/
        // enum/extension conformance) may be a bare ref or carry refs in
        // aggregate positions — ref-Item iterators hang off this. The carve
        // is restricted to TRIVIAL member aliases: those are eagerly
        // expanded at every named use (`let x: Foo.Item` re-applies the
        // use-site position rules, E482/E480 — nothing smuggles), while
        // generic or bounded aliases stay Strict (their RHS is reused across
        // instantiations). Protocol-parented
        // aliases (assoc DECLS and their defaults) also stay Strict.
        let parent_kind = ctx
            .parent_of(self.entity)
            .and_then(|p| ctx.get::<NodeKind>(p).cloned());
        if matches!(nk, Some(NodeKind::TypeAlias))
            && matches!(
                parent_kind,
                Some(NodeKind::Struct | NodeKind::Enum | NodeKind::Extension)
            )
            && is_trivial_alias(ctx, self.entity)
        {
            return Some(reject_ref_types_allowing_top_ref(ctx, lowered));
        }

        // A TypeAnnotation on a callable is its return annotation; on a
        // field/enum-case it is the stored type. Classify the ref rejection
        // accordingly (stage 1 carved out only the Return position, above;
        // stage 2b accepts aggregate positions everywhere EXCEPT alias
        // RHS / other annotations, which stay Strict).
        let (pos, policy) = match nk {
            // A failable member's ref accessor lends `Optional[&T]`.
            Some(
                NodeKind::Function
                | NodeKind::Initializer
                | NodeKind::Subscript
                | NodeKind::Deinit
                | NodeKind::RefAccessor,
            ) => (RefPosition::Return, RefPolicy::AllowAggregate),
            Some(NodeKind::Field | NodeKind::EnumCase) => {
                (RefPosition::Field, RefPolicy::AllowAggregate)
            },
            Some(NodeKind::TypeParameter) => (RefPosition::GenericArg, RefPolicy::AllowAggregate),
            _ => (RefPosition::Other, RefPolicy::Strict),
        };
        Some(reject_ref_types(ctx, lowered, pos, policy))
    }
}

/// Query: lower a callable entity's declared return type.
///
/// Applies the language rule so every consumer gets the same answer:
/// if the callable has an explicit `-> T` (`TypeAnnotation`), lower it;
/// otherwise default to unit `()`. This replaces ad-hoc `unwrap_or` chains
/// that previously each picked their own fallback (fresh TyVar, unit, or
/// Error) at different call sites.
///
/// Initializers have no annotation and are treated as returning unit here.
/// Their "actual" return is the parent struct, but every consumer of init
/// calls (solve_member, emit_call_maybe_init) wires up the result via a
/// dedicated `self` slot, so the declared return is immaterial — making it
/// unit matches that convention and keeps the query total.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct LowerCallableReturnType {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for LowerCallableReturnType {
    type Output = HirTy;

    fn describe(&self) -> String {
        format!("LowerCallableReturnType(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> HirTy {
        ctx.query(LowerTypeAnnotation {
            entity: self.entity,
            root: self.root,
        })
        .unwrap_or_else(|| HirTy::Tuple(Vec::new(), Span::synthetic(0)))
    }
}

/// A callable's reference-return convention (`-> &T` / `-> &mutating T`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct RefReturn {
    pub mutating: bool,
}

/// Query: does this callable return a reference (the `ret_borrow` ABI)?
///
/// THE single front-end derivation of the return convention (the MIR twin is
/// `kestrel_mir::item::function::ret_convention`). Consumers — the solver's
/// ref-returning-function-as-value check, analyze's mutability classifier and
/// ambiguous-root rule, MIR signature lowering — ask this query; nobody
/// re-matches `HirTy::Ref` ad hoc. CONTRACT: this (keyed by the resolved
/// callee entity) is the ground truth for "is this call a place"; an
/// expression's recorded `&T` type is a sufficient-but-not-necessary signal
/// (solver ordering can pin a call-result var to the pointee type first).
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct CallableRefReturn {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for CallableRefReturn {
    type Output = Option<RefReturn>;

    fn describe(&self) -> String {
        format!("CallableRefReturn(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<RefReturn> {
        let ret = ctx.query(LowerCallableReturnType {
            entity: self.entity,
            root: self.root,
        });
        match ret {
            HirTy::Ref { mutating, .. } => Some(RefReturn { mutating }),
            _ => None,
        }
    }
}

/// A subscript's / computed property's place-accessor children (stage 1.5).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PlaceAccessorInfo {
    /// The `ref { … }` child (read provider), if declared.
    pub ref_accessor: Option<Entity>,
    /// The `mutating ref { … }` child (write/RMW provider), if declared.
    pub mutating_ref_accessor: Option<Entity>,
}

impl PlaceAccessorInfo {
    /// The accessor a FAILABLE member's read calls. A read that a
    /// `&mutating` payload binder writes through (`if let .Some(&mutating
    /// v) = b.first`) takes the `mutating ref` (`Optional[&mutating T]`);
    /// every other read takes `ref`. A missing `mutating ref` falls back to
    /// `ref`, and analyze rejects the binder (E210).
    pub fn failable_read_accessor(&self, mutating: bool) -> Option<Entity> {
        match (mutating, self.mutating_ref_accessor) {
            (true, Some(accessor)) => Some(accessor),
            _ => self.ref_accessor,
        }
    }
}

/// Query: the place-accessor children of a Subscript/Field member.
///
/// THE single discovery source for provider routing — type inference (read
/// provider types the member expr `&T`), analyze (mutability classification,
/// decl checks), and mir-lower (per-operation callee routing) all ask this
/// query; nobody walks `children_of` for `NodeKind::RefAccessor` ad hoc.
/// Returns None when the member has no ref accessors (the get/set world).
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct PlaceAccessors {
    pub entity: Entity,
}

impl QueryFn for PlaceAccessors {
    type Output = Option<PlaceAccessorInfo>;

    fn describe(&self) -> String {
        format!("PlaceAccessors(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<PlaceAccessorInfo> {
        let mut info = PlaceAccessorInfo {
            ref_accessor: None,
            mutating_ref_accessor: None,
        };
        for &child in ctx.children_of(self.entity) {
            if matches!(ctx.get::<NodeKind>(child), Some(NodeKind::RefAccessor)) {
                if ctx.get::<MutatingAccessor>(child).is_some() {
                    info.mutating_ref_accessor = Some(child);
                } else {
                    info.ref_accessor = Some(child);
                }
            }
        }
        (info.ref_accessor.is_some() || info.mutating_ref_accessor.is_some()).then_some(info)
    }
}

/// Query: lower a declaration entity's Callable param types to HirTy.
///
/// Reads the `Callable` component and lowers each param's type annotation.
/// Returns a Vec indexed to match `Callable.params` — None for unannotated params.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct LowerCallableTypes {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for LowerCallableTypes {
    type Output = Option<Vec<Option<HirTy>>>;

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<Vec<Option<HirTy>>> {
        let callable = ctx.get::<Callable>(self.entity)?;
        // Enum payloads live in the Callable component but are STORAGE
        // slots, not parameters: stage 2b accepts refs there (Field
        // position), while real params keep E480 on bare refs — ref-bearing
        // AGGREGATE params (`o: Optional[&T]`) are legal either way.
        let pos = if matches!(ctx.get::<NodeKind>(self.entity), Some(NodeKind::EnumCase)) {
            RefPosition::Field
        } else {
            RefPosition::Param
        };
        Some(
            callable
                .params
                .iter()
                .map(|p| {
                    p.ty.as_ref().map(|ast_ty| {
                        let lowered = lower_ast_type(ctx, self.entity, self.root, ast_ty);
                        // A param spelled literally `Self` inside a ref-target
                        // extension (`extend &T`) resolves to the extended ref
                        // type itself — the one place a top-level ref param is
                        // the EXTENDED TYPE, not a smuggled `&T` annotation
                        // (which keeps E480). The pointee subtree still walks.
                        if is_bare_self_ast(ast_ty) {
                            return reject_ref_types_allowing_top_ref(ctx, lowered);
                        }
                        reject_ref_types(ctx, lowered, pos, RefPolicy::AllowAggregate)
                    })
                })
                .collect(),
        )
    }
}

/// Query: lower an extension target's type arguments to HirTy.
///
/// For `extend Box[lang.i64]`, returns `Some(vec![HirTy for i64])`.
/// For `extend Box` (no type args), returns `Some(vec![])`.
/// Written args are padded with the target's declared defaults
/// (`extend Array[T]` lowers to `[T, GlobalAllocator]`).
/// Returns None if the entity has no ExtensionTarget component.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct LowerExtensionTargetTypeArgs {
    pub extension: Entity,
    pub root: Entity,
}

impl QueryFn for LowerExtensionTargetTypeArgs {
    type Output = Option<Vec<HirTy>>;

    fn describe(&self) -> String {
        format!("LowerExtensionTargetTypeArgs(ext={:?})", self.extension)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<Vec<HirTy>> {
        let target = ctx.get::<ExtensionTarget>(self.extension)?;
        // Ref target (`extend &T` / `extend &mutating T`): the POINTEE is the
        // synthetic `lang.&` entity's single type arg. Strict pointee walk —
        // `&&T` never parses past E487, and a ref-bearing pointee has no
        // meaning here.
        if let AstType::Ref { inner, .. } = &target.0 {
            let lowered = lower_ast_type(ctx, self.extension, self.root, inner);
            let lowered =
                reject_ref_types(ctx, lowered, RefPosition::GenericArg, RefPolicy::Strict);
            return Some(vec![lowered]);
        }
        // Sugar targets (`extend [T]`, `extend T?`, `extend [K: V]`) carry
        // their type arguments inline, and so does a tuple target
        // (`extend (X, Y)`: the elements are `lang.(,)`'s args).
        let sugar_args: Option<Vec<&AstType>> = match &target.0 {
            AstType::Tuple(elems, _) => Some(elems.iter().collect()),
            AstType::Array(elem, _) | AstType::Optional(elem, _) => Some(vec![elem.as_ref()]),
            AstType::Dictionary(key, val, _) => Some(vec![key.as_ref(), val.as_ref()]),
            _ => None,
        };
        if let Some(args) = sugar_args {
            let lowered = args
                .into_iter()
                .map(|a| lower_ast_type(ctx, self.extension, self.root, a))
                .collect();
            return Some(self.fill_defaults(ctx, lowered));
        }
        let AstType::Named { segments, .. } = &target.0 else {
            return Some(vec![]);
        };

        // Type args are on the last path segment (the type name)
        let Some(last_seg) = segments.last() else {
            return Some(vec![]);
        };

        if last_seg.type_args.is_empty() {
            return Some(self.bare_target_args(ctx));
        }

        // If the target's arity is known and the extension provides too many
        // args, truncate. The arity-mismatch analyzer (E453) reports the
        // excess; lowering "cannot find type 'X'" for the extras would be
        // redundant noise. Args beyond the expected count become HirTy::Error
        // without triggering a name-resolution diagnostic.
        let expected_arity = ctx
            .query(ExtensionTargetEntity {
                extension: self.extension,
                root: self.root,
            })
            .and_then(|target| ctx.get::<TypeParams>(target).map(|tp| tp.0.len()));

        // Lower each type arg in the extension's own scope (so type params like T are visible)
        let context = self.extension;
        let limit = expected_arity.unwrap_or(last_seg.type_args.len());
        let args = last_seg
            .type_args
            .iter()
            .enumerate()
            .map(|(i, ast_ty)| {
                if i < limit {
                    let lowered = lower_ast_type(ctx, context, self.root, ast_ty);
                    // Extension targets stay Strict: extending a
                    // ref-instantiation engages witness machinery (2d).
                    reject_ref_types(ctx, lowered, RefPosition::GenericArg, RefPolicy::Strict)
                } else {
                    HirTy::Error(ast_type_span(ast_ty))
                }
            })
            .collect();
        Some(self.fill_defaults(ctx, args))
    }
}

impl LowerExtensionTargetTypeArgs {
    /// Args for a bare target (`extend String`, `extend Dictionary`): its
    /// defaulted params take their defaults, as when some args are written,
    /// so `extend String` is `extend String[GlobalAllocator]` (Rust's rule).
    /// The params before them stay open, as the target's own params.
    /// Empty when nothing is defaulted: the extension covers every
    /// instantiation (`extend Range`).
    fn bare_target_args(&self, ctx: &QueryContext<'_>) -> Vec<HirTy> {
        let Some(target) = ctx.query(ExtensionTargetEntity {
            extension: self.extension,
            root: self.root,
        }) else {
            return vec![];
        };
        let params = ctx
            .get::<TypeParams>(target)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        let has_default = |&p: &Entity| {
            ctx.query(LowerTypeAnnotation {
                entity: p,
                root: self.root,
            })
            .is_some()
        };
        let Some(first_default) = params.iter().position(has_default) else {
            return vec![];
        };
        let Some(written) = ctx.get::<ExtensionTarget>(self.extension) else {
            return vec![];
        };
        let span = ast_type_span(&written.0);
        let open = params[..first_default]
            .iter()
            .map(|&p| HirTy::Param(p, span.clone()))
            .collect();
        fill_type_arg_defaults(ctx, self.root, target, open)
    }

    /// Pads written args with the target's trailing type-param defaults, so
    /// `extend Array[T]` extends `Array[T, GlobalAllocator]` (Rust's rule):
    /// an extension that names some args means the defaults for the rest.
    fn fill_defaults(&self, ctx: &QueryContext<'_>, args: Vec<HirTy>) -> Vec<HirTy> {
        let Some(target) = ctx.query(ExtensionTargetEntity {
            extension: self.extension,
            root: self.root,
        }) else {
            return args;
        };
        fill_type_arg_defaults(ctx, self.root, target, args)
    }
}

/// Is the negative bound of `some P and not X` the `Copyable` builtin?
///
/// Entity comparison is the source of truth; the last-segment string match is
/// a fallback for stdlib-less fixtures where the builtin entity isn't
/// registered (mirrors `nominal_copy_semantics_impl` in kestrel-semantics).
/// Whether the negative bound `neg` names the implicit builtin `builtin`
/// (`Copyable` or `Static`).
fn negative_bound_is(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    neg: &AstType,
    builtin: Builtin,
) -> bool {
    let AstType::Named { segments, .. } = neg else {
        return false;
    };
    let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
    if let TypeResolution::Found(entity) = ctx.query(ResolveTypePath {
        segments: seg_names,
        context: owner,
        root,
    }) {
        return ctx.query(ResolveBuiltin { builtin, root }) == Some(entity);
    }
    segments.last().is_some_and(|s| s.name == builtin.name())
}

fn ast_type_span(ty: &AstType) -> Span {
    match ty {
        AstType::Named { span, .. }
        | AstType::Tuple(_, span)
        | AstType::Function { span, .. }
        | AstType::Array(_, span)
        | AstType::Optional(_, span)
        | AstType::Dictionary(_, _, span)
        | AstType::Result { span, .. }
        | AstType::Unit(span)
        | AstType::Never(span)
        | AstType::Inferred(span)
        | AstType::Some { span, .. }
        | AstType::Any { span, .. }
        | AstType::Builtin(_, span)
        | AstType::Ref { span, .. } => span.clone(),
    }
}

/// If `param` is used from inside a struct/enum nested in the declaration
/// that binds it, return that nested type. Nested types don't inherit their
/// container's type parameters (fuzz M13): `Outer[Int64].Inner` has no slot
/// for `T`, so a use would leave `T` unbound after specialization. Uses
/// directly in the binder — or its methods — are fine.
fn nested_type_capturing_param(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    param: Entity,
) -> Option<Entity> {
    let binder = ctx.parent_of(param)?;
    let mut nested = None;
    let mut cur = Some(owner);
    while let Some(e) = cur {
        if e == binder {
            return nested;
        }
        match ctx.get::<NodeKind>(e) {
            // The innermost nominal type we pass through is the offender.
            Some(NodeKind::Struct | NodeKind::Enum) if nested.is_none() => nested = Some(e),
            // `extend Outer[T] { struct Inner { ... T ... } }` binds Outer's
            // own parameter, so the extension stands in for the binder.
            Some(NodeKind::Extension) => {
                let lhs = ctx.query(kestrel_name_res::ExtensionLhsParams { extension: e, root });
                if lhs.iter().any(|&(_, p)| p == param) {
                    return nested;
                }
            },
            _ => {},
        }
        cur = ctx.parent_of(e);
    }
    None
}

fn report_outer_param_in_nested_type(
    ctx: &QueryContext<'_>,
    nested: Entity,
    param: Entity,
    segments: &[kestrel_ast::PathSegment],
    span: &Span,
) {
    let name = segments.last().map(|s| s.name.clone()).unwrap_or_default();
    let nested_name = ctx
        .get::<kestrel_ast_builder::Name>(nested)
        .map(|n| n.0.clone())
        .unwrap_or_default();
    let mut labels = vec![
        Label::primary(span.file_id, span.range())
            .with_message(format!("'{name}' belongs to an enclosing type")),
    ];
    if let Some(decl) = ctx.get::<DeclSpan>(param) {
        labels.push(
            Label::secondary(decl.0.file_id, decl.0.range())
                .with_message(format!("'{name}' is declared here")),
        );
    }
    ctx.accumulate(
        Diagnostic::error()
            .with_code("E634")
            .with_message(format!(
                "nested type '{nested_name}' cannot use type parameter '{name}' of an enclosing type"
            ))
            .with_labels(labels)
            .with_notes(vec![format!(
                "nested types do not inherit their container's type parameters; give \
                 '{nested_name}' its own parameter, e.g. `{nested_name}[{name}2]`"
            )]),
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_ast::PathSegment;
    use kestrel_ast_builder::{Name, Typed};
    use kestrel_hecs::World;

    fn span() -> Span {
        Span::synthetic(0)
    }

    fn seg(name: &str) -> PathSegment {
        PathSegment {
            name: name.into(),
            type_args: vec![],
            span: span(),
        }
    }

    /// An associated type reference (`Iter.Item` where `Item` is a TypeAlias
    /// child of the `Iter` protocol) must lower to `HirTy::AssocProjection`,
    /// preserving the base (`Iter`) so the solver can project it through a
    /// concrete receiver. Previously this arm returned `HirTy::AliasUse`
    /// dropping the base, which caused associated-type names to leak into
    /// diagnostics ("Array[Item]" instead of "Array[Int64]").
    #[test]
    fn associated_type_lowers_to_assoc_projection() {
        let mut world = World::new();
        world.begin_revision();

        let root = world.spawn();
        world.set(root, NodeKind::Module);
        world.set(root, Name(Name::ROOT.into()));

        let iter_proto = world.spawn();
        world.set(iter_proto, NodeKind::Protocol);
        world.set(iter_proto, Name("TargetIterator".into()));
        world.set(iter_proto, Typed);
        world.set_parent(iter_proto, root);

        let item_alias = world.spawn();
        world.set(item_alias, NodeKind::TypeAlias);
        world.set(item_alias, Name("Item".into()));
        world.set(item_alias, Typed);
        world.set_parent(item_alias, iter_proto);

        let ctx = world.query_context();
        let ast_ty = AstType::Named {
            segments: vec![seg("TargetIterator"), seg("Item")],
            span: span(),
        };
        let lowered = lower_ast_type(&ctx, root, root, &ast_ty);
        match lowered {
            HirTy::AssocProjection { base, assoc, .. } => {
                assert_eq!(assoc, item_alias);
                match *base {
                    HirTy::Protocol { entity, .. } => assert_eq!(entity, iter_proto),
                    other => panic!("expected Protocol base, got {other:?}"),
                }
            },
            other => panic!("expected AssocProjection, got {other:?}"),
        }
    }

    /// Non-associated TypeAliases (parent is Module, not Protocol) never
    /// become an `AssocProjection`. Guards against over-broadening the
    /// `parent_is_protocol` branch. Without a definition there is nothing to
    /// expand, so the alias stays abstract.
    #[test]
    fn module_level_alias_is_not_a_projection() {
        let mut world = World::new();
        world.begin_revision();

        let root = world.spawn();
        world.set(root, NodeKind::Module);
        world.set(root, Name(Name::ROOT.into()));

        let alias = world.spawn();
        world.set(alias, NodeKind::TypeAlias);
        world.set(alias, Name("Fd".into()));
        world.set(alias, Typed);
        // no TypeAnnotation → nothing to expand
        world.set_parent(alias, root);

        let ctx = world.query_context();
        let ast_ty = AstType::Named {
            segments: vec![seg("Fd")],
            span: span(),
        };
        let lowered = lower_ast_type(&ctx, root, root, &ast_ty);
        assert!(
            matches!(lowered, HirTy::AbstractAssoc { entity, .. } if entity == alias),
            "got {lowered:?}"
        );
    }

    /// A generic alias expands at lowering: `Pair[Int64]` with
    /// `type Pair[T] = (T, T)` is the tuple itself, so no later stage can
    /// see an unexpanded alias.
    #[test]
    fn generic_alias_expands_with_its_arguments() {
        let mut world = World::new();
        world.begin_revision();

        let root = world.spawn();
        world.set(root, NodeKind::Module);
        world.set(root, Name(Name::ROOT.into()));

        let int = world.spawn();
        world.set(int, NodeKind::Struct);
        world.set(int, Name("Int64".into()));
        world.set(int, Typed);
        world.set_parent(int, root);

        let alias = world.spawn();
        world.set(alias, NodeKind::TypeAlias);
        world.set(alias, Name("Pair".into()));
        world.set(alias, Typed);
        world.set_parent(alias, root);
        let t = world.spawn();
        world.set(t, NodeKind::TypeParameter);
        world.set(t, Name("T".into()));
        world.set_parent(t, alias);
        world.set(alias, kestrel_ast_builder::TypeParams(vec![t]));
        world.set(
            alias,
            TypeAnnotation(AstType::Tuple(
                vec![
                    AstType::Named {
                        segments: vec![seg("T")],
                        span: span(),
                    },
                    AstType::Named {
                        segments: vec![seg("T")],
                        span: span(),
                    },
                ],
                span(),
            )),
        );

        let ctx = world.query_context();
        let mut pair = seg("Pair");
        pair.type_args = vec![AstType::Named {
            segments: vec![seg("Int64")],
            span: span(),
        }];
        let ast_ty = AstType::Named {
            segments: vec![pair],
            span: span(),
        };
        match lower_ast_type(&ctx, root, root, &ast_ty) {
            HirTy::Tuple(elems, _) => {
                assert_eq!(elems.len(), 2);
                for e in elems {
                    assert!(
                        matches!(e, HirTy::Struct { entity, .. } if entity == int),
                        "{e:?}"
                    );
                }
            },
            other => panic!("expected the expanded tuple, got {other:?}"),
        }
    }
}
