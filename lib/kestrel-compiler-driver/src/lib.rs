//! kestrel-compiler-driver: "run everything" orchestration on top of `kestrel-compiler`.
//!
//! `Compiler` exposes per-entity queries and low-level building blocks.
//! `CompilerDriver` wraps a borrowed `Compiler` and provides the full-world
//! scans (`infer_all`, `analyze_all`) plus terminal diagnostic emission. These
//! are the bits that are convenient for CLIs and test harnesses but that a
//! library embedder (LSP, IDE) wouldn't want imposed on it.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;
use std::panic::AssertUnwindSafe;

use kestrel_ast_builder::{DerivedFile, FileId, Name, NodeKind, Valued};
use kestrel_compiler::components::SourceText;
use kestrel_compiler::diagnostic::{SourceOrder, WorldFiles, source_order};
use kestrel_compiler::{CheckDeclTypesWithDiagnostics, Compiler, InferWithDiagnostics};
use kestrel_hecs::Entity;
use kestrel_ide::fixes::{Problem, fixes};
use kestrel_type_infer::error::InferError;

/// Driver for running whole-program compilation phases on a borrowed `Compiler`.
///
/// # The two halves of "the diagnostics of this compilation"
///
/// Every phase except analysis deposits into the hECS accumulator, which
/// `Compiler::diagnostics()` reads. Analyzers instead *return* a
/// `Vec<AnalyzeDiagnostic>` on their `AnalyzeSummary`. That second home is why
/// `kestrel dump` printed nothing and exited 0 for a file whose only error was
/// an analyzer code (F17): the caller has to remember both, and one caller
/// didn't.
///
/// The driver now remembers for them. `analyze_all` records its summary, and
/// `emit_diagnostics` / `has_errors` read **both** halves, so no consumer can
/// see only one. Emission is also idempotent: repeated calls print only what
/// has not been printed yet (`build` emits once before codegen and again
/// after).
pub struct CompilerDriver<'a> {
    compiler: &'a Compiler,
    /// The analyzer half, recorded by `analyze_all`. `None` until analysis runs
    /// — an un-analyzed compilation legitimately has no analyzer diagnostics.
    analyze: std::cell::RefCell<Option<AnalyzeSummary>>,
    /// Accumulator diagnostics `emit_diagnostics` has already printed, by
    /// their source-order key. A key, not a count: the accumulator's order is
    /// not append-only, so a count prefix could reprint one diagnostic and
    /// skip another.
    emitted_accumulated: std::cell::RefCell<HashSet<SourceOrder>>,
    /// Whether the analyzer half has already been printed.
    emitted_analyze: std::cell::Cell<bool>,
}

impl<'a> CompilerDriver<'a> {
    pub fn new(compiler: &'a Compiler) -> Self {
        Self {
            compiler,
            analyze: std::cell::RefCell::new(None),
            emitted_accumulated: std::cell::RefCell::default(),
            emitted_analyze: std::cell::Cell::new(false),
        }
    }

