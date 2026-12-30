//! Analyzer traits — one per analysis granularity.
//!
//! Inspired by Roslyn's action registration model, expressed as Rust traits.
//! Analyzers are stateless ZSTs that implement the relevant trait(s).

use kestrel_ast_builder::NodeKind;

use crate::context::{BodyContext, CompilationContext, DeclContext};
use crate::diagnostic::{AnalyzeDiagnostic, DiagnosticDescriptor};

/// Closed set of analyzer identifiers — the `Analyze` query key.
///
/// One variant per registered analyzer; adding an analyzer means adding a
/// variant here, so an unknown ID is a compile error rather than a silent
/// dispatch miss. Grouped by granularity to mirror `default_analyzers()`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AnalyzerId {
    // Body checks
    ExhaustiveReturn,
    DeadCode,
    GuardDivergence,
    ConditionCheck,
    ParamPattern,
    Assignment,
    DefiniteAssignment,
    Initializer,
    Closure,
    AccessMode,
    ExclusiveArgs,
    MoveTracking,
    DangleRef,
    RefutablePattern,
    ForLoopPattern,
    MatchPattern,
    Exhaustiveness,
    StringEscape,
    IntegerLiteralRange,
    TypeTest,
    RestrictedUse,
    UnsafeUse,
    CFunction,
    PackedFieldBorrow,
    OptionalChain,
    ViewConversion,

    // Decl checks
    FunctionBody,
    ProtocolMethod,
    StaticContext,
    StaticValueType,
    ClosureField,
    UnsizedParam,
    ExistentialBox,
    ExistentialBoxBody,
    BuiltinMarkerProtocol,
    BoxBinding,
    DuplicateBuiltin,
    ConformanceRules,
    DuplicateDeinit,
    CopyableDeinit,
    DuplicateEnumCase,
    DuplicateEnumLabel,
    Field,
    Subscript,
    PlaceAccessor,
    Observer,
    Lazy,
    LazyBody,
    RefReturn,
    ExternFfiSafe,
    DefaultParamOrdering,
    CloneableField,
    ClosureKindConvention,
    DuplicateSymbol,
    DuplicateCallable,
    FieldMethodCollision,
    ExtensionConflictDeclStub,
    ExtensionValidation,
    ConformanceTarget,
    ImportTarget,
    RecursiveEnum,
    OpaqueCycle,
    UnsafeField,
    ProtocolFieldConformance,
    Generics,
    TypeArgArity,
    Visibility,
    TypeAliasValidation,
    RestrictedSignature,
    AttributeSemantics,
    DeriveSite,

    // Compilation checks (run via `analyze_compilation`, never the `Analyze` query)
    TypeAliasCycles,
    GlobalInitCycles,
    StructCycles,
    ProtocolCycles,
    ConstraintCycles,
    ExtensionConflict,
    ConformanceCompleteness,
    TypeAnnotationResolution,
    AttributeValidation,
    EntryPoint,
    ModuleDeclaration,
}

