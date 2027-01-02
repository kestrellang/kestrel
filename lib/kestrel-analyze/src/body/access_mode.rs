//! # Access Mode Analyzer
//!
//! Validates that arguments passed to `mutating` parameters are mutable lvalues.
//! A `let` binding, temporary value, or immutable field cannot be passed to a
//! `mutating` parameter since the callee would modify it.
//!
//! Walks every call and `modifying` member read, takes the operands it uses
//! mutably from `kestrel_type_infer::mutating_use` (the same fact closure
//! capture planning and E603 read), and classifies each one's mutability. So
//! does the value that an initializer sets a `&mutating` field to.
//!
//! ## Diagnostics
//!
//! - E203: `let` binding passed to `mutating` parameter
//! - E204: immutable field passed to `mutating` parameter
//! - E205: temporary value passed to `mutating` parameter

use crate::context::BodyContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, BodyCheck, Describe};
use crate::util;
use kestrel_ast_builder::{NodeKind, Settable};
use kestrel_hir::body::*;
use kestrel_type_infer::result::ResolvedTy;

static DESCRIPTORS: &[DiagnosticDescriptor] = &[
    DiagnosticDescriptor {
        id: "E203",
        name: "let_to_mutating",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E204",
        name: "immutable_field_to_mutating",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E205",
        name: "rvalue_to_mutating",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E206",
        name: "let_to_consuming",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // Stage-1 references (E-REF-20): mutating use through a SHARED `&T` —
    // the const-cast guard. Sibling of E203-E205, hence this family.
    DiagnosticDescriptor {
        id: "E207",
        name: "mutating_through_shared_ref",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // Stage-1.5 named ref bindings: `&mutating expr` of a place that
    // isn't mutable (let local/field, shared ref, get/set-only member).
    DiagnosticDescriptor {
        id: "E210",
        name: "mutable_borrow_of_immutable",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // Stage-1.5 named ref bindings: `&expr` of an rvalue — there is no
    // place to borrow.
    DiagnosticDescriptor {
        id: "E499",
        name: "borrow_of_temporary",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
];

/// Look a descriptor up by its E-code.
///
/// Emit sites name the code, never a position. The positional form
/// (`DESCRIPTORS[5]`, aliased behind `const E210: usize = 5;`) tied a code to
/// an array index with nothing but the constant's *name* — inserting a
/// descriptor in the middle silently reassigned every later code, its severity
/// and its docs link (F16). `descriptor()` makes that reordering a no-op.
fn descriptor(id: &str) -> &'static DiagnosticDescriptor {
    DESCRIPTORS
        .iter()
        .find(|d| d.id == id)
        .expect("descriptor id must be declared in this analyzer's DESCRIPTORS")
}

pub struct AccessModeAnalyzer;

impl Describe for AccessModeAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::AccessMode
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

/// Result of classifying an argument expression's mutability.
enum MutClass {
    Mutable,
    ImmutableLocal(String), // local name
    ImmutableField(String), // field name
    /// A shared `&T` place (ret_borrow call result). Distinct from Temporary
    /// — temporaries are owned and may be mutated; a shared ref must not be.
    SharedRef,
    /// Storage that a temporary pointer points at (`p.offset(by: i).value`).
    /// An assignment may write it, but a `mutating` use may not: it is
    /// treated like [`MutClass::SharedRef`].
    PointedAt,
    Temporary,
    /// The value a subscript without a setter returned (`x(i)`). A temporary,
    /// except that an assignment into it is an error: `x(i).a = v` looks like
    /// a write to `x` but would be lost.
    ReadOnlySubscript,
}

/// May an assignment write into the place or temporary `expr_id`, as the base
/// of its target (`base.x = v`, `base(i) = v`)?
pub(super) fn is_assignable_base(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    match classify_mutability(cx, expr_id) {
        MutClass::Mutable | MutClass::Temporary | MutClass::PointedAt => true,
        MutClass::ImmutableLocal(_)
        | MutClass::ImmutableField(_)
        | MutClass::SharedRef
        | MutClass::ReadOnlySubscript => false,
    }
}

impl BodyCheck for AccessModeAnalyzer {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic> {
        let mut diags = Vec::new();

        for (expr_id, expr) in cx.hir.exprs.iter() {
            match expr {
                HirExpr::Call { callee, .. } => {
                    check_mutating_kind_call(cx, *callee, &mut diags);
                    check_mutating_operands(cx, expr_id, "subscript", &mut diags);
                },
                HirExpr::MethodCall { .. }
                | HirExpr::ProtocolCall { .. }
                | HirExpr::ImplicitMember { .. } => {
                    check_mutating_operands(cx, expr_id, "", &mut diags);
                },
                // `self.r = v` that sets a `&mutating` field: like a memberwise
                // argument for one, `v` is lent to be mutated.
                HirExpr::Assign { target, value, .. }
                    if util::ref_place(cx, *target) == Some(true)
                        && util::sets_ref_field(cx, expr_id, *target) =>
                {
                    check_mutating_arg(cx, *value, &mut diags);
                },
                HirExpr::Borrow {
                    inner,
                    mutating,
                    span,
                } => {
                    check_borrow_init(cx, *inner, *mutating, span, &mut diags);
                },
                // A read of a `modifying` member (`c.next`, `c(i)`) mutates
                // the receiver. Method-call-shaped reads (`x.items(i)`) are
                // covered through the Callable's `mutating` receiver.
                HirExpr::Field { name, .. } => {
                    check_mutating_operands(cx, expr_id, name.as_str_or_empty(), &mut diags);
                },

                HirExpr::Match {
                    scrutinee,
                    arms,
                    source,
                    span,
                } => {
                    // `&mutating v` patterns need a MUTABLE scrutinee place
                    // (E495's predicate family) — writes through the binding
                    // must land in real storage, not a match-scoped temp.
                    if cx.hir.arms_borrow_mode(arms) == Some(true)
                        && !for_item_is_mut_ref(cx, *scrutinee, *source)
                        && !matches!(classify_mutability(cx, *scrutinee), MutClass::Mutable)
                    {
                        diags.push(AnalyzeDiagnostic {
                            descriptor_id: descriptor("E210").id,
                            severity: descriptor("E210").default_severity,
                            message: "`&mutating` pattern bindings need a mutable scrutinee place"
                                .to_string(),
                            labels: vec![DiagLabel {
                                span: span.clone(),
                                message: "scrutinee is not a mutable place".into(),
                                is_primary: true,
                            }],
                            notes: vec![
                                "match on a `var`, a `&mutating` reach, or a mutable element place"
                                    .to_string(),
                            ],
                        });
                    }
                },
                _ => {},
            }
        }

        diags
    }
}

/// A `for` over `&mutating T` items (`mutableRefs()`): the loop's
/// `iter.next()` scrutinee is a temp, but each item is a ref into real
/// storage, so `&mutating` binders inside the item pattern write through it.
fn for_item_is_mut_ref(cx: &BodyContext<'_>, scrutinee: HirExprId, source: MatchSource) -> bool {
    if source != MatchSource::ForLoop {
        return false;
    }
    let Some(ResolvedTy::Named { args, .. }) = cx.typed.expr_types.get(&scrutinee) else {
        return false;
    };
    matches!(args.first(), Some(ResolvedTy::Ref { mutating: true, .. }))
}

/// Borrow-initializer legality (`let r = &expr;`, stage 1.5 item 2): a
/// borrow needs a PLACE (E499 otherwise); a `&mutating` borrow needs a
/// MUTABLE place (E210 otherwise). Mutability is `classify_mutability` —
/// the same predicate every access-mode check uses.
fn check_borrow_init(
    cx: &BodyContext<'_>,
    inner: HirExprId,
    mutating: bool,
    span: &kestrel_span::Span,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let push = |diags: &mut Vec<AnalyzeDiagnostic>, code: &str, message: String, note: String| {
        let d = descriptor(code);
        diags.push(AnalyzeDiagnostic {
            descriptor_id: d.id,
            severity: d.default_severity,
            message,
            labels: vec![DiagLabel {
                span: span.clone(),
                message: "borrow initializer".into(),
                is_primary: true,
            }],
            notes: vec![note],
        });
    };

    // A get/set-only member has no mutable place to lend — the writeback
    // temp the lowering would borrow strands every later store made
    // through the binding.
    if mutating
        && let Some(&member) = cx.typed.resolutions.get(&inner)
        && matches!(
            cx.query.get::<NodeKind>(member),
            Some(NodeKind::Subscript | NodeKind::Field)
        )
        && util::accessor_place_mut_base(cx, inner).is_some()
        && cx
            .query
            .query(kestrel_hir_lower::PlaceAccessors { entity: member })
            .is_none_or(|info| info.mutating_ref_accessor.is_none())
    {
        if kestrel_type_infer::captures::is_observed_field(cx.query, member) {
            let name = util::entity_name(cx.query, member);
            push(
                diags,
                "E210",
                format!("cannot take a `&mutating` borrow of observed property '{name}'"),
                "its `willSet` / `didSet` run on every write, and writes through a borrow \
                 would skip them; assign to it or call a `mutating` method on it instead"
                    .to_string(),
            );
            return;
        }
        push(
            diags,
            "E210",
            "cannot take a `&mutating` borrow of a get/set member".to_string(),
            "writes through this member go get→set; a borrowable place needs a \
             `mutating ref` accessor"
                .to_string(),
        );
        return;
    }

    // A global read is a copy, whether the global is a `let` or a `var`.
    let class = match &cx.hir.exprs[inner] {
        HirExpr::Def(..) => MutClass::Temporary,
        _ => classify_mutability(cx, inner),
    };
    match class {
        MutClass::Temporary | MutClass::ReadOnlySubscript => push(
            diags,
            "E499",
            "cannot borrow a temporary value".to_string(),
            "a borrow names an existing place; bind the value first (`let x = ...;`) \
             and borrow that"
                .to_string(),
        ),
        MutClass::SharedRef | MutClass::PointedAt if mutating => push(
            diags,
            "E210",
            "cannot take a `&mutating` borrow through a shared reference".to_string(),
            "the place is reached through `&T`, which permits reads only".to_string(),
        ),
        MutClass::ImmutableLocal(name) if mutating => push(
            diags,
            "E210",
            format!("cannot take a `&mutating` borrow of immutable variable '{name}'"),
            "declare the variable with `var`, or take a shared `&` borrow".to_string(),
        ),
        MutClass::ImmutableField(name) if mutating => push(
            diags,
            "E210",
            format!("cannot take a `&mutating` borrow of immutable field '{name}'"),
            "the field is declared with `let`".to_string(),
        ),
        _ => {},
    }
}

/// Check each operand `expr_id` uses mutably (`kestrel_type_infer::mutating_use`,
/// the same fact closure capture planning reads) is a place it may mutate.
/// `member` names a `modifying` member for its message.
fn check_mutating_operands(
    cx: &BodyContext<'_>,
    expr_id: HirExprId,
    member: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    use kestrel_type_infer::mutating_use::{MutatingOperand, mutating_operands};
    for (op, how) in mutating_operands(cx.query, cx.typed, cx.hir, cx.root, expr_id) {
        match how {
            MutatingOperand::Receiver => check_mutating_receiver(cx, op, diags),
            MutatingOperand::Arg => check_mutating_arg(cx, op, diags),
            MutatingOperand::ModifyingBase => check_modifying_read(cx, op, member, diags),
        }
    }
}

/// Is `expr` a direct reference to one of the function's own parameters?
fn is_function_param(cx: &BodyContext<'_>, expr: HirExprId) -> bool {
    matches!(&cx.hir.exprs[expr], HirExpr::Local(local, _) if cx.hir.params.contains(local))
}

/// Calling a `mutating`-KIND closure is an EXCLUSIVE use of whatever holds it.
///
/// docs/design/closures.md, "`mutating`: write-back": "Calling one is an
/// exclusive use — it must be held in a `var` (or `mutating` parameter)".
/// Plan D8 deliberately routes this through the EXISTING mutability band
/// rather than the kind machinery (E624 is the passing table, E625 the
/// signature-level kind/convention pairing): the callee binding sits in a
/// mutating position, so the ordinary classification decides — `let`-held is
/// E203, an immutable field E204, a shared `&` reach E207.
///
/// What still passes: an inline literal (a temporary the caller owns for the
/// duration of the call), a `var` binding, and a `mutating`/MutBorrow
/// parameter. This is about CALLING, never about PASSING — passing a
/// closure-typed argument to a `mutating` parameter has its own exemption
/// (`arg_is_closure_value`).
fn check_mutating_kind_call(
    cx: &BodyContext<'_>,
    callee: HirExprId,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    if !matches!(
        cx.typed.expr_types.get(&callee),
        Some(ResolvedTy::Function {
            kind: kestrel_ast::FnTypeKind::Mutating,
            ..
        })
    ) {
        return;
    }
    let span = util::expr_span(cx.hir, callee);
    let note = "a `mutating` closure writes back through its captures, so calling it needs \
                exclusive access — hold it in a `var`, or take it as a `mutating` parameter";
    match classify_mutability(cx, callee) {
        // Owned temporary (an inline literal) or a mutable place: exclusive.
        MutClass::Mutable | MutClass::Temporary | MutClass::ReadOnlySubscript => {},
        MutClass::SharedRef | MutClass::PointedAt => {
            diags.push(shared_ref_diag(
                span,
                "cannot call a `mutating` closure through a shared reference",
            ));
        },
        // A plain (borrowing) parameter of `mutating` closure type already
        // gets E625 at the signature, which names the fix; an E203 per call
        // would repeat it and wrongly say the closure is bound with `let`.
        MutClass::ImmutableLocal(_) if is_function_param(cx, callee) => {},
        MutClass::ImmutableLocal(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E203").id,
                severity: descriptor("E203").default_severity,
                message: format!("cannot call `mutating` closure '{name}': it is bound with 'let'"),
                labels: vec![DiagLabel {
                    span,
                    message: "calling this needs exclusive access".into(),
                    is_primary: true,
                }],
                notes: vec![note.into()],
            });
        },
        MutClass::ImmutableField(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E204").id,
                severity: descriptor("E204").default_severity,
                message: format!("cannot call `mutating` closure in immutable field '{name}'"),
                labels: vec![DiagLabel {
                    span,
                    message: "calling this needs exclusive access".into(),
                    is_primary: true,
                }],
                notes: vec![note.into()],
            });
        },
    }
}

