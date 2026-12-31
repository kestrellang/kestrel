//! # Assignment Validation Analyzer
//!
//! Checks that assignment targets are valid and mutable:
//! - Cannot assign to `let` bindings (immutable locals)
//! - Cannot assign to immutable fields (no `Settable` component)
//! - Cannot assign to arbitrary expressions (calls, literals, etc.)
//!
//! In initializers, assigning to `self.field` is allowed even for let fields,
//! since the initializer is constructing the instance.
//!
//! ## Diagnostics
//!
//! ### E200 — `assign_to_immutable` (Error, Correctness)
//!
//! **Message:** "cannot assign to immutable variable '{name}'"
//!
//! **Labels:**
//! - Primary: the assignment target
//!   - Span source: `util::expr_span` on the target `HirExprId`
//!   - Message: "declared as 'let'"
//!
//! **Notes:** (none)
//!
//! ### E201 — `assign_to_immutable_field` (Error, Correctness)
//!
//! **Message:** "cannot assign to immutable field '{name}'"
//!
//! **Labels:**
//! - Primary: the assignment target
//!   - Span source: `util::expr_span` on the target `HirExprId`
//!   - Message: "field is not settable" (a `let` field), or "cannot assign
//!     through immutable binding" (a mutable field on an immutable base, or a
//!     write through a stored `&mutating` field whose holder is immutable)
//!
//! **Notes:**
//! - "a '&mutating' field gives no interior mutability: writing through it
//!   needs a mutable holder (a 'var', or a 'mutating' method)" (stored ref
//!   field writes only)
//!
//! ### E202 — `assign_to_expression` (Error, Correctness)
//!
//! **Message:** "cannot assign to this expression"
//!
//! **Labels:**
//! - Primary: the assignment target
//!   - Span source: `util::expr_span` on the target `HirExprId`
//!   - Message: "not a valid assignment target"
//!
//! **Notes:** (none)
//!
//! ### E208 — `assign_through_shared_ref` (Error, Correctness)
//!
//! **Message:** "cannot assign through a shared reference"
//!
//! Fired when the assignment target is a `&T`-returning call or getter
//! (`arr.at(index: i) = v`, `cell.value = v`). `&mutating T` places are
//! writable; `&T` places are read-only. The compound-assignment twin
//! (`arr.at(index: i) += v`) is E207 from the access-mode analyzer (the
//! desugared `addAssign` receiver is a mutating use of a shared ref).
//!
//! **Labels:**
//! - Primary: the assignment target
//!   - Message: "this is a '&T' place; only '&mutating T' places can be written"
//!
//! **Notes:** (none)
//!
//! ### E214 — `assign_to_failable_place` (Error, Correctness)
//!
//! **Message:** "cannot assign to failable place '{name}'"
//!
//! A failable member (`var first?: T`, `subscript(...)? -> T`) may not
//! exist, so assignment through it is rejected — there is no place to store
//! into when it is absent. The exception is a plain `=` on a failable member
//! that declares `set`: the setter takes `Optional[T]` and decides what an
//! absent place means (`dict(k) = v` inserts, `dict(k) = null` removes).
//! Compound assignment needs the current value, so it is always rejected.
//!
//! ### E215 — `ref_field_set_on_some_paths` (Error, Correctness)
//!
//! **Message:** "cannot tell whether this sets reference field '{name}' or
//! writes through it"
//!
//! In an initializer the first assignment to a reference field sets where it
//! points, and a later one writes through it. This assignment is the first on
//! some paths and a later one on others (after an `if` that sets the field,
//! or in a loop), so it has no single meaning. The `InitFlow` query decides.
//!
//! **Labels:**
//! - Primary: the assignment target
//!   - Span source: `util::expr_span` on the target `HirExprId`
//!   - Message: "'{name}' is already set on only some paths to here"
//!
//! **Notes:**
//! - "the first assignment to a reference field sets where it points; later
//!   ones write through it"
//! - "set the field exactly once on every path"