    /// Run type inference on every entity with a body (a `Valued` component),
    /// and check the types every other declaration writes.
    ///
    /// Each body is queried through `InferWithDiagnostics`, so per-body
    /// results are memoized by the query cache. The outer scan is not
    /// incremental — it visits every body entity every call.
    ///
    /// Panics in the solver are caught per-body and recorded in the
    /// summary so one bad body doesn't abort the whole run.
    pub fn infer_all(&self) -> InferSummary {
        let world = self.compiler.world();
        let root = self.compiler.root();

        let entities: Vec<Entity> = world.iter_component::<Valued>().map(|(e, _)| e).collect();

        let ctx = world.query_context();
        let mut summary = InferSummary::default();

        for entity in entities {
            summary.total += 1;
            let entity_path = entity_path(self.compiler, entity);

            match std::panic::catch_unwind(AssertUnwindSafe(|| {
                ctx.query(InferWithDiagnostics { entity, root })
            })) {
                Ok(Some(typed)) => {
                    summary.success += 1;
                    summary.errors += typed.errors.len();

                    for (i, err) in typed.errors.iter().enumerate() {
                        let variant = error_variant_name(err);
                        *summary.error_breakdown.entry(variant).or_insert(0) += 1;
                        if let InferError::NoMember { name, .. } = err {
                            *summary.no_member_breakdown.entry(name.clone()).or_insert(0) += 1;
                        }
                        if let InferError::DoesNotConform { protocol, .. } = err {
                            let proto_name = ctx
                                .get::<Name>(*protocol)
                                .map(|n| n.0.clone())
                                .unwrap_or_else(|| format!("{:?}", protocol));
                            *summary
                                .does_not_conform_breakdown
                                .entry(proto_name)
                                .or_insert(0) += 1;
                        }
                        if let InferError::TypeMismatch { .. } = err
                            && let Some(detail) = typed.error_details.get(i)
                        {
                            *summary
                                .type_mismatch_breakdown
                                .entry(detail.clone())
                                .or_insert(0) += 1;
                        }
                    }

                    if summary.error_samples.len() < 50 {
                        for err in &typed.errors {
                            if summary.error_samples.len() >= 50 {
                                break;
                            }
                            summary.error_samples.push(ErrorSample {
                                entity_path: entity_path.clone(),
                                error: format_error(err),
                            });
                        }
                    }

                    if !typed.errors.is_empty() {
                        let mut details = Vec::new();
                        if typed.errors.len() >= 15 {
                            for (i, err) in typed.errors.iter().enumerate() {
                                let span_info = format!("{}", err.span().start);
                                let detail = typed
                                    .error_details
                                    .get(i)
                                    .cloned()
                                    .unwrap_or_else(|| format_error(err));
                                details.push(format!("@{} {}", span_info, detail));
                            }
                        }
                        summary
                            .body_error_counts
                            .push((entity_path, typed.errors.len(), details));
                    }
                },
                Ok(None) => summary.skipped += 1,
                Err(panic) => {
                    summary.panics += 1;
                    let msg = panic
                        .downcast_ref::<String>()
                        .map(|s| s.as_str())
                        .or_else(|| panic.downcast_ref::<&str>().copied())
                        .unwrap_or("unknown panic");
                    summary
                        .panic_details
                        .push(format!("{}: {}", entity_path, msg));
                },
            }
        }

        // Declarations without a body form types too (fields, enum cases,
        // aliases, requirements, conformances).
        for (entity, _) in world.iter_component::<NodeKind>() {
            summary.errors += ctx
                .query(CheckDeclTypesWithDiagnostics { entity, root })
                .errors
                .len();
        }

        summary
    }

    /// Run all registered analyzers on every body and declaration entity.
    ///
    /// Fires `analyze_bodies`, `analyze_decls`, and `analyze_compilation` in
    /// sequence. Results are memoized per `(analyzer, entity)` in the query
    /// cache. `is_executable` reports whether this compilation is producing a
    /// binary; it gates the entry-point requirement (E618). Pass `true` for
    /// `kestrel build` / execution tests, `false` for libraries, `kestrel
    /// check`, the LSP, and diagnostics tests.
    pub fn analyze_all(&self, is_executable: bool) -> AnalyzeSummary {
        let world = self.compiler.world();
        let root = self.compiler.root();

        let body_entities: Vec<Entity> = world.iter_component::<Valued>().map(|(e, _)| e).collect();
        let decl_entities: Vec<Entity> =
            world.iter_component::<NodeKind>().map(|(e, _)| e).collect();

        let ctx = world.query_context();
        let mut diags = kestrel_analyze::analyze_bodies(&ctx, root, &body_entities);
        diags.extend(kestrel_analyze::analyze_decls(&ctx, root, &decl_entities));
        diags.extend(kestrel_analyze::analyze_compilation(
            &ctx,
            root,
            is_executable,
        ));
        // Diagnostics inside `@derive`-generated code move to the attribute.
        let derived = kestrel_compiler::diagnostic::DerivedSources::new(world, root);
        let diags: Vec<_> = diags
            .into_iter()
            .filter_map(|d| derived.remap_analyze(d))
            .collect();

        let mut summary = AnalyzeSummary::default();
        for d in &diags {
            match d.severity {
                kestrel_analyze::Severity::Error => summary.errors += 1,
                kestrel_analyze::Severity::Warning => summary.warnings += 1,
                kestrel_analyze::Severity::Info => summary.info += 1,
            }
            *summary.by_check.entry(d.descriptor_id).or_insert(0) += 1;
        }
        summary.diagnostics = diags;
        // Record the analyzer half so `emit_diagnostics` / `has_errors` see it
        // without every caller having to thread the summary back in (F17).
        *self.analyze.borrow_mut() = Some(summary.clone());
        self.emitted_analyze.set(false);
        summary
    }

