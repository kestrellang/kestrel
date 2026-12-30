//! kestrel-analyze: Roslyn-inspired analyzer infrastructure for lib.
//!
//! Analyzers are stateless trait objects organized by granularity:
//! - `BodyCheck` — per-function/init body analysis (control flow, types, mutability)
//! - `DeclCheck` — per-declaration structural analysis (conformance, duplicates)
//! - `CompilationCheck` — whole-compilation analysis (cycles)
//!
//! Each analyzer declares descriptors (ID, severity, category) and implements
//! a pure `check` function. The framework handles memoization, routing, and
//! severity configuration.
//!
//! # Query model
//!
//! - `Analyze { analyzer, entity, root }` — run one analyzer on one entity (memoized)
//! - `AnalyzeAll { root }` — run all analyzers on all entities, accumulate diagnostics

pub mod body;
pub mod compilation;
pub mod context;
pub mod decl;
pub mod diagnostic;
pub mod registry;
pub mod staticness;
pub mod traits;
pub mod util;

pub use context::{BodyContext, CompilationContext, DeclContext};
pub use diagnostic::{AnalyzeDiagnostic, Category, DiagLabel, DiagnosticDescriptor, Severity};
pub use registry::{AnalyzerRegistry, AnalyzerRegistryRef};
pub use traits::{AnalyzerId, BodyCheck, CompilationCheck, DeclCheck, Describe};

use kestrel_ast_builder::NodeKind;
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir_lower::LowerBody;
use kestrel_type_infer::InferBody;