use crate::context::BodyContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, BodyCheck, Describe};
use crate::util;
use kestrel_ast_builder::{NodeKind, Settable, Static};
use kestrel_hir::body::*;
use kestrel_type_infer::AssignKind;

static DESCRIPTORS: &[DiagnosticDescriptor] = &[
    DiagnosticDescriptor {
        id: "E200",
        name: "assign_to_immutable",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E201",
        name: "assign_to_immutable_field",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E202",
        name: "assign_to_expression",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E208",
        name: "assign_through_shared_ref",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E214",
        name: "assign_to_failable_place",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E215",
        name: "ref_field_set_on_some_paths",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
];

pub struct AssignmentAnalyzer;

impl Describe for AssignmentAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::Assignment
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

impl BodyCheck for AssignmentAnalyzer {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic> {
        let is_initializer = cx
            .query
            .get::<NodeKind>(cx.entity)
            .is_some_and(|k| *k == NodeKind::Initializer);

        let mut diags = Vec::new();

        // Walk all expressions looking for Assign nodes
        for (id, expr) in cx.hir.exprs.iter() {
            let HirExpr::Assign { target, .. } = expr else {
                continue;
            };
            if push_if_failable(cx, *target, AssignShape::Plain, &mut diags) {
                continue;
            }
            if sets_ref_field(cx, id, *target, &mut diags) {
                continue;
            }
            check_target(cx, *target, is_initializer, &mut diags);
        }

        // Compound assignment (`lhs += rhs`) desugars to a Sugar-wrapped
        // ProtocolCall, not an Assign. The desugar's syntactic place check
        // admits call-shaped LHS tentatively (a call may return
        // `&mutating T`); the typed rejection of the rest lives here.
        // Non-call receiver shapes (locals, fields) are validated by the
        // access-mode analyzer's mutating-receiver checks.
        for (_id, expr) in cx.hir.exprs.iter() {
            let HirExpr::Sugar {
                kind: SugarKind::CompoundAssign,
                inner,
                ..
            } = expr
            else {
                continue;
            };
            let HirExpr::ProtocolCall { receiver, .. } = &cx.hir.exprs[*inner] else {
                continue;
            };
            if push_if_failable(cx, *receiver, AssignShape::Compound, &mut diags) {
                continue;
            }
            if !matches!(
                &cx.hir.exprs[*receiver],
                HirExpr::Call { .. } | HirExpr::MethodCall { .. }
            ) {
                continue;
            }
            // Stage 1.5: a member with a `mutating ref` accessor is a
            // writable place projection — base mutability is enforced by
            // the access-mode analyzer's mutating-receiver check.
            if util::accessor_place_mut_base(cx, *receiver).is_some()
                || util::member_has_mutating_ref(cx, *receiver)
            {
                continue;
            }
            match util::ref_place(cx, *receiver)
                .or_else(|| util::field_subscript_ref(cx, *receiver))
            {
                // `&mutating T` call result — a writable place.
                Some(true) => {},
                // `&T` — the access-mode analyzer reports E207 on the
                // mutating `addAssign` receiver; don't double-report.
                Some(false) => {},
                // Plain call result: a temporary, not a place.
                None => {
                    diags.push(AnalyzeDiagnostic {
                        descriptor_id: DESCRIPTORS[2].id,
                        severity: DESCRIPTORS[2].default_severity,
                        message: "left-hand side of compound assignment is not assignable".into(),
                        labels: vec![DiagLabel {
                            span: util::expr_span(cx.hir, *receiver),
                            message: "this call does not return a '&mutating' reference".into(),
                            is_primary: true,
                        }],
                        notes: vec![],
                    });
                },
            }
        }

        diags
    }
}

/// Plain `=` or compound `op=`: only a plain assignment can use a failable
/// member's setter, since compound assignment reads the current value first.
#[derive(Clone, Copy, PartialEq, Eq)]
enum AssignShape {
    Plain,
    Compound,
}

/// E214: `target` resolves to a failable member that can't take this
/// assignment. Returns whether it reported.
fn push_if_failable(
    cx: &BodyContext<'_>,
    target: HirExprId,
    shape: AssignShape,
    diags: &mut Vec<AnalyzeDiagnostic>,
) -> bool {
    let Some(member) = util::failable_member(cx, target) else {
        return false;
    };
    let has_setter = util::has_setter_child(cx, member);
    // A failable setter takes `Optional[T]`: plain `=` goes through it.
    if shape == AssignShape::Plain && has_setter {
        return false;
    }
    let name = match cx.query.get::<NodeKind>(member) {
        Some(NodeKind::Subscript) => "subscript".to_string(),
        _ => cx
            .query
            .get::<kestrel_ast_builder::Name>(member)
            .map(|n| n.0.clone())
            .unwrap_or_default(),
    };
    let effect = if cx.query.has::<kestrel_ast_builder::Throwing>(member) {
        "throwing"
    } else {
        "failable"
    };
    let d = &DESCRIPTORS[4];
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!("cannot assign to {effect} place '{name}'"),
        labels: vec![DiagLabel {
            span: util::expr_span(cx.hir, target),
            message: "this place may not exist".into(),
            is_primary: true,
        }],
        notes: vec![if has_setter {
            // Compound on a settable failable place (`dict(k) += 1`).
            "compound assignment needs the current value, which may be missing; \
             update it with a `&mutating` payload binder (`if let .Some(&mutating v) = …`) \
             or a non-failable form of the place (for a Dictionary, `dict(key, default: v) += …`)"
                .into()
        } else {
            "write through its `mutating ref` with a `&mutating` payload binder \
             (`if let .Some(&mutating v) = …`), or through the type's own API"
                .into()
        }],
    });
    true
}