    /// Check part of the program: inference and analysis for the declarations
    /// of the files `in_scope` accepts, then the whole-compilation analyzers.
    ///
    /// For an editor, which wants a few files' diagnostics now and can do
    /// without the std's. `stop` is polled between declarations; once it says
    /// so the check returns `None`. Running it again picks up where it left
    /// off, because every finished declaration is in the query cache.
    ///
    /// Returns the analyzer half, limited to the files in scope. The
    /// accumulated half is in [`Compiler::diagnostics`] as always, but is only
    /// up to date for files in scope.
    pub fn check_files(
        &self,
        in_scope: impl Fn(Entity) -> bool,
        stop: impl Fn() -> bool,
    ) -> Option<Vec<kestrel_analyze::AnalyzeDiagnostic>> {
        let world = self.compiler.world();
        let root = self.compiler.root();
        let ctx = world.query_context();

        // What `@derive` generated is checked with the file that asked for it.
        let files: HashSet<Entity> = self
            .compiler
            .files()
            .values()
            .copied()
            .filter(|&file| in_scope(file))
            .collect();
        let written_in = |file: Entity| world.get::<DerivedFile>(file).map_or(file, |d| d.origin);
        let decls: Vec<Entity> = world
            .iter_component::<FileId>()
            .filter(|(_, file)| files.contains(&written_in(file.0)))
            .map(|(entity, _)| entity)
            .collect();

        for &entity in &decls {
            if stop() {
                return None;
            }
            if world.get::<Valued>(entity).is_some() {
                // One body the solver panics on must not hide the others'
                // diagnostics.
                let infer = || ctx.query(InferWithDiagnostics { entity, root }).is_some();
                let _ = std::panic::catch_unwind(AssertUnwindSafe(infer));
            }
            if world.get::<NodeKind>(entity).is_some() {
                ctx.query(CheckDeclTypesWithDiagnostics { entity, root });
            }
        }

        // A module belongs to no one file, but is checked too (for two
        // declarations of one name, say).
        let modules: BTreeSet<Entity> = decls
            .iter()
            .filter_map(|&entity| world.parent_of(entity))
            .filter(|&parent| world.get::<NodeKind>(parent) == Some(&NodeKind::Module))
            .collect();

        let mut diags = Vec::new();
        for &entity in decls.iter().chain(&modules) {
            if stop() {
                return None;
            }
            if world.get::<Valued>(entity).is_some() {
                diags.extend(kestrel_analyze::analyze_bodies(&ctx, root, &[entity]));
            }
            diags.extend(kestrel_analyze::analyze_decls(&ctx, root, &[entity]));
        }
        diags.extend(kestrel_analyze::analyze_compilation(&ctx, root, false));

        let derived = kestrel_compiler::diagnostic::DerivedSources::new(world, root);
        let files: HashSet<usize> = files.iter().map(|f| f.index()).collect();
        Some(
            diags
                .into_iter()
                .filter_map(|d| derived.remap_analyze(d))
                .filter(|d| d.labels.iter().any(|l| files.contains(&l.span.file_id)))
                .collect(),
        )
    }

    /// Analyzer diagnostics that belong on stderr: errors, plus warnings when
    /// `include_warnings` (`kestrel dump diagnostics` promises every
    /// diagnostic; `build` keeps its output to errors). Info stays in the
    /// summary.
    fn emittable_analyze(
        summary: &AnalyzeSummary,
        include_warnings: bool,
    ) -> Vec<&kestrel_analyze::AnalyzeDiagnostic> {
        use kestrel_analyze::Severity;
        summary
            .diagnostics
            .iter()
            .filter(|d| {
                d.severity == Severity::Error
                    || (include_warnings && d.severity == Severity::Warning)
            })
            .collect()
    }

    /// Emit every diagnostic of this compilation to stderr with source context
    /// — both the accumulator half (lex, parse, infer, MIR) and the analyzer
    /// half recorded by `analyze_all`.
    ///
    /// Idempotent: only diagnostics not already printed by an earlier call are
    /// emitted, so a caller may flush at several points without duplicating.
    pub fn emit_diagnostics(&self) -> Result<(), codespan_reporting::files::Error> {
        self.emit(false)
    }

    /// [`Self::emit_diagnostics`], with analyzer warnings too.
    pub fn emit_diagnostics_with_warnings(&self) -> Result<(), codespan_reporting::files::Error> {
        self.emit(true)
    }