/// Build the default analyzer registry with all built-in analyzers.
pub fn default_analyzers() -> AnalyzerRegistry {
    let mut r = AnalyzerRegistry::new();

    // Body checks
    r.add_body_check(body::exhaustive_return::ExhaustiveReturnAnalyzer);
    r.add_body_check(body::dead_code::DeadCodeAnalyzer);
    r.add_body_check(body::guard::GuardDivergenceAnalyzer);
    r.add_body_check(body::condition_check::ConditionCheckAnalyzer);
    r.add_body_check(body::type_test::TypeTestAnalyzer);
    r.add_body_check(body::c_function::CFunctionAnalyzer);
    r.add_body_check(body::param_pattern::ParamPatternAnalyzer);
    r.add_body_check(body::assignment::AssignmentAnalyzer);

    // Wave 5: Complex body checks
    r.add_body_check(body::definite_assignment::DefiniteAssignmentAnalyzer);
    r.add_body_check(body::initializer::InitializerAnalyzer);
    r.add_body_check(body::closure::ClosureAnalyzer);
    r.add_body_check(body::access_mode::AccessModeAnalyzer);
    r.add_body_check(body::exclusive_args::ExclusiveArgsAnalyzer);
    r.add_body_check(body::optional_chain::OptionalChainAnalyzer);
    // TODO(move-checker): retire in favor of a MIR/OSSA-level move check.
    r.add_body_check(body::move_tracking::MoveTrackingAnalyzer);
    r.add_body_check(body::dangle_ref::DangleRefAnalyzer);

    // Wave 6: Pattern checks
    r.add_body_check(body::refutable_pattern::RefutablePatternAnalyzer);
    r.add_body_check(body::for_loop_pattern::ForLoopPatternAnalyzer);
    r.add_body_check(body::match_pattern::MatchPatternAnalyzer);
    r.add_body_check(body::exhaustiveness::ExhaustivenessAnalyzer);

    // Literal/lexing checks (E700-E799)
    r.add_body_check(body::string_escape::StringEscapeAnalyzer);
    r.add_body_check(body::integer_literal_range::IntegerLiteralRangeAnalyzer);
    r.add_body_check(body::restricted_use::RestrictedUseAnalyzer);
    r.add_body_check(body::unsafe_use::UnsafeUseAnalyzer);
    r.add_body_check(body::packed_field_borrow::PackedFieldBorrowAnalyzer);
    r.add_body_check(body::view_conversion::ViewConversionAnalyzer);

    // Declaration checks
    r.add_decl_check(decl::function_body::FunctionBodyAnalyzer);
    r.add_decl_check(decl::protocol_method::ProtocolMethodAnalyzer);
    r.add_decl_check(decl::static_context::StaticContextAnalyzer);
    r.add_decl_check(decl::static_value_type::StaticValueTypeAnalyzer);
    r.add_decl_check(decl::closure_field::ClosureFieldAnalyzer);
    r.add_decl_check(decl::unsized_param::UnsizedParamAnalyzer);
    r.add_decl_check(decl::existential_box::ExistentialBoxAnalyzer);
    r.add_body_check(decl::existential_box::ExistentialBoxBodyAnalyzer);
    r.add_decl_check(decl::builtin_marker_protocol::BuiltinMarkerProtocolAnalyzer);
    r.add_decl_check(decl::box_binding::BoxBindingAnalyzer);
    r.add_decl_check(decl::duplicate_builtin::DuplicateBuiltinAnalyzer);
    r.add_decl_check(decl::conformance_rules::ConformanceRulesAnalyzer);
    r.add_decl_check(decl::duplicate_deinit::DuplicateDeinitAnalyzer);
    r.add_decl_check(decl::copyable_deinit::CopyableDeinitAnalyzer);
    r.add_decl_check(decl::duplicate_case::DuplicateCaseAnalyzer);
    r.add_decl_check(decl::duplicate_label::DuplicateLabelAnalyzer);
    r.add_decl_check(decl::field::FieldAnalyzer);
    r.add_decl_check(decl::subscript::SubscriptAnalyzer);
    r.add_decl_check(decl::place_accessor::PlaceAccessorAnalyzer);
    r.add_decl_check(decl::observer::ObserverAnalyzer);
    r.add_decl_check(decl::lazy::LazyAnalyzer);
    r.add_body_check(decl::lazy::LazyBodyAnalyzer);
    r.add_decl_check(decl::ref_return::RefReturnAnalyzer);
    r.add_decl_check(decl::extern_ffi_safe::ExternFfiSafeAnalyzer);
    r.add_decl_check(decl::default_param_ordering::DefaultParamOrderingAnalyzer);
    r.add_decl_check(decl::cloneable_field::CloneableFieldAnalyzer);
    r.add_decl_check(decl::closure_kind_convention::ClosureKindConventionAnalyzer);
    r.add_decl_check(decl::duplicate_symbol::DuplicateSymbolAnalyzer);
    r.add_decl_check(decl::duplicate_callable::DuplicateCallableAnalyzer);
    r.add_decl_check(decl::field_method_collision::FieldMethodCollisionAnalyzer);
    r.add_decl_check(decl::extension_conflict::ExtensionConflictAnalyzer);
    r.add_decl_check(decl::extension_validation::ExtensionValidationAnalyzer);
    r.add_decl_check(decl::conformance_target::ConformanceTargetAnalyzer);
    r.add_decl_check(decl::import_target::ImportTargetAnalyzer);
    r.add_decl_check(decl::recursive_enum::RecursiveEnumAnalyzer);
    r.add_decl_check(decl::opaque_cycle::OpaqueCycleAnalyzer);
    r.add_decl_check(decl::unsafe_field::UnsafeFieldAnalyzer);
    r.add_decl_check(decl::protocol_field_conformance::ProtocolFieldConformanceAnalyzer);
    r.add_decl_check(decl::generics::GenericsAnalyzer);
    r.add_decl_check(decl::generics::TypeArgArityAnalyzer);
    r.add_decl_check(decl::visibility::VisibilityAnalyzer);
    r.add_decl_check(decl::type_alias_validation::TypeAliasValidationAnalyzer);
    r.add_decl_check(decl::restricted_signature::RestrictedSignatureAnalyzer);
    r.add_decl_check(decl::attribute_semantics::AttributeSemanticsAnalyzer);
    r.add_decl_check(decl::derive_site::DeriveSiteAnalyzer);

    // Compilation checks
    r.add_compilation_check(compilation::type_alias_cycles::TypeAliasCycleAnalyzer);
    r.add_compilation_check(compilation::global_init_cycles::GlobalInitCycleAnalyzer);
    r.add_compilation_check(compilation::struct_cycles::StructCycleAnalyzer);
    r.add_compilation_check(compilation::protocol_cycles::ProtocolCycleAnalyzer);
    r.add_compilation_check(compilation::constraint_cycles::ConstraintCycleAnalyzer);
    r.add_compilation_check(compilation::extension_conflict::ExtensionConflictAnalyzer);
    r.add_compilation_check(compilation::conformance_completeness::ConformanceCompletenessAnalyzer);
    r.add_compilation_check(
        compilation::type_annotation_resolution::TypeAnnotationResolutionAnalyzer,
    );
    r.add_compilation_check(compilation::attribute_validation::AttributeValidationAnalyzer);
    r.add_compilation_check(compilation::entry_point::EntryPointAnalyzer);
    r.add_compilation_check(compilation::module_declaration::ModuleDeclarationAnalyzer);

    r
}

