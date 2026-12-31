//! # Initializer Verification Analyzer
//!
//! Verifies that initializers correctly initialize all stored fields, or
//! `self` itself when it has none (an enum, a protocol extension's `Self`),
//! wherever they are declared: in the type or in an extension.
//! The `InitFlow` query follows which fields are assigned on which paths; this
//! reports what it found:
//! - All non-computed fields must be assigned before the initializer returns
//! - `let` fields cannot be assigned more than once
//! - Fields cannot be read before they are assigned
//! - `self` cannot be used as a whole (read, or a member called on it) before
//!   full initialization
//!
//! Only runs on entities with `NodeKind::Initializer`.
//!
//! ## Diagnostics
//!
//! ### E005 — `uninitialized_fields` (Error, Correctness)
//!
//! **Message:** "initializer does not initialize all fields: {field_list}", or
//! "initializer does not give 'self' a value" when `self` has no fields
//!
//! **Labels:**
//! - Primary: the closing `}` of the initializer body
//!   - Span source: `util::body_close_brace_span` on the initializer entity
//!     (falls back to `util::entity_span` for bodyless inits)
//!   - Message: "in this initializer"
//!
//! **Notes:** (none)
//!
//! ### E006 — `let_field_assigned_twice` (Error, Correctness)
//!
//! **Message:** "cannot assign to 'let' field '{name}' more than once"
//!
//! **Labels:**
//! - Primary: the second assignment to the let field
//!   - Span source: `util::expr_span` on the assignment target `HirExprId`
//!   - Message: "second assignment here"
//!
//! **Notes:** (none)
//!
//! ### E007 — `field_read_before_assigned` (Error, Correctness)
//!
//! **Message:** "cannot read field '{name}' before it is initialized"
//!
//! **Labels:**
//! - Primary: the field access expression
//!   - Span source: `util::expr_span` on the field read `HirExprId`
//!   - Message: "field read here"
//!
//! **Notes:** (none)
//!
//! ### E008 — `self_used_before_initialized` (Error, Correctness)
//!
//! **Message:** "cannot use 'self' before all fields are initialized", or
//! "cannot use 'self' before it has a value"
//!
//! **Labels:**
//! - Primary: the expression using self
//!   - Span source: `util::expr_span` on the `HirExprId`
//!   - Message: "self used here"
//!
//! **Notes:** "uninitialized fields: {list}" (none when `self` has no fields)
//!
//! ### E009 — `return_before_fully_initialized` (Error, Correctness)
//!
//! **Message:** "cannot return before all fields are initialized", or "cannot
//! return before 'self' has a value"
//!
//! **Labels:**
//! - Primary: the return expression
//!   - Span source: `util::expr_span` on the return `HirExprId`
//!   - Message: "return here"
//!
//! **Notes:** "uninitialized fields: {list}" (none when `self` has no fields)

use kestrel_ast_builder::{InitEffect, NodeKind, Settable, Valued};
use kestrel_hecs::Entity;
use kestrel_hir::body::*;
use kestrel_span::Span;
use kestrel_type_infer::{AssignKind, EmptySelf, EmptyUse, InitPlace};

use crate::context::BodyContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, BodyCheck, Describe};
use crate::util;

