use std::sync::Arc;

use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::decl_types::{CheckDeclTypes, DeclTypeErrors};
use kestrel_type_infer::error::InferError;
use kestrel_type_infer::result::TypedBody;

use crate::diagnostic::{ResolvedInferError, ThrowDiagnostic};

/// Run type inference and accumulate errors as diagnostics.
///
/// Wraps `InferBody` — calls it, then converts any `InferError`s in the
/// result into codespan diagnostics via `ToDiagnostic` and accumulates
/// them. This way inference errors show up in
/// `world.accumulated::<Diagnostic>()` alongside lex/parse diagnostics.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct InferWithDiagnostics {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for InferWithDiagnostics {
    // Mirrors InferBody's Arc-wrapped output — this wrapper re-shares the
    // same allocation rather than re-wrapping.
    type Output = Option<Arc<TypedBody>>;

    fn execute(&self, ctx: &QueryContext<'_>) -> Self::Output {
        let typed = ctx.query(InferBody {
            entity: self.entity,
            root: self.root,
        })?;

        throw_infer_errors(ctx, &typed.errors, &typed.error_details);
        Some(typed)
    }
}

/// Convert inference errors to rich diagnostics and accumulate. Skips
/// `FromHir` errors: they duplicate diagnostics already emitted during HIR
/// lowering (e.g., unresolved names, empty type arg lists).
fn throw_infer_errors(ctx: &QueryContext<'_>, errors: &[InferError], details: &[String]) {
    for (i, error) in errors.iter().enumerate() {
        if matches!(error, InferError::FromHir { .. }) {
            continue;
        }
        let detail = details.get(i).map_or("", |s| s.as_str());
        ctx.throw(ResolvedInferError { error, detail });
    }
}

/// [`InferWithDiagnostics`] for a declaration with no body: checks the types
/// it writes and accumulates the errors.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct CheckDeclTypesWithDiagnostics {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for CheckDeclTypesWithDiagnostics {
    type Output = Arc<DeclTypeErrors>;

    fn execute(&self, ctx: &QueryContext<'_>) -> Self::Output {
        let checked = ctx.query(CheckDeclTypes {
            entity: self.entity,
            root: self.root,
        });
        throw_infer_errors(ctx, &checked.errors, &checked.details);
        checked
    }
}