// ===== Queries =====

/// Run a single analyzer on a single entity.
///
/// Assert every diagnostic an analyzer produced carries a code that analyzer
/// declares — owned (`descriptors()`) or explicitly borrowed
/// (`borrowed_descriptors()`).
///
/// The registry's docs promised "each code maps to exactly one diagnostic" but
/// only *uniqueness across descriptor arrays* was checked, so a code could be
/// declared by one analyzer and hand-written into an unrelated emit site: E436
/// was allocated `non_protocol_bound` and also emitted with E476's message and
/// E476's meaning (F16). This is the check that makes the promise true, and it
/// runs on every analyzer result — the suite's 3700 files are the corpus.
fn assert_owned(analyzer: &dyn Describe, diags: &[AnalyzeDiagnostic]) {
    if diags.is_empty() {
        return;
    }
    for d in diags {
        let owned = analyzer
            .descriptors()
            .iter()
            .any(|x| x.id == d.descriptor_id);
        let borrowed = analyzer
            .borrowed_descriptors()
            .iter()
            .any(|x| x.id == d.descriptor_id);
        assert!(
            owned || borrowed,
            "analyzer {:?} emitted {} but declares neither — allocate it in this \
             analyzer's DESCRIPTORS, or list the owner's descriptor in \
             `borrowed_descriptors()` (see kestrel-analyze/AGENTS.md)",
            analyzer.id(),
            d.descriptor_id,
        );
        // The other direction: a code parked in RESERVED_UNEMITTED is one the
        // docs describe as not-yet-live. If it fires, the reservation is stale
        // and the docs are lying in the opposite direction.
        assert!(
            !crate::registry::RESERVED_UNEMITTED
                .iter()
                .any(|(id, _)| *id == d.descriptor_id),
            "{} is listed in RESERVED_UNEMITTED but {:?} just emitted it — \
             drop the reservation",
            d.descriptor_id,
            analyzer.id(),
        );
    }
}

/// The query key is `(analyzer_id, entity)`, so results are memoized
/// per analyzer per entity. Changing a body only re-runs that body's
/// analyzer queries.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct Analyze {
    pub analyzer: AnalyzerId,
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for Analyze {
    type Output = Vec<AnalyzeDiagnostic>;

    fn execute(&self, ctx: &QueryContext<'_>) -> Vec<AnalyzeDiagnostic> {
        let Some(registry) = ctx.get::<AnalyzerRegistryRef>(self.root) else {
            return vec![];
        };

        // Try body check first
        if let Some(analyzer) = registry.0.find_body_check(self.analyzer) {
            // Body checks need HIR + typed body
            let Some(hir) = ctx.query(LowerBody {
                entity: self.entity,
                root: self.root,
            }) else {
                return vec![];
            };
            let Some(typed) = ctx.query(InferBody {
                entity: self.entity,
                root: self.root,
            }) else {
                return vec![];
            };

            let cx = BodyContext {
                query: ctx,
                entity: self.entity,
                root: self.root,
                hir: &hir,
                typed: &typed,
            };
            let diags = analyzer.check(&cx);
            assert_owned(analyzer.as_ref(), &diags);
            return diags;
        }

        // Try decl check
        if let Some(analyzer) = registry.0.find_decl_check(self.analyzer) {
            let Some(kind) = ctx.get::<NodeKind>(self.entity) else {
                return vec![];
            };
            // Only run if entity kind matches analyzer's target kinds
            if !analyzer.target_kinds().contains(kind) {
                return vec![];
            }
            let cx = DeclContext {
                query: ctx,
                entity: self.entity,
                root: self.root,
                kind: kind.clone(),
            };
            let diags = analyzer.check(&cx);
            assert_owned(analyzer.as_ref(), &diags);
            return diags;
        }

        // Compilation checks run via `analyze_compilation`, never this query;
        // anything else here means the registry is missing an analyzer.
        panic!(
            "Analyze dispatched with {:?}, which is not a registered body or decl check",
            self.analyzer
        );
    }

    fn describe(&self) -> String {
        format!("Analyze({}, {:?})", self.analyzer.as_str(), self.entity)
    }
}

