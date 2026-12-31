//! # Definite Assignment Analyzer
//!
//! Checks that every local declared without a value is assigned before use, on
//! every path. The `InitFlow` query follows the paths; this only reports.
//!
//! ## Diagnostics
//!
//! ### E004 — `uninitialized_variable_access` (Error, Correctness)
//!
//! **Message:** "access to uninitialized variable '{name}'"
//!
//! **Labels:**
//! - Primary: the expression referencing the uninitialized local
//!   - Span source: `util::expr_span` on the `HirExprId` containing
//!     `HirExpr::Local` (or on the target of an assignment to it in a closure)
//!   - Message: "variable not initialized"
//!
//! **Notes:** (none)

use crate::context::BodyContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, BodyCheck, Describe};
use crate::util;
use kestrel_type_infer::{EmptyUse, InitPlace};

static DESCRIPTORS: &[DiagnosticDescriptor] = &[DiagnosticDescriptor {
    id: "E004",
    name: "uninitialized_variable_access",
    default_severity: Severity::Error,
    category: Category::Correctness,
}];

pub struct DefiniteAssignmentAnalyzer;

impl Describe for DefiniteAssignmentAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::DefiniteAssignment
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

impl BodyCheck for DefiniteAssignmentAnalyzer {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic> {
        util::init_flow(cx)
            .empty_uses
            .iter()
            .filter_map(|use_| match use_ {
                EmptyUse::Read {
                    place: InitPlace::Local(local),
                    at,
                } => Some(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[0].id,
                    severity: DESCRIPTORS[0].default_severity,
                    message: format!(
                        "access to uninitialized variable '{}'",
                        cx.hir.locals[*local].name
                    ),
                    labels: vec![DiagLabel {
                        span: util::expr_span(cx.hir, *at),
                        message: "variable not initialized".into(),
                        is_primary: true,
                    }],
                    notes: vec![],
                }),
                _ => None,
            })
            .collect()
    }
}