    fn emit(&self, include_warnings: bool) -> Result<(), codespan_reporting::files::Error> {
        let fresh: Vec<_> = {
            let mut emitted = self.emitted_accumulated.borrow_mut();
            self.compiler
                .diagnostics()
                .into_iter()
                .filter(|d| emitted.insert(source_order(d)))
                .collect()
        };

        let analyze = self.analyze.borrow();
        let analyzer_diags = match analyze.as_ref() {
            Some(s) if !self.emitted_analyze.get() => Self::emittable_analyze(s, include_warnings),
            _ => Vec::new(),
        };

        if fresh.is_empty() && analyzer_diags.is_empty() {
            return Ok(());
        }

        let files = WorldFiles::from_world(self.compiler.world(), self.compiler.files());
        let mut to_emit: Vec<codespan_reporting::diagnostic::Diagnostic<usize>> = fresh;
        to_emit.extend(analyzer_diags.iter().map(|d| analyze_to_codespan(d)));
        to_emit.iter_mut().for_each(|d| self.note_fix(d));

        if analyze.is_some() {
            self.emitted_analyze.set(true);
        }
        kestrel_reporting::emit_all(&files, &to_emit)
    }

    /// End a printed diagnostic with the line that would fix it, when there
    /// is one clear fix.
    fn note_fix(&self, diagnostic: &mut codespan_reporting::diagnostic::Diagnostic<usize>) {
        use codespan_reporting::diagnostic::LabelStyle;

        let primary =
            |l: &&codespan_reporting::diagnostic::Label<usize>| l.style == LabelStyle::Primary;
        let (Some(code), Some(label)) = (
            diagnostic.code.clone(),
            diagnostic.labels.iter().find(primary),
        ) else {
            return;
        };
        let mut files = self.compiler.files().values().copied();
        let Some(file) = files.find(|f| f.index() == label.file_id) else {
            return;
        };
        let world = self.compiler.world();
        let problem = Problem {
            code,
            message: diagnostic.message.clone(),
            file,
            range: label.range.clone(),
        };
        let fixes = fixes(world, self.compiler.root(), &problem);
        let Some(fix) = fixes.iter().find(|f| f.preferred) else {
            return;
        };
        let text = world.get::<SourceText>(file).map_or("", |t| t.0.as_str());
        if let Some(line) = fix.preview(file, text) {
            diagnostic.notes.push(format!("fix: {}\n{line}", fix.title));
        }
    }

    /// Does this compilation have an error in **either** diagnostic half?
    ///
    /// The single gate for "should this command fail?". Reading only
    /// `Compiler::diagnostics()` misses every analyzer code (F17).
    pub fn has_errors(&self) -> bool {
        let accumulated = self
            .compiler
            .diagnostics()
            .iter()
            .any(|d| d.severity >= codespan_reporting::diagnostic::Severity::Error);
        accumulated || self.analyze.borrow().as_ref().is_some_and(|s| s.errors > 0)
    }
}

/// Render an analyzer diagnostic as a codespan diagnostic, so both halves
/// print identically. The descriptor id becomes the diagnostic code.
pub fn analyze_to_codespan(
    d: &kestrel_analyze::AnalyzeDiagnostic,
) -> codespan_reporting::diagnostic::Diagnostic<usize> {
    use codespan_reporting::diagnostic::{Diagnostic, Label};

    let labels = d
        .labels
        .iter()
        .map(|l| {
            let label = if l.is_primary {
                Label::primary(l.span.file_id, l.span.range())
            } else {
                Label::secondary(l.span.file_id, l.span.range())
            };
            label.with_message(&l.message)
        })
        .collect();
    let diag = match d.severity {
        kestrel_analyze::Severity::Error => Diagnostic::error(),
        kestrel_analyze::Severity::Warning => Diagnostic::warning(),
        _ => Diagnostic::note(),
    };
    diag.with_code(d.descriptor_id)
        .with_message(&d.message)
        .with_labels(labels)
        .with_notes(d.notes.clone())
}

/// Build a human-readable dotted path for an entity (e.g. "std.core.Bool.init").
fn entity_path(compiler: &Compiler, entity: Entity) -> String {
    let world = compiler.world();
    let root = compiler.root();
    let mut parts = Vec::new();
    let mut current = Some(entity);
    while let Some(e) = current {
        if e == root {
            break;
        }
        if let Some(name) = world.get::<Name>(e) {
            parts.push(name.0.clone());
        }
        current = world.parent_of(e);
    }
    parts.reverse();
    if parts.is_empty() {
        format!("{:?}", entity)
    } else {
        parts.join(".")
    }
}