/// Does `assign` set where a reference field of an initializer's `self`
/// points? Its writability then doesn't matter: nothing is written through
/// it. Reports E215 when that depends on the path.
fn sets_ref_field(
    cx: &BodyContext<'_>,
    assign: HirExprId,
    target: HirExprId,
    diags: &mut Vec<AnalyzeDiagnostic>,
) -> bool {
    let Some(field) = util::init_self_field(cx, target) else {
        return false;
    };
    if util::ref_place(cx, target).is_none() {
        return false;
    }
    match util::init_flow(cx).kind(assign) {
        AssignKind::Fill => return true,
        AssignKind::Overwrite => return false,
        AssignKind::Depends => {},
    }
    let name = util::entity_name(cx.query, field);
    let d = &DESCRIPTORS[5];
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!(
            "cannot tell whether this sets reference field '{name}' or writes through it"
        ),
        labels: vec![DiagLabel {
            span: util::expr_span(cx.hir, target),
            message: format!("'{name}' is already set on only some paths to here"),
            is_primary: true,
        }],
        notes: vec![
            "the first assignment to a reference field sets where it points; later ones \
             write through it"
                .into(),
            "set the field exactly once on every path".into(),
        ],
    });
    true
}

/// Validate an assignment target, emitting diagnostics for violations.
fn check_target(
    cx: &BodyContext<'_>,
    target: HirExprId,
    is_initializer: bool,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    match &cx.hir.exprs[target] {
        // Local variable: check is_mut
        HirExpr::Local(local_id, _) => {
            // Named ref binding (stage 1.5 item 2): writability comes from
            // the REFERENCE type, not the binding's mutability — `r = v` on
            // a `&mutating` binding is store-through; on a shared `&` binding
            // it rebinds a `var` and is the E208 family for a `let`.
            // Mirrors the Field arm's ref_place consult.
            let local = &cx.hir.locals[*local_id];
            match util::ref_place(cx, target) {
                Some(true) => return,
                // A `var` holding a shared ref rebinds to the new ref.
                Some(false) if local.is_mut => return,
                Some(false) => {
                    push_assign_through_shared_ref(cx, target, &mut *diags);
                    return;
                },
                None => {},
            }
            if !local.is_mut && !util::is_mut_borrow_param(cx, *local_id) {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[0].id,
                    severity: DESCRIPTORS[0].default_severity,
                    message: format!("cannot assign to immutable variable '{}'", local.name),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "declared as 'let'".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // Field access: check Settable component on the resolved entity.
        // In an initializer, self.field assignments are always allowed.
        HirExpr::Field { base, name, .. } => {
            // Indirection write peel through a READ-ONLY wrapper: the field is
            // reached via `value`'s `ref` (a `&T` place) because the wrapper is
            // `Indirection` but not `MutableIndirection` — no `mutating ref`.
            // Same class as E208: a `&T` place can't be written. (D2)
            if cx
                .typed
                .indirection_peels
                .get(&target)
                .and_then(|peels| peels.last())
                .is_some_and(|p| p.mut_method.is_none())
            {
                push_assign_through_shared_ref(cx, target, diags);
                return;
            }

            // Ref-returning getter (`cell.mutatingValue = v`): the place's
            // writability comes from the REFERENCE type, not the binding —
            // skip the Settable/base-mutability checks. `&T` is read-only.
            // A stored `&mutating` field still needs a mutable base.
            match util::ref_place(cx, target) {
                Some(true) => {
                    if !ref_field_base_is_mutable(cx, target) {
                        let message = format!("cannot assign to immutable field '{name}'");
                        push_write_through_ref_field(cx, target, message, diags);
                    }
                    return;
                },
                Some(false) => {
                    push_assign_through_shared_ref(cx, target, &mut *diags);
                    return;
                },
                None => {},
            }

            // Check if base is `self` in an initializer
            let is_self_in_init = is_initializer && is_self_local(cx, *base);
            if is_self_in_init {
                return;
            }

            // Look up the resolved field entity
            if let Some(&field_entity) = cx.typed.resolutions.get(&target) {
                let is_settable = cx.query.get::<Settable>(field_entity).is_some();
                if !is_settable {
                    diags.push(AnalyzeDiagnostic {
                        descriptor_id: DESCRIPTORS[1].id,
                        severity: DESCRIPTORS[1].default_severity,
                        message: format!("cannot assign to immutable field '{}'", name),
                        labels: vec![DiagLabel {
                            span: util::expr_span(cx.hir, target),
                            message: "field is not settable".into(),
                            is_primary: true,
                        }],
                        notes: vec![],
                    });
                    return;
                }
            }

            // Field is settable — but the whole base chain must also be mutable.
            // e.g., `p.x = 10` where `p` is `let`, or `o.inner.x = 10` where
            // `inner` is `let`, is invalid. Report this as an immutable field
            // access on the assigned field.
            if !is_mutable_base(cx, *base) {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: format!("cannot assign to immutable field '{}'", name),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "cannot assign through immutable binding".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // Tuple index: check if the base is mutable
        HirExpr::TupleIndex { base, index, .. } => {
            let is_self_in_init = is_initializer && is_self_local(cx, *base);
            if is_self_in_init {
                return;
            }

            // Tuple elements are mutable if the local holding the tuple is mutable.
            // Check if the base is a mutable local.
            if !is_mutable_base(cx, *base) {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: format!("cannot assign to immutable tuple element '{}'", index),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "field is not settable".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // Def references (e.g., module-level fields) — check Settable
        HirExpr::Def(entity, _, _) => {
            let is_field = cx
                .query
                .get::<NodeKind>(*entity)
                .is_some_and(|k| *k == NodeKind::Field);
            if is_field {
                // Inside an initializer, bare `x = ...` resolves to a Def pointing
                // at a field of the enclosing struct — this is field initialization
                // and is always allowed regardless of the field's Settable marker.
                if is_initializer && cx.query.parent_of(*entity) == cx.query.parent_of(cx.entity) {
                    return;
                }
                let is_settable = cx.query.get::<Settable>(*entity).is_some();
                if !is_settable {
                    let name = util::entity_name(cx.query, *entity);
                    diags.push(AnalyzeDiagnostic {
                        descriptor_id: DESCRIPTORS[1].id,
                        severity: DESCRIPTORS[1].default_severity,
                        message: format!("cannot assign to immutable field '{}'", name),
                        labels: vec![DiagLabel {
                            span: util::expr_span(cx.hir, target),
                            message: "field is not settable".into(),
                            is_primary: true,
                        }],
                        notes: vec![],
                    });
                }
            } else {
                // Not a field — invalid target
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[2].id,
                    severity: DESCRIPTORS[2].default_severity,
                    message: "cannot assign to this expression".into(),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "not a valid assignment target".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // Subscript assignment: `arr(i) = v`. The Call resolves to the
        // subscript entity via typed.resolutions. Allowed when the subscript
        // is Settable (has a `set { }` block) and the receiver chain is
        // mutable. Non-subscript calls fall through to E202.
        HirExpr::Call { callee, .. } => {
            // `&mutating T`-returning call (`arr.mutableAt(index: i) = v`):
            // the result is a writable place; `&T` is read-only.
            match util::ref_place(cx, target) {
                Some(true) => return,
                Some(false) => {
                    push_assign_through_shared_ref(cx, target, &mut *diags);
                    return;
                },
                None => {},
            }
            let Some(&sub_entity) = cx.typed.resolutions.get(&target) else {
                push_assign_to_expression(cx, target, &mut *diags);
                return;
            };
            if cx.query.get::<NodeKind>(sub_entity) != Some(&NodeKind::Subscript) {
                push_assign_to_expression(cx, target, &mut *diags);
                return;
            }
            if cx.query.get::<Settable>(sub_entity).is_none() {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: "cannot assign to read-only subscript".into(),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "subscript has no setter".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
                return;
            }
            let is_static = cx.query.get::<Static>(sub_entity).is_some();
            if !is_static && !is_mutable_base(cx, *callee) {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: "cannot assign to subscript on immutable binding".into(),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "cannot assign through immutable binding".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // Subscript-set through a field: `obj.field(i) = v`. The HIR
        // represents this as MethodCall (receiver = obj, method = field),
        // and inference resolves the target to the subscript entity on
        // the field's type. Same logic as the Call arm above.
        HirExpr::MethodCall { receiver, .. } => {
            // `&mutating T`-returning method call — writable place (see Call).
            // A subscript through a stored ref field writes the referent:
            // the field's ref kind decides (see `util::field_subscript_ref`).
            match util::ref_place(cx, target).or_else(|| util::field_subscript_ref(cx, target)) {
                Some(true) => {
                    if !ref_field_base_is_mutable(cx, target) {
                        let message = "cannot assign to subscript on immutable binding".into();
                        push_write_through_ref_field(cx, target, message, diags);
                    }
                    return;
                },
                Some(false) => {
                    push_assign_through_shared_ref(cx, target, &mut *diags);
                    return;
                },
                None => {},
            }
            let Some(&sub_entity) = cx.typed.resolutions.get(&target) else {
                push_assign_to_expression(cx, target, &mut *diags);
                return;
            };
            if cx.query.get::<NodeKind>(sub_entity) != Some(&NodeKind::Subscript) {
                push_assign_to_expression(cx, target, &mut *diags);
                return;
            }
            if cx.query.get::<Settable>(sub_entity).is_none() {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: "cannot assign to read-only subscript".into(),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "subscript has no setter".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
                return;
            }
            let is_static = cx.query.get::<Static>(sub_entity).is_some();
            if !is_static && !is_mutable_base(cx, *receiver) {
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[1].id,
                    severity: DESCRIPTORS[1].default_severity,
                    message: "cannot assign to subscript on immutable binding".into(),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, target),
                        message: "cannot assign through immutable binding".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        },

        // A target that failed to lower (e.g. an undefined name, E132) was
        // already reported; "not a valid assignment target" would be noise.
        HirExpr::Error { .. } => {},

        // All other expressions are invalid assignment targets
        _ => {
            push_assign_to_expression(cx, target, &mut *diags);
        },
    }
}

fn push_assign_to_expression(
    cx: &BodyContext<'_>,
    target: HirExprId,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    diags.push(AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[2].id,
        severity: DESCRIPTORS[2].default_severity,
        message: "cannot assign to this expression".into(),
        labels: vec![DiagLabel {
            span: util::expr_span(cx.hir, target),
            message: "not a valid assignment target".into(),
            is_primary: true,
        }],
        notes: vec![],
    });
}

/// E208: the target is a `&T` place — readable through, never writable.
/// E201 for a write through a stored `&mutating` field whose holder is
/// not mutable (`v.p.x = 1` with `let v`, `self.base(i) = x` in a
/// borrowing method).
fn push_write_through_ref_field(
    cx: &BodyContext<'_>,
    target: HirExprId,
    message: String,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    diags.push(AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[1].id,
        severity: DESCRIPTORS[1].default_severity,
        message,
        labels: vec![DiagLabel {
            span: util::expr_span(cx.hir, target),
            message: "cannot assign through immutable binding".into(),
            is_primary: true,
        }],
        notes: vec![
            "a '&mutating' field gives no interior mutability: writing through it \
             needs a mutable holder (a 'var', or a 'mutating' method)"
                .into(),
        ],
    });
}

fn push_assign_through_shared_ref(
    cx: &BodyContext<'_>,
    target: HirExprId,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    diags.push(AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[3].id,
        severity: DESCRIPTORS[3].default_severity,
        message: "cannot assign through a shared reference".into(),
        labels: vec![DiagLabel {
            span: util::expr_span(cx.hir, target),
            message: "this is a '&T' place; only '&mutating T' places can be written".into(),
            is_primary: true,
        }],
        notes: vec![],
    });
}

/// Check if an expression is a reference to `self` (first parameter, index 0).
fn is_self_local(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    if let HirExpr::Local(local_id, _) = &cx.hir.exprs[expr_id] {
        cx.hir.locals[*local_id].name == "self"
    } else {
        false
    }
}

/// A `&mutating` place reached through a stored ref field (`v.p`,
/// `self.base(i)`) is writable only through a mutable base: a ref field
/// gives no interior mutability (see `util::stored_ref_field_base`).
fn ref_field_base_is_mutable(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    util::stored_ref_field_base(cx, expr_id).is_none_or(|base| is_mutable_base(cx, base))
}

/// Check whether a base path is mutable. Walks through field / tuple-index
/// chains: the path is mutable only if the root local is `var` AND every
/// intermediate field along the chain is settable.
fn is_mutable_base(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    // Stage-1 refs: `&mutating T` is a mutable place; a shared `&T` is not
    // (the assignment-side surface of E207's const-cast guard — the
    // fact itself is classified once, in `util::ref_place`).
    if let Some(mutating) = util::ref_place(cx, expr_id) {
        return mutating && ref_field_base_is_mutable(cx, expr_id);
    }
    match &cx.hir.exprs[expr_id] {
        HirExpr::Local(local_id, _) => {
            cx.hir.locals[*local_id].is_mut || util::is_mut_borrow_param(cx, *local_id)
        },
        HirExpr::Field { base, .. } => {
            if let Some(&field_entity) = cx.typed.resolutions.get(&expr_id)
                && cx.query.get::<Settable>(field_entity).is_none()
            {
                return false;
            }
            is_mutable_base(cx, *base)
        },
        HirExpr::TupleIndex { base, .. } => is_mutable_base(cx, *base),
        // Chained subscripts: `matrix(i)(j) = v`. The inner `matrix(i)` must
        // itself be a settable subscript with a mutable base.
        HirExpr::Call { callee, .. } => {
            if let Some(&ent) = cx.typed.resolutions.get(&expr_id) {
                let is_sub = cx
                    .query
                    .get::<NodeKind>(ent)
                    .is_some_and(|k| *k == NodeKind::Subscript);
                if is_sub && cx.query.get::<Settable>(ent).is_none() {
                    return false;
                }
            }
            is_mutable_base(cx, *callee)
        },
        // Non-place expressions (call results, literals, etc.) — conservatively
        // treat as mutable; the type inference / validation phases handle these.
        _ => true,
    }
}