/// Check that a receiver passed to a `mutating self` method is acceptable.
/// Temporaries (call results, literals, etc.) are owned mutable places and
/// pass; only named immutable bindings/fields are rejected.
fn check_mutating_receiver(
    cx: &BodyContext<'_>,
    recv_id: HirExprId,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    // A failable member is reported once, by the assignment analyzer (E214)
    // for compound assignment; a mutating method on one mutates the
    // optional temporary its read produced.
    if util::failable_member(cx, recv_id).is_some() {
        return;
    }
    let span = util::expr_span(cx.hir, recv_id);
    match classify_mutability(cx, recv_id) {
        MutClass::Mutable | MutClass::Temporary | MutClass::ReadOnlySubscript => {}, // ok — owned or mutable place
        MutClass::SharedRef | MutClass::PointedAt => {
            diags.push(shared_ref_diag(
                span,
                "cannot call a 'mutating' method through a shared reference",
            ));
        },
        MutClass::ImmutableLocal(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E203").id,
                severity: descriptor("E203").default_severity,
                message: format!(
                    "cannot pass immutable binding '{}' to 'mutating' parameter",
                    name
                ),
                labels: vec![DiagLabel {
                    span,
                    message: "cannot pass to 'mutating' parameter".into(),
                    is_primary: true,
                }],
                notes: vec![],
            });
        },
        MutClass::ImmutableField(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E204").id,
                severity: descriptor("E204").default_severity,
                message: format!(
                    "cannot pass immutable field '{}' to 'mutating' parameter",
                    name
                ),
                labels: vec![DiagLabel {
                    span,
                    message: "cannot pass to 'mutating' parameter".into(),
                    is_primary: true,
                }],
                notes: vec![],
            });
        },
    }
}