/// Summary of type inference results across all bodies.
#[derive(Default)]
pub struct InferSummary {
    /// Total entities with bodies.
    pub total: usize,
    /// Successfully inferred (may still have type errors).
    pub success: usize,
    /// Skipped — no HIR body produced (e.g., missing Body component path).
    pub skipped: usize,
    /// Panicked during inference.
    pub panics: usize,
    /// Total type errors across all successful inferences.
    pub errors: usize,
    /// Error counts by variant name.
    pub error_breakdown: HashMap<&'static str, usize>,
    /// NoMember breakdown by member name.
    pub no_member_breakdown: HashMap<String, usize>,
    /// DoesNotConform breakdown by protocol name.
    pub does_not_conform_breakdown: HashMap<String, usize>,
    /// TypeMismatch breakdown by "expected X got Y" pattern.
    pub type_mismatch_breakdown: HashMap<String, usize>,
    /// Sample errors with entity context.
    pub error_samples: Vec<ErrorSample>,
    /// Details of panics (entity name + message).
    pub panic_details: Vec<String>,
    /// Per-body error counts: (entity_path, error_count, detail_descriptions).
    pub body_error_counts: Vec<(String, usize, Vec<String>)>,
}

/// A single error sample with the entity it came from.
pub struct ErrorSample {
    pub entity_path: String,
    pub error: String,
}

/// Classify an InferError into a variant name for breakdown.
fn error_variant_name(err: &InferError) -> &'static str {
    match err {
        InferError::TypeMismatch { .. } => "TypeMismatch",
        InferError::DoesNotConform { .. } => "DoesNotConform",
        InferError::NoMember { .. } => "NoMember",
        InferError::AmbiguousMember { .. } => "AmbiguousMember",
        InferError::MemberNotVisible { .. } => "MemberNotVisible",
        InferError::SugarOnlyMember { .. } => "SugarOnlyMember",
        InferError::MemberIsStatic { .. } => "MemberIsStatic",
        InferError::NoAssociatedType { .. } => "NoAssociatedType",
        InferError::InfiniteType { .. } => "InfiniteType",
        InferError::FromHir { .. } => "FromHir",
        InferError::ImplicitMemberNotFound { .. } => "ImplicitMemberNotFound",
        InferError::ArgCountMismatch { .. } => "ArgCountMismatch",
        InferError::LabelMismatch { .. } => "LabelMismatch",
        InferError::AmbiguousTrailingClosure { .. } => "AmbiguousTrailingClosure",
        InferError::InstanceMethodAsStatic { .. } => "InstanceMethodAsStatic",
        InferError::TypeParamAsValue { .. } => "TypeParamAsValue",
        InferError::TypeMustBeKnown { .. } => "TypeMustBeKnown",
        InferError::ExistentialBoxMismatch { .. } => "ExistentialBoxMismatch",
        InferError::NotDispatchable { .. } => "NotDispatchable",
        InferError::ExistentialAccess { .. } => "ExistentialAccess",
        InferError::NotSelfConforming { .. } => "NotSelfConforming",
        InferError::ExistentialBindingMismatch { .. } => "ExistentialBindingMismatch",
        InferError::TypeArgCountMismatch { .. } => "TypeArgCountMismatch",
        InferError::NoMatchingOverload { .. } => "NoMatchingOverload",
        InferError::MemberwiseInitArity { .. } => "MemberwiseInitArity",
        InferError::MemberwiseInitLabel { .. } => "MemberwiseInitLabel",
        InferError::MemberwiseInitMissing { .. } => "MemberwiseInitMissing",
        InferError::MemberwiseInitUnexpected { .. } => "MemberwiseInitUnexpected",
        InferError::ItWrongArity { .. } => "ItWrongArity",
        InferError::LiteralNotAccepted { .. } => "LiteralNotAccepted",
        InferError::UnresolvedTypeParam { .. } => "UnresolvedTypeParam",
        InferError::CannotInferType { .. } => "CannotInferType",
        InferError::TupleIndexOnNonTuple { .. } => "TupleIndexOnNonTuple",
        InferError::TupleIndexOutOfBounds { .. } => "TupleIndexOutOfBounds",
        InferError::MemberAccessOnPrimitive { .. } => "MemberAccessOnPrimitive",
        InferError::MethodNotCalled { .. } => "MethodNotCalled",
        InferError::CircularOpaqueReturn { .. } => "CircularOpaqueReturn",
        InferError::OpaqueUnderlierNotCopyable { .. } => "OpaqueUnderlierNotCopyable",
        InferError::ConventionMismatch { .. } => "ConventionMismatch",
        InferError::KindMismatch { .. } => "KindMismatch",
        InferError::RefFunctionAsValue { .. } => "RefFunctionAsValue",
        InferError::RefInTypeArgument { .. } => "RefInTypeArgument",
        InferError::UnsizedAssign { .. } => "UnsizedAssign",
        InferError::OptionalChainNotConforming { .. } => "OptionalChainNotConforming",
        InferError::PipeFixIt { .. } => "PipeFixIt",
    }
}