static DESCRIPTORS: &[DiagnosticDescriptor] = &[
    DiagnosticDescriptor {
        id: "E005",
        name: "uninitialized_fields",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E006",
        name: "let_field_assigned_twice",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E007",
        name: "field_read_before_assigned",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E008",
        name: "self_used_before_initialized",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E009",
        name: "return_before_fully_initialized",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
];

pub struct InitializerAnalyzer;

impl Describe for InitializerAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::Initializer
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

impl BodyCheck for InitializerAnalyzer {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic> {
        // Only run on initializers
        let kind = cx.query.get::<NodeKind>(cx.entity);
        if !matches!(kind, Some(NodeKind::Initializer)) {
            return vec![];
        }

        // An assignment whose target failed to lower (an undefined name, E132)
        // may have been meant for any field, so any "not initialized" verdict
        // would be a guess. The lowering error already covers this body.
        let has_unresolved_target = cx.hir.exprs.iter().any(|(_, e)| {
            matches!(e, HirExpr::Assign { target, .. }
                if matches!(cx.hir.exprs[*target], HirExpr::Error { .. }))
        });
        if has_unresolved_target {
            return vec![];
        }

        let flow = util::init_flow(cx);
        let mut diags: Vec<AnalyzeDiagnostic> = flow
            .empty_uses
            .iter()
            .filter_map(|use_| empty_use_diag(cx, use_))
            .collect();

        for (id, expr) in cx.hir.exprs.iter() {
            let HirExpr::Assign { target, .. } = expr else {
                continue;
            };
            if flow.kind(id) != AssignKind::Fill
                && let Some(field) = util::init_self_field(cx, *target)
                && is_undefaulted_let(cx, field)
                // A later assignment to a reference field writes through it.
                && util::ref_place(cx, *target).is_none()
            {
                diags.push(diag(
                    "E006",
                    format!(
                        "cannot assign to 'let' field '{}' more than once",
                        util::entity_name(cx.query, field)
                    ),
                    util::expr_span(cx.hir, *target),
                    "second assignment here",
                    vec![],
                ));
            }
        }

        if let Some(empty) = &flow.empty_at_end {
            let message = match empty {
                EmptySelf::Fields(fields) => {
                    let quoted: Vec<String> = fields
                        .iter()
                        .map(|&f| format!("'{}'", util::entity_name(cx.query, f)))
                        .collect();
                    format!(
                        "initializer does not initialize all fields: {}",
                        quoted.join(", ")
                    )
                },
                EmptySelf::Value => "initializer does not give 'self' a value".into(),
            };
            let span = util::body_close_brace_span(cx.query, cx.entity)
                .unwrap_or_else(|| util::entity_span(cx.query, cx.entity));
            diags.push(diag("E005", message, span, "in this initializer", vec![]));
        }

        diags
    }
}

/// E007 to E009: `use_` needs a field that some path left empty.
fn empty_use_diag(cx: &BodyContext<'_>, use_: &EmptyUse) -> Option<AnalyzeDiagnostic> {
    // What must happen first, and which fields are missing. `this` is how the
    // message refers to `self`.
    let missing = |empty: &EmptySelf, this: &str| match empty {
        EmptySelf::Fields(fields) => {
            let names: Vec<String> = fields
                .iter()
                .map(|&f| util::entity_name(cx.query, f))
                .collect();
            let note = format!("uninitialized fields: {}", names.join(", "));
            ("all fields are initialized".into(), vec![note])
        },
        EmptySelf::Value => (format!("{this} has a value"), vec![]),
    };
    Some(match use_ {
        EmptyUse::Read {
            place: InitPlace::Field(field),
            at,
        } => diag(
            "E007",
            format!(
                "cannot read field '{}' before it is initialized",
                util::entity_name(cx.query, *field)
            ),
            util::expr_span(cx.hir, *at),
            "field read here",
            vec![],
        ),
        // Locals are E004 (`definite_assignment`).
        EmptyUse::Read { .. } => return None,
        EmptyUse::SelfUse { empty, at } => {
            let (done, notes) = missing(empty, "it");
            diag(
                "E008",
                format!("cannot use 'self' before {done}"),
                util::expr_span(cx.hir, *at),
                "self used here",
                notes,
            )
        },
        // `return null` / `throw` abandons `self`, so it may be unfinished.
        EmptyUse::Return { at, .. } if is_failure_return(cx, *at) => return None,
        EmptyUse::Return { empty, at } => {
            let (done, notes) = missing(empty, "'self'");
            diag(
                "E009",
                format!("cannot return before {done}"),
                util::expr_span(cx.hir, *at),
                "return here",
                notes,
            )
        },
    })
}

fn diag(
    id: &str,
    message: String,
    span: Span,
    label: &str,
    notes: Vec<String>,
) -> AnalyzeDiagnostic {
    let d = DESCRIPTORS
        .iter()
        .find(|d| d.id == id)
        .expect("a code this analyzer declares");
    AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message,
        labels: vec![DiagLabel {
            span,
            message: label.into(),
            is_primary: true,
        }],
        notes,
    }
}

/// A `let` field with no default value: an initializer assigns it once. (One
/// with a default may be assigned over it.)
fn is_undefaulted_let(cx: &BodyContext<'_>, field: Entity) -> bool {
    cx.query.get::<Settable>(field).is_none() && cx.query.get::<Valued>(field).is_none()
}

/// Is `ret` a `return null` / `throw` of a failable or throwing initializer?
fn is_failure_return(cx: &BodyContext<'_>, ret: HirExprId) -> bool {
    cx.query.get::<InitEffect>(cx.entity).is_some()
        && matches!(&cx.hir.exprs[ret], HirExpr::Return { value: Some(v), .. }
            if is_init_failure_value(cx, *v))
}