/// A read of a member whose read provider is `modifying get` /
/// `modifying ref` ([`MutatingRead`]) mutates its receiver, so the receiver
/// must be a mutable place — the same rule as a `mutating` method call
/// (temporaries are fine: the caller owns them).
fn check_modifying_read(
    cx: &BodyContext<'_>,
    base: HirExprId,
    member_name: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let span = util::expr_span(cx.hir, base);
    let (code, what) = match classify_mutability(cx, base) {
        MutClass::Mutable | MutClass::Temporary | MutClass::ReadOnlySubscript => return,
        MutClass::SharedRef | MutClass::PointedAt => ("E207", "a shared reference".to_string()),
        MutClass::ImmutableLocal(name) => ("E203", format!("immutable binding '{name}'")),
        MutClass::ImmutableField(name) => ("E204", format!("immutable field '{name}'")),
    };
    let d = descriptor(code);
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!("cannot read 'modifying' member '{member_name}' through {what}"),
        labels: vec![DiagLabel {
            span,
            message: "reading this member mutates its receiver".into(),
            is_primary: true,
        }],
        notes: vec![
            "the member's read accessor is `modifying`; read it through a `var` or a \
             `mutating` receiver"
                .into(),
        ],
    });
}

/// Check that an argument to a `mutating` parameter is a mutable lvalue.
fn check_mutating_arg(cx: &BodyContext<'_>, arg_id: HirExprId, diags: &mut Vec<AnalyzeDiagnostic>) {
    let span = util::expr_span(cx.hir, arg_id);
    match classify_mutability(cx, arg_id) {
        MutClass::Mutable => {}, // ok
        MutClass::SharedRef | MutClass::PointedAt => {
            diags.push(shared_ref_diag(
                span,
                "cannot pass a shared reference to a 'mutating' parameter",
            ));
        },
        MutClass::ImmutableLocal(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E203").id,
                severity: descriptor("E203").default_severity,
                message: format!(
                    "cannot pass immutable binding '{}' to 'mutating' parameter",
                    name
                ),
                labels: vec![DiagLabel {
                    span,
                    message: "cannot pass to 'mutating' parameter".into(),
                    is_primary: true,
                }],
                notes: vec![],
            });
        },
        MutClass::ImmutableField(name) => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E204").id,
                severity: descriptor("E204").default_severity,
                message: format!(
                    "cannot pass immutable field '{}' to 'mutating' parameter",
                    name
                ),
                labels: vec![DiagLabel {
                    span,
                    message: "cannot pass to 'mutating' parameter".into(),
                    is_primary: true,
                }],
                notes: vec![],
            });
        },
        MutClass::Temporary | MutClass::ReadOnlySubscript => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: descriptor("E205").id,
                severity: descriptor("E205").default_severity,
                message: "cannot pass temporary value to 'mutating' parameter".into(),
                labels: vec![DiagLabel {
                    span,
                    message: "temporary values cannot be mutated".into(),
                    is_primary: true,
                }],
                notes: vec![],
            });
        },
    }
}