/// Run all body-check analyzers on a list of body entities.
///
/// Called from the compiler with entities gathered from `World::iter_component::<Body>()`.
/// Each (analyzer, entity) pair dispatches to `Analyze` sub-queries for memoization.
pub fn analyze_bodies(
    ctx: &QueryContext<'_>,
    root: Entity,
    body_entities: &[Entity],
) -> Vec<AnalyzeDiagnostic> {
    let Some(registry) = ctx.get::<AnalyzerRegistryRef>(root) else {
        return vec![];
    };

    let body_ids: Vec<AnalyzerId> = registry.0.body_checks.iter().map(|a| a.id()).collect();
    let mut all_diags = Vec::new();

    for &entity in body_entities {
        for &analyzer in &body_ids {
            let diags = ctx.query(Analyze {
                analyzer,
                entity,
                root,
            });
            all_diags.extend(diags);
        }
    }

    all_diags
}

/// Run all decl-check analyzers on a list of declaration entities.
///
/// Called from the compiler with entities gathered from `World::iter_component::<NodeKind>()`.
/// Each (analyzer, entity) pair dispatches to `Analyze` sub-queries for memoization.
/// Pairs whose kind the analyzer doesn't target are skipped here: they are most
/// of them, and a memo per skipped pair is one more to check on every edit.
pub fn analyze_decls(
    ctx: &QueryContext<'_>,
    root: Entity,
    decl_entities: &[Entity],
) -> Vec<AnalyzeDiagnostic> {
    let Some(registry) = ctx.get::<AnalyzerRegistryRef>(root) else {
        return vec![];
    };

    let mut all_diags = Vec::new();

    for &entity in decl_entities {
        let Some(kind) = ctx.get::<NodeKind>(entity) else {
            continue;
        };
        for analyzer in &registry.0.decl_checks {
            if !analyzer.target_kinds().contains(kind) {
                continue;
            }
            let diags = ctx.query(Analyze {
                analyzer: analyzer.id(),
                entity,
                root,
            });
            all_diags.extend(diags);
        }
    }

    all_diags
}

/// Run all compilation-check analyzers once over the whole compilation.
///
/// Called from the compiler after body and decl checks. Compilation checks
/// see all entities (e.g., for cross-entity cycle detection). `is_executable`
/// reports whether this compilation is producing a binary, gating the
/// entry-point requirement (E618).
pub fn analyze_compilation(
    ctx: &QueryContext<'_>,
    root: Entity,
    is_executable: bool,
) -> Vec<AnalyzeDiagnostic> {
    let Some(registry) = ctx.get::<AnalyzerRegistryRef>(root) else {
        return vec![];
    };

    let cx = CompilationContext {
        query: ctx,
        root,
        is_executable,
    };

    let mut all_diags = Vec::new();
    for analyzer in &registry.0.compilation_checks {
        let diags = analyzer.check(&cx);
        assert_owned(analyzer.as_ref(), &diags);
        all_diags.extend(diags);
    }

    all_diags
}