/// Check if a return value represents an init failure path (null literal or .Err(...)).
/// These are allowed to return before all fields are initialized in effectful inits.
fn is_init_failure_value(cx: &BodyContext<'_>, expr_id: HirExprId) -> bool {
    match &cx.hir.exprs[expr_id] {
        HirExpr::Literal {
            value: HirLiteral::Null,
            ..
        } => true,
        // `.Err(…)` / `.None`, by the tag on the case it resolved to.
        HirExpr::ImplicitMember { .. } => {
            let resolved = cx.typed.resolutions.get(&expr_id).copied();
            let is_case = |b| {
                cx.query.query(kestrel_name_res::ResolveBuiltin {
                    builtin: b,
                    root: cx.root,
                }) == resolved
            };
            resolved.is_some()
                && (is_case(kestrel_hir::Builtin::ResultErrCase)
                    || is_case(kestrel_hir::Builtin::OptionalNoneCase))
        },
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::traits::BodyCheck;
    use kestrel_ast_builder::{Name, build_declarations, seed_lang_module};
    use kestrel_hecs::{Entity, World};
    use kestrel_hir_lower::LowerBody;
    use kestrel_type_infer::InferBody;

    /// The four field names used by every test here. Deliberately NOT in
    /// alphabetical order, so declaration order is distinguishable from a
    /// `BTreeSet`'s ordering as well as from a `HashSet`'s.
    const FIELDS: &str = "var width: lang.i64; var height: lang.i64; \
                          var alpha: lang.i64; var depth: lang.i64;";
    const EXPECTED: &str = "width, height, alpha, depth";

    /// Parse `source`, run the initializer analyzer over every `init` in it, and
    /// return the diagnostics.
    fn analyze_inits(source: &str) -> Vec<AnalyzeDiagnostic> {
        let mut world = World::new();
        world.begin_revision();

        let root = world.spawn();
        world.set(root, NodeKind::Module);
        world.set(root, Name(Name::ROOT.to_string()));
        seed_lang_module(&mut world, root);

        let file_entity = world.spawn();
        let tokens: Vec<_> = kestrel_lexer::lex(source, file_entity.index())
            .filter_map(|r| r.ok())
            .collect();
        let token_iter = tokens.iter().map(|t| (t.value.clone(), t.span.clone()));
        let result = kestrel_parser::parse_source_file_from_source(source, token_iter);
        build_declarations(&mut world, file_entity, &result.tree(), root, None);

        let inits: Vec<Entity> = world
            .iter_component::<NodeKind>()
            .filter_map(|(e, k)| (*k == NodeKind::Initializer).then_some(e))
            .collect();
        assert!(!inits.is_empty(), "test source declares no initializer");

        let ctx = world.query_context();
        let mut diags = Vec::new();
        for entity in inits {
            let Some(hir) = ctx.query(LowerBody { entity, root }) else {
                continue;
            };
            let Some(typed) = ctx.query(InferBody { entity, root }) else {
                continue;
            };
            diags.extend(InitializerAnalyzer.check(&BodyContext {
                query: &ctx,
                entity,
                root,
                hir: &hir,
                typed: &typed,
            }));
        }
        diags
    }

    fn only<'a>(diags: &'a [AnalyzeDiagnostic], code: &str) -> &'a AnalyzeDiagnostic {
        let matching: Vec<_> = diags.iter().filter(|d| d.descriptor_id == code).collect();
        assert_eq!(
            matching.len(),
            1,
            "expected exactly one {code}, got {:?}",
            diags
                .iter()
                .map(|d| (d.descriptor_id, &d.message))
                .collect::<Vec<_>>()
        );
        matching[0]
    }

    /// E005's message lists the uninitialized fields in declaration order.
    ///
    /// Covered by a testdata fixture too; kept here because it is the same
    /// field order the two note-path tests below exercise, and this is the
    /// one that fails fastest if that order regresses to a hash order.
    #[test]
    fn e005_message_lists_fields_in_declaration_order() {
        let diags = analyze_inits(&format!(
            "module Test\nstruct Config {{ {FIELDS} init() {{ }} }}"
        ));
        assert_eq!(
            only(&diags, "E005").message,
            "initializer does not initialize all fields: \
             'width', 'height', 'alpha', 'depth'"
        );
    }

    /// E008's *note* lists the uninitialized fields, and the test harness's
    /// diagnostic matcher does not compare notes at all — it pairs annotations
    /// by `(line, message-substring)` only. So this path can only be pinned
    /// here, not by a `.ks` fixture.
    #[test]
    fn e008_note_lists_uninitialized_fields_in_declaration_order() {
        let diags = analyze_inits(&format!(
            "module Test\nstruct Config {{ {FIELDS} \
             func helper() -> () {{ }} \
             init() {{ self.helper(); {} }} }}",
            "self.width = 0; self.height = 0; self.alpha = 0; self.depth = 0;"
        ));
        let e008 = only(&diags, "E008");
        assert_eq!(
            e008.notes,
            vec![format!("uninitialized fields: {EXPECTED}")],
            "E008's note must list fields in declaration order"
        );
    }

    /// Same for E009's note. See the comment on the E008 test for why this
    /// isn't a testdata fixture.
    #[test]
    fn e009_note_lists_uninitialized_fields_in_declaration_order() {
        let diags = analyze_inits(&format!(
            "module Test\nstruct Config {{ {FIELDS} init() {{ return; }} }}"
        ));
        let e009 = only(&diags, "E009");
        assert_eq!(
            e009.notes,
            vec![format!("uninitialized fields: {EXPECTED}")],
            "E009's note must list fields in declaration order"
        );
    }

    /// Repeated in-process runs produce identical text. A `HashSet` of fields
    /// made it false 16 times out of 25 (the F43c measurement).
    #[test]
    fn field_ordering_is_stable_across_repeated_analyses() {
        let source = format!("module Test\nstruct Config {{ {FIELDS} init() {{ }} }}");
        let first = only(&analyze_inits(&source), "E005").message.clone();
        for _ in 0..50 {
            assert_eq!(
                only(&analyze_inits(&source), "E005").message,
                first,
                "E005 field order varies between runs"
            );
        }
    }
}