impl AnalyzerId {
    /// Human-readable snake_case name, used in query `describe()` output.
    pub fn as_str(&self) -> &'static str {
        match self {
            AnalyzerId::ExhaustiveReturn => "exhaustive_return",
            AnalyzerId::DeadCode => "dead_code",
            AnalyzerId::GuardDivergence => "guard_divergence",
            AnalyzerId::ConditionCheck => "condition_check",
            AnalyzerId::ParamPattern => "param_pattern",
            AnalyzerId::Assignment => "assignment",
            AnalyzerId::DefiniteAssignment => "definite_assignment",
            AnalyzerId::Initializer => "initializer",
            AnalyzerId::Closure => "closure",
            AnalyzerId::AccessMode => "access_mode",
            AnalyzerId::ExclusiveArgs => "exclusive_args",
            AnalyzerId::MoveTracking => "move_tracking",
            AnalyzerId::DangleRef => "dangle_ref",
            AnalyzerId::RefutablePattern => "refutable_pattern",
            AnalyzerId::ForLoopPattern => "for_loop_pattern",
            AnalyzerId::MatchPattern => "match_pattern",
            AnalyzerId::Exhaustiveness => "exhaustiveness",
            AnalyzerId::StringEscape => "string_escape",
            AnalyzerId::IntegerLiteralRange => "integer_literal_range",
            AnalyzerId::TypeTest => "type_test",
            AnalyzerId::RestrictedUse => "restricted_use",
            AnalyzerId::UnsafeUse => "unsafe_use",
            AnalyzerId::CFunction => "c_function",
            AnalyzerId::PackedFieldBorrow => "packed_field_borrow",
            AnalyzerId::OptionalChain => "optional_chain",
            AnalyzerId::ViewConversion => "view_conversion",
            AnalyzerId::FunctionBody => "function_body",
            AnalyzerId::ProtocolMethod => "protocol_method",
            AnalyzerId::StaticContext => "static_context",
            AnalyzerId::StaticValueType => "static_value_type",
            AnalyzerId::ClosureField => "closure_field",
            AnalyzerId::UnsizedParam => "unsized_param",
            AnalyzerId::ExistentialBox => "existential_box",
            AnalyzerId::ExistentialBoxBody => "existential_box_body",
            AnalyzerId::BuiltinMarkerProtocol => "builtin_marker_protocol",
            AnalyzerId::BoxBinding => "box_binding",
            AnalyzerId::DuplicateBuiltin => "duplicate_builtin",
            AnalyzerId::ConformanceRules => "conformance_rules",
            AnalyzerId::DuplicateDeinit => "duplicate_deinit",
            AnalyzerId::CopyableDeinit => "copyable_deinit",
            AnalyzerId::DuplicateEnumCase => "duplicate_enum_case",
            AnalyzerId::DuplicateEnumLabel => "duplicate_enum_label",
            AnalyzerId::Field => "field",
            AnalyzerId::Subscript => "subscript",
            AnalyzerId::PlaceAccessor => "place_accessor",
            AnalyzerId::Observer => "observer",
            AnalyzerId::Lazy => "lazy",
            AnalyzerId::LazyBody => "lazy_body",
            AnalyzerId::RefReturn => "ref_return",
            AnalyzerId::ExternFfiSafe => "extern_ffi_safe",
            AnalyzerId::DefaultParamOrdering => "default_param_ordering",
            AnalyzerId::CloneableField => "cloneable_field",
            AnalyzerId::ClosureKindConvention => "closure_kind_convention",
            AnalyzerId::DuplicateSymbol => "duplicate_symbol",
            AnalyzerId::DuplicateCallable => "duplicate_callable",
            AnalyzerId::FieldMethodCollision => "field_method_collision",
            AnalyzerId::ExtensionConflictDeclStub => "extension_conflict_decl_stub",
            AnalyzerId::ExtensionValidation => "extension_validation",
            AnalyzerId::ConformanceTarget => "conformance_target",
            AnalyzerId::ImportTarget => "import_target",
            AnalyzerId::RecursiveEnum => "recursive_enum",
            AnalyzerId::OpaqueCycle => "opaque_cycle",
            AnalyzerId::UnsafeField => "unsafe_field",
            AnalyzerId::ProtocolFieldConformance => "protocol_field_conformance",
            AnalyzerId::Generics => "generics",
            AnalyzerId::TypeArgArity => "type_arg_arity",
            AnalyzerId::Visibility => "visibility",
            AnalyzerId::TypeAliasValidation => "type_alias_validation",
            AnalyzerId::RestrictedSignature => "restricted_signature",
            AnalyzerId::AttributeSemantics => "attribute_semantics",
            AnalyzerId::DeriveSite => "derive_site",
            AnalyzerId::TypeAliasCycles => "type_alias_cycles",
            AnalyzerId::GlobalInitCycles => "global_init_cycles",
            AnalyzerId::StructCycles => "struct_cycles",
            AnalyzerId::ProtocolCycles => "protocol_cycles",
            AnalyzerId::ConstraintCycles => "constraint_cycles",
            AnalyzerId::ExtensionConflict => "extension_conflict",
            AnalyzerId::ConformanceCompleteness => "conformance_completeness",
            AnalyzerId::TypeAnnotationResolution => "type_annotation_resolution",
            AnalyzerId::AttributeValidation => "attribute_validation",
            AnalyzerId::EntryPoint => "entry_point",
            AnalyzerId::ModuleDeclaration => "module_declaration",
        }
    }
}

impl std::fmt::Display for AnalyzerId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Base: every analyzer identifies itself and declares its diagnostics.
pub trait Describe: Send + Sync + 'static {
    /// Unique analyzer identifier (e.g. `AnalyzerId::ExhaustiveReturn`).
    fn id(&self) -> AnalyzerId;

    /// Diagnostic descriptors this analyzer OWNS — the codes allocated to it.
    fn descriptors(&self) -> &'static [DiagnosticDescriptor];

    /// Descriptors this analyzer emits but does **not** own — codes allocated
    /// to another analyzer that report the same fact from a different position.
    ///
    /// Sharing is legitimate (`cannot find type 'X' in this scope` is E476
    /// whether the annotation is a binding's or a where-clause subject's), but
    /// it has to be declared. Emitting an unlisted code is how E436 came to
    /// mean two unrelated things at once (F16); `registry.rs`'s ownership test
    /// walks owned ∪ borrowed and rejects anything outside it.
    fn borrowed_descriptors(&self) -> &'static [&'static DiagnosticDescriptor] {
        &[]
    }
}

/// Analyze function/init bodies (Roslyn: RegisterOperationBlockAction).
///
/// Receives the HIR body + type inference results. Used for control flow
/// analysis, type checking, mutability, dead code, etc.
pub trait BodyCheck: Describe {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic>;
}

/// Analyze declarations structurally (Roslyn: RegisterSymbolAction).
///
/// Receives an entity + its ECS components. Used for conformance checking,
/// duplicate detection, cycle detection, visibility, etc.
pub trait DeclCheck: Describe {
    /// Which declaration kinds this analyzer applies to.
    fn target_kinds(&self) -> &'static [NodeKind];

    fn check(&self, cx: &DeclContext<'_>) -> Vec<AnalyzeDiagnostic>;
}

/// Whole-compilation analysis (Roslyn: RegisterCompilationAction).
///
/// Runs once per compilation over all entities. Used for cross-entity
/// checks like cycle detection across types.
pub trait CompilationCheck: Describe {
    fn check(&self, cx: &CompilationContext<'_>) -> Vec<AnalyzeDiagnostic>;
}