/// E207: mutating use through a shared `&T` — the const-cast guard.
fn shared_ref_diag(span: kestrel_span::Span, message: &str) -> AnalyzeDiagnostic {
    AnalyzeDiagnostic {
        descriptor_id: descriptor("E207").id,
        severity: descriptor("E207").default_severity,
        message: message.into(),
        labels: vec![DiagLabel {
            span,
            message: "this is a shared `&` reference".into(),
            is_primary: true,
        }],
        notes: vec![
            "mutation needs `&mutating` — use the mutable accessor (e.g. `mutableAt`, \
             `mutatingValue`) on a mutable base"
                .into(),
        ],
    }
}

/// Classify an expression's mutability for access mode checking.
fn classify_mutability(cx: &BodyContext<'_>, expr_id: HirExprId) -> MutClass {
    // Stage-1.5 accessor places FIRST: a member with a `mutating ref`
    // accessor is a place PROJECTION — classify the base (`x(i) += 1`
    // requires `x` mutable). Must precede the ref_place consult below:
    // a ref-provider member's READ types `&T`, which would wrongly
    // classify the projection as SharedRef.
    if let Some(base) = util::accessor_place_mut_base(cx, expr_id) {
        let class = classify_mutability(cx, base);
        // A pointer-derived `ref` (`tmp.offset(by: i).value` on a
        // `Pointer`) lends storage the receiver only points at, so a
        // temporary receiver doesn't make the place a temporary.
        if matches!(class, MutClass::Temporary | MutClass::ReadOnlySubscript)
            && pointer_derived_read(cx, expr_id)
        {
            return MutClass::PointedAt;
        }
        return class;
    }
    // A field-subscript (`self.items(at: i)`: a subscript on a stored field,
    // method-call shaped) with a write provider is a projection of the
    // field: mutable iff the field is `var` and its base is mutable. Without
    // this arm its `&T` read type classified it SharedRef, so
    // `&mutating self.items(at: i)` in a `mutating` method was E210.
    // Through a stored REF field (`self.base(i)`, `base: &mutating T`) the
    // place is the referent's: the ref kind decides, not the field's
    // `let`/`var` — but a `&mutating` one still needs a mutable base.
    match util::field_subscript_ref(cx, expr_id) {
        Some(true) => return mutating_ref_class(cx, expr_id),
        Some(false) => return MutClass::SharedRef,
        None => {},
    }
    if let HirExpr::MethodCall { receiver, .. } = &cx.hir.exprs[expr_id]
        && let Some(&field) = cx.typed.field_subscripts.get(&expr_id)
        && util::member_has_write_provider(cx, expr_id)
    {
        if !cx.query.has::<Settable>(field) {
            let name = cx
                .query
                .get::<kestrel_ast_builder::Name>(field)
                .map(|n| n.0.clone())
                .unwrap_or_default();
            return MutClass::ImmutableField(name);
        }
        return classify_mutability(cx, *receiver);
    }
    // Stage-1 refs next, before the syntactic walk: a `&mutating T` call
    // result is a mutable place (it would fall to Temporary below and
    // wrongly trip E205), and a shared `&T` must not fall to Temporary —
    // the receiver check ACCEPTS temporaries, so without this consult a
    // mutating method on a shared ref would silently pass (const-cast hole).
    match util::ref_place(cx, expr_id) {
        Some(true) => return mutating_ref_class(cx, expr_id),
        Some(false) => return MutClass::SharedRef,
        None => {},
    }
    match &cx.hir.exprs[expr_id] {
        // Local variable reference — check if binding is mutable
        HirExpr::Local(local_id, _) => {
            let local = &cx.hir.locals[*local_id];
            // A closure param with an inferred `MutBorrow` convention (#106) is
            // a mutable place even without a `mutating` annotation, so calling a
            // mutating method / passing it to a mutating param is allowed.
            if local.is_mut || util::is_mut_borrow_param(cx, *local_id) {
                MutClass::Mutable
            } else {
                MutClass::ImmutableLocal(local.name.clone())
            }
        },
        // Field access — walk the chain checking field settability and base mutability
        HirExpr::Field { base, name, .. } => {
            // Check if the field entity itself is immutable (let field)
            if let Some(&field_entity) = cx.typed.resolutions.get(&expr_id)
                && !cx.query.has::<Settable>(field_entity)
            {
                return MutClass::ImmutableField(name.as_str_or_empty().to_string());
            }
            // Field is settable — check the base
            classify_mutability(cx, *base)
        },
        // Tuple index — like field access, check the base
        HirExpr::TupleIndex { base, .. } => classify_mutability(cx, *base),
        // A module-level `let`, or a `let` static named bare. A `var` one stays
        // a temporary here: a `mutating` use writes it back.
        HirExpr::Def(entity, _, _)
            if cx.query.get::<NodeKind>(*entity) == Some(&NodeKind::Field)
                && !cx.query.has::<Settable>(*entity) =>
        {
            MutClass::ImmutableField(util::entity_name(cx.query, *entity))
        },
        HirExpr::Call { .. } | HirExpr::MethodCall { .. }
            if reads_read_only_subscript(cx, expr_id) =>
        {
            MutClass::ReadOnlySubscript
        },
        // Everything else is a temporary (call results, literals, if-exprs, etc.)
        _ => MutClass::Temporary,
    }
}