/// Format an InferError into a human-readable one-liner.
fn format_error(err: &InferError) -> String {
    let span = err.span();
    match err {
        InferError::TypeMismatch { .. } => {
            format!("TypeMismatch at {}:{}", span.file_id, span.start)
        },
        InferError::DoesNotConform { .. } => {
            format!("DoesNotConform at {}:{}", span.file_id, span.start)
        },
        InferError::OptionalChainNotConforming { .. } => {
            format!(
                "OptionalChainNotConforming at {}:{}",
                span.file_id, span.start
            )
        },
        InferError::PipeFixIt { .. } => {
            format!("PipeFixIt at {}:{}", span.file_id, span.start)
        },
        InferError::NoMember { name, .. } => {
            format!("NoMember '{}' at {}:{}", name, span.file_id, span.start)
        },
        InferError::AmbiguousMember { name, .. } => {
            format!(
                "AmbiguousMember '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::MemberNotVisible { name, .. } => {
            format!(
                "MemberNotVisible '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::SugarOnlyMember { name, .. } => {
            format!(
                "SugarOnlyMember '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::MemberIsStatic { name, .. } => {
            format!(
                "MemberIsStatic '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::NoAssociatedType { name, .. } => {
            format!(
                "NoAssociatedType '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::InfiniteType { .. } => {
            format!("InfiniteType at {}:{}", span.file_id, span.start)
        },
        InferError::FromHir { .. } => {
            format!("FromHir at {}:{}", span.file_id, span.start)
        },
        InferError::ImplicitMemberNotFound { name, .. } => {
            format!(
                "ImplicitMemberNotFound '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::ArgCountMismatch { expected, got, .. } => {
            format!(
                "ArgCountMismatch expected={} got={} at {}:{}",
                expected, got, span.file_id, span.start
            )
        },
        InferError::LabelMismatch { expected, got, .. } => {
            format!(
                "LabelMismatch expected={:?} got={:?} at {}:{}",
                expected, got, span.file_id, span.start
            )
        },
        InferError::AmbiguousTrailingClosure { candidates, .. } => format!(
            "AmbiguousTrailingClosure candidates={:?} at {}:{}",
            candidates, span.file_id, span.start
        ),
        InferError::InstanceMethodAsStatic { name, .. } => {
            format!(
                "InstanceMethodAsStatic '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::TypeParamAsValue { .. } => {
            format!("TypeParamAsValue at {}:{}", span.file_id, span.start)
        },
        InferError::TypeMustBeKnown { member, .. } => {
            format!(
                "TypeMustBeKnown '{}' at {}:{}",
                member, span.file_id, span.start
            )
        },
        InferError::NotDispatchable { message, .. }
        | InferError::ExistentialAccess { message, .. }
        | InferError::NotSelfConforming { message, .. } => {
            format!("{} at {}:{}", message, span.file_id, span.start)
        },
        InferError::ExistentialBoxMismatch { from, to, .. } => format!(
            "ExistentialBoxMismatch '{}' -> '{}' at {}:{}",
            from, to, span.file_id, span.start
        ),
        InferError::ExistentialBindingMismatch {
            from, to, assoc, ..
        } => format!(
            "ExistentialBindingMismatch '{}' -> '{}' ({}) at {}:{}",
            from, to, assoc, span.file_id, span.start
        ),
        InferError::TypeArgCountMismatch { expected, got, .. } => {
            format!(
                "TypeArgCountMismatch expected={} got={} at {}:{}",
                expected, got, span.file_id, span.start
            )
        },
        InferError::NoMatchingOverload { name, .. } => {
            format!(
                "NoMatchingOverload '{}' at {}:{}",
                name, span.file_id, span.start
            )
        },
        InferError::MemberwiseInitArity {
            struct_name,
            expected,
            got,
            ..
        } => format!(
            "MemberwiseInitArity '{}' expected={} got={} at {}:{}",
            struct_name, expected, got, span.file_id, span.start
        ),
        InferError::MemberwiseInitLabel {
            struct_name,
            expected,
            got,
            ..
        } => format!(
            "MemberwiseInitLabel '{}' expected={} got={:?} at {}:{}",
            struct_name, expected, got, span.file_id, span.start
        ),
        InferError::MemberwiseInitMissing {
            struct_name, field, ..
        } => format!(
            "MemberwiseInitMissing '{}' field={} at {}:{}",
            struct_name, field, span.file_id, span.start
        ),
        InferError::MemberwiseInitUnexpected {
            struct_name, label, ..
        } => format!(
            "MemberwiseInitUnexpected '{}' label={:?} at {}:{}",
            struct_name, label, span.file_id, span.start
        ),
        InferError::ItWrongArity { expected, .. } => {
            format!(
                "ItWrongArity expected={} at {}:{}",
                expected, span.file_id, span.start
            )
        },
        InferError::LiteralNotAccepted { literal, .. } => {
            format!(
                "LiteralNotAccepted {:?} at {}:{}",
                literal, span.file_id, span.start
            )
        },
        InferError::UnresolvedTypeParam { .. } => {
            format!("UnresolvedTypeParam at {}:{}", span.file_id, span.start)
        },
        InferError::CannotInferType { .. } => {
            format!("CannotInferType at {}:{}", span.file_id, span.start)
        },
        InferError::TupleIndexOnNonTuple { index, .. } => format!(
            "TupleIndexOnNonTuple index={} at {}:{}",
            index, span.file_id, span.start
        ),
        InferError::TupleIndexOutOfBounds { arity, index, .. } => format!(
            "TupleIndexOutOfBounds arity={} index={} at {}:{}",
            arity, index, span.file_id, span.start
        ),
        InferError::MemberAccessOnPrimitive { name, .. } => format!(
            "MemberAccessOnPrimitive '{}' at {}:{}",
            name, span.file_id, span.start
        ),
        InferError::MethodNotCalled { method, .. } => format!(
            "PrimitiveMethodNotCalled '{}' at {}:{}",
            method, span.file_id, span.start
        ),
        InferError::CircularOpaqueReturn { .. } => {
            format!("CircularOpaqueReturn at {}:{}", span.file_id, span.start)
        },
        InferError::OpaqueUnderlierNotCopyable { .. } => {
            format!(
                "OpaqueUnderlierNotCopyable at {}:{}",
                span.file_id, span.start
            )
        },
        InferError::ConventionMismatch { .. } => {
            format!("ConventionMismatch at {}:{}", span.file_id, span.start)
        },
        InferError::KindMismatch {
            expected, actual, ..
        } => {
            format!(
                "KindMismatch (expected {expected:?}, got {actual:?}) at {}:{}",
                span.file_id, span.start
            )
        },
        InferError::RefFunctionAsValue { .. } => {
            format!("RefFunctionAsValue at {}:{}", span.file_id, span.start)
        },
        InferError::RefInTypeArgument { .. } => {
            format!("RefInTypeArgument at {}:{}", span.file_id, span.start)
        },
        InferError::UnsizedAssign { .. } => {
            format!("UnsizedAssign at {}:{}", span.file_id, span.start)
        },
    }
}

impl fmt::Display for InferSummary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(f, "Type Inference Summary:")?;
        writeln!(f, "  Total bodies:  {}", self.total)?;
        writeln!(f, "  Success:       {}", self.success)?;
        writeln!(f, "  Skipped:       {}", self.skipped)?;
        writeln!(f, "  Panics:        {}", self.panics)?;
        writeln!(f, "  Type errors:   {}", self.errors)?;

        if !self.error_breakdown.is_empty() {
            writeln!(f)?;
            writeln!(f, "  Error breakdown:")?;
            let mut breakdown: Vec<_> = self.error_breakdown.iter().collect();
            breakdown.sort_by(|a, b| b.1.cmp(a.1));
            for (variant, count) in &breakdown {
                writeln!(f, "    {:30} {:>5}", variant, count)?;
            }
        }

        if !self.no_member_breakdown.is_empty() {
            writeln!(f)?;
            writeln!(f, "  NoMember breakdown:")?;
            let mut nm: Vec<_> = self.no_member_breakdown.iter().collect();
            nm.sort_by(|a, b| b.1.cmp(a.1));
            for (name, count) in &nm {
                writeln!(f, "    {:30} {:>5}", name, count)?;
            }
        }

        if !self.does_not_conform_breakdown.is_empty() {
            writeln!(f)?;
            writeln!(f, "  DoesNotConform breakdown:")?;
            let mut dc: Vec<_> = self.does_not_conform_breakdown.iter().collect();
            dc.sort_by(|a, b| b.1.cmp(a.1));
            for (name, count) in &dc {
                writeln!(f, "    {:30} {:>5}", name, count)?;
            }
        }

        if !self.type_mismatch_breakdown.is_empty() {
            writeln!(f)?;
            writeln!(f, "  TypeMismatch breakdown (top 30):")?;
            let mut tm: Vec<_> = self.type_mismatch_breakdown.iter().collect();
            tm.sort_by(|a, b| b.1.cmp(a.1));
            for (desc, count) in tm.iter().take(30) {
                writeln!(f, "    {:50} {:>5}", desc, count)?;
            }
        }

        if !self.error_samples.is_empty() {
            writeln!(f)?;
            writeln!(f, "  Error samples (first 50):")?;
            for sample in &self.error_samples {
                writeln!(f, "    [{}] {}", sample.entity_path, sample.error)?;
            }
        }

        if !self.body_error_counts.is_empty() {
            writeln!(f)?;
            writeln!(f, "  Bodies with most errors (top 20):")?;
            let mut bc = self.body_error_counts.clone();
            bc.sort_by(|a, b| b.1.cmp(&a.1));
            for (path, count, details) in bc.iter().take(20) {
                writeln!(f, "    {:60} {:>5}", path, count)?;
                if !details.is_empty() {
                    let mut seen = std::collections::HashSet::new();
                    for d in details.iter().take(10) {
                        if seen.insert(d.clone()) {
                            writeln!(f, "      - {}", d)?;
                        }
                    }
                }
            }
        }

        if !self.panic_details.is_empty() {
            writeln!(f)?;
            writeln!(f, "  Panic details (first 10):")?;
            for detail in self.panic_details.iter().take(10) {
                writeln!(f, "    - {}", detail)?;
            }
            if self.panic_details.len() > 10 {
                writeln!(f, "    ... and {} more", self.panic_details.len() - 10)?;
            }
        }
        Ok(())
    }
}

/// Summary of analysis results across all bodies.
#[derive(Clone, Default)]
pub struct AnalyzeSummary {
    pub errors: usize,
    pub warnings: usize,
    pub info: usize,
    /// Count per descriptor ID (e.g., "E001" → 3).
    pub by_check: HashMap<&'static str, usize>,
    /// All diagnostics produced.
    pub diagnostics: Vec<kestrel_analyze::AnalyzeDiagnostic>,
}

impl fmt::Display for AnalyzeSummary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(f, "Analysis Summary:")?;
        writeln!(f, "  Errors:   {}", self.errors)?;
        writeln!(f, "  Warnings: {}", self.warnings)?;
        if self.info > 0 {
            writeln!(f, "  Info:     {}", self.info)?;
        }
        if !self.by_check.is_empty() {
            writeln!(f)?;
            let mut checks: Vec<_> = self.by_check.iter().collect();
            checks.sort_by(|a, b| b.1.cmp(a.1));
            for (id, count) in checks {
                writeln!(f, "    {:20} {:>5}", id, count)?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /// Path to this repo's stdlib. One resolver — see
    /// `kestrel_compiler::stdlib_path`.
    fn stdlib_path() -> PathBuf {
        kestrel_compiler::stdlib_path::repo_std_path()
    }

    #[test]
    fn compile_simple_function() {
        let mut c = Compiler::new();
        let f = c.set_source(
            "test.ks",
            "module Test\nfunc foo() { let x = 42; x }".into(),
        );
        c.build(f);

        let summary = CompilerDriver::new(&c).infer_all();
        eprintln!("{}", summary);
        assert!(summary.total > 0, "should have at least one body");
        assert_eq!(summary.panics, 0, "simple function should not panic");
    }

    #[test]
    fn compile_full_stdlib() {
        let mut c = Compiler::new();
        c.load_std_dir(&stdlib_path());

        let summary = CompilerDriver::new(&c).infer_all();
        eprintln!("{}", summary);
        assert!(summary.total > 0, "should have found bodies in stdlib");
    }

    #[test]
    fn analyze_full_stdlib() {
        let mut c = Compiler::new();
        c.load_std_dir(&stdlib_path());

        let driver = CompilerDriver::new(&c);
        let _infer = driver.infer_all();
        let summary = driver.analyze_all(false);
        eprintln!("{}", summary);
    }

    #[test]
    fn compile_stdlib_bool() {
        let mut c = Compiler::new();
        let core_path = stdlib_path().join("core");
        c.load_std_dir(&core_path);

        let summary = CompilerDriver::new(&c).infer_all();
        eprintln!("=== Bool + core ===");
        eprintln!("{}", summary);
        assert!(summary.total > 0);
    }
}