/// Is `expr_id` a read of a subscript that can't be assigned to?
fn reads_read_only_subscript(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    cx.typed.resolutions.get(&expr_id).is_some_and(|&member| {
        cx.query.get::<NodeKind>(member) == Some(&NodeKind::Subscript)
            && !cx.query.has::<Settable>(member)
    })
}

/// Does member expression `expr_id` read through a `ref` accessor whose
/// result is pointer-derived (`kestrel_type_infer::RetRefPointerDerived`)?
fn pointer_derived_read(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    let Some(&member) = cx.typed.resolutions.get(&expr_id) else {
        return false;
    };
    cx.query
        .query(kestrel_hir_lower::PlaceAccessors { entity: member })
        .and_then(|info| info.ref_accessor)
        .is_some_and(|entity| {
            cx.query.query(kestrel_type_infer::RetRefPointerDerived {
                entity,
                root: cx.root,
            })
        })
}

/// A `&mutating` place is mutable, unless it is reached through a stored
/// ref field (`v.p`, `self.base(i)`): no interior mutability, so the field's
/// base must be mutable (see `util::stored_ref_field_base`). A temporary
/// holder is owned, so writing through it is fine.
fn mutating_ref_class(cx: &BodyContext<'_>, expr_id: HirExprId) -> MutClass {
    let Some(base) = util::stored_ref_field_base(cx, expr_id) else {
        return MutClass::Mutable;
    };
    match classify_mutability(cx, base) {
        MutClass::Temporary | MutClass::ReadOnlySubscript => MutClass::Mutable,
        class => class,
    }
}
