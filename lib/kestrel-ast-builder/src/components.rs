//! All component types for declaration entities in the ECS world.
//!
//! Components describe capabilities — what an entity CAN DO. They are
//! orthogonal and composable, derived entirely from the CST during the
//! build (mutation) phase.

use kestrel_hecs::Entity;
use kestrel_span::Span;
use kestrel_syntax_tree::{GreenNode, SyntaxNode, SyntaxNodePtr};

use kestrel_ast::AstType;

// ===== Identity (on every declaration entity) =====

/// What kind of declaration this entity represents.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum NodeKind {
    Module,
    Struct,
    Enum,
    EnumCase,
    Protocol,
    Extension,
    Function,
    Initializer,
    Deinit,
    Field,
    /// Setter accessor body for a Field or Subscript. Child of the
    /// declaration it sets. Implicit `newValue` param and Mutating (or
    /// None, for static/global) receiver.
    Setter,
    /// Place-accessor body (`ref { … }` / `mutating ref { … }`) for a
    /// Field or Subscript (stage 1.5). Child of the declaration, like
    /// Setter. Returns the synthesized `&T` / `&mutating T`; the
    /// `MutatingAccessor` marker distinguishes the two kinds (receiver
    /// kind can't — static accessors have no receiver).
    RefAccessor,
    Subscript,
    TypeAlias,
    Import,
    TypeParameter,
    /// Default value expression for a parameter.
    ParamDefault,
}

impl NodeKind {
    /// Whether a declaration of this kind is a **type scope**: its non-static
    /// members get a `self` receiver, and it can host methods, fields and
    /// subscripts.
    ///
    /// Written as an exhaustive `match` on purpose. This predicate had seven
    /// open-coded copies (`matches!(k, Struct | Enum | Protocol | Extension)`)
    /// across the AST builder, HIR lowering, two analyzers and the LSP; adding
    /// a kind meant seven lockstep edits, and missing one reports
    /// "cannot use 'self' in a static method" on correct code. With no
    /// wildcard arm, a new `NodeKind` fails to compile *here* — one place, and
    /// the answer has to be given deliberately.
    pub fn is_type_scope(&self) -> bool {
        match self {
            NodeKind::Struct | NodeKind::Enum | NodeKind::Protocol | NodeKind::Extension => true,
            // `EnumCase` is a member of an enum, not a scope of its own.
            NodeKind::Module
            | NodeKind::EnumCase
            | NodeKind::Function
            | NodeKind::Initializer
            | NodeKind::Deinit
            | NodeKind::Field
            | NodeKind::Setter
            | NodeKind::RefAccessor
            | NodeKind::Subscript
            | NodeKind::TypeAlias
            | NodeKind::Import
            | NodeKind::TypeParameter
            | NodeKind::ParamDefault => false,
        }
    }
}

/// Source span excluding leading trivia.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DeclSpan(pub Span);

/// Where this declaration is in its file's syntax tree: a `Send`, hashable
/// kind+range handle, never the node itself (a rowan `SyntaxNode` is `!Send`
/// and pins the whole tree — audit F42). Resolve it with
/// [`crate::syntax::cst_node`] (or [`CstNode::to_node`] against the file's
/// [`FileSyntax`] root).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct CstNode(pub SyntaxNodePtr);

impl CstNode {
    /// The declaration's node in `root` (its file's tree).
    pub fn to_node(&self, root: &SyntaxNode) -> Option<SyntaxNode> {
        self.0.try_to_node(root)
    }
}

/// A file's parsed syntax tree, on the file entity: the immutable green tree
/// (`Send + Sync`), from which [`FileSyntax::root`] rebuilds a cursor cheaply.
/// Every `CstNode` / `Valued` / conformance / where-clause pointer of the
/// file's declarations resolves against it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FileSyntax(pub GreenNode);

impl FileSyntax {
    /// The file's `SourceFile` node.
    pub fn root(&self) -> SyntaxNode {
        SyntaxNode::new_root(self.0.clone())
    }
}

// ===== Naming & location =====

/// Declared identifier name.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Name(pub String);

impl Name {
    /// The name of the world's root entity — the implicit module every
    /// top-level declaration hangs under.
    ///
    /// Deliberately unspellable: `<` and `>` are not identifier characters, so
    /// no source module can collide with it.
    ///
    /// **Compare with [`Name::is_root`], never with a literal.** The check
    /// fails *open* — `visibility.rs` decides whether a declaration is
    /// top-level by asking whether its parent is root, and a miss makes every
    /// `internal` declaration universally visible with no diagnostic. A
    /// literal at a call site is a copy that a rename cannot reach.
    pub const ROOT: &'static str = "<root>";

    /// Whether this is the root entity's name. See [`Name::ROOT`].
    pub fn is_root(&self) -> bool {
        self.0 == Self::ROOT
    }
}

/// Source file entity this declaration belongs to.
/// Modules don't get FileId — they span multiple files.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FileId(pub Entity);

/// Display path for the file entity (set by the compiler when a source is added).
/// Used for diagnostics and for resolving `@fileconstant` paths relative to the
/// source file's directory.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FilePath(pub String);

/// Marker on a source file entity: the file is part of the standard library.
/// Set by the loader (`Compiler::set_std_source` / `load_std_dir`), never
/// inferred from a path or module name.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct StdlibSource;

/// Marker: the top-level module the standard library's files declare
/// (`std`). Set by `build_declarations` for [`StdlibSource`] files — THE way
/// to find the stdlib root, so a user module named `std` is never taken
/// for it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct StdRootModule;

/// Visibility modifier.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Vis {
    Public,
    Private,
    Internal,
    Fileprivate,
}

// ===== Capability components (orthogonal axes) =====

/// Marker: this entity IS a type (can appear in type positions).
/// Applied to Struct, Enum, Protocol, TypeAlias.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Typed;

/// Has a type annotation (field type, return type, alias target).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TypeAnnotation(pub AstType);

/// Marks an init as failable (`?`) or throwing (`throws E`).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum InitEffect {
    Failable,
    Throwing,
}

/// Has a parameter list, can be invoked.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Callable {
    pub params: Vec<AstParam>,
    pub receiver: Option<ReceiverKind>,
}

/// A single parameter in a callable signature.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct AstParam {
    pub label: Option<String>,
    pub name: String,
    pub ty: Option<AstType>,
    /// Entity for the default value expression (child entity with `Valued` + TypeAnnotation).
    pub default_entity: Option<Entity>,
    /// Destructuring pattern for this parameter, if any.
    /// None for simple binding parameters (`x: Int`).
    /// Some for destructured parameters (`(a, b): (Int, Int)`).
    pub pattern: Option<ParamPattern>,
    /// Whether this parameter has mutating or consuming access mode.
    pub is_mut: bool,
    /// Whether this parameter specifically has consuming access mode.
    pub is_consuming: bool,
    /// Spelled with a reference type (`x: &T`, `x: &mutating T`): `ty` is
    /// the pointee and the ref kind set the access mode, so it passes like
    /// `x: T` / `mutating x: T`. Only such a param may take an unsized `T`.
    pub by_ref: bool,
    /// Typed by a generic with a function-type bound (`f: some (T) -> U`,
    /// or `f: F` with `where F: (T) -> U`). Set by the declaration builder
    /// once the where clause is final.
    pub closure_bound: bool,
}

impl AstParam {
    /// Declared with a function type (`f: (T) -> U`) or a generic bounded
    /// by one, so an unlabeled trailing closure may fill it (see
    /// `arg_binding`).
    pub fn takes_closure(&self) -> bool {
        self.closure_bound || matches!(self.ty, Some(AstType::Function { .. }))
    }

    /// A borrowed param (`x: T`, `x: &T`) is `Some(false)`, a mutably
    /// borrowed one (`mutating x: T`, `x: &mutating T`) `Some(true)`, and a
    /// `consuming` one `None`. A borrowed param's argument may reach it by
    /// peeling through `Indirection` (`f(xs: &Slice[T])` accepts an
    /// `Array[T]`, `f(a: Account)` an `RcBox[Account]`).
    pub fn view(&self) -> Option<bool> {
        (!self.is_consuming).then_some(self.is_mut)
    }
}

/// A parameter destructuring pattern — lightweight tree that doesn't need arena allocation.
/// Used to bridge build phase (AstParam) to query phase (HIR lowering).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ParamPattern {
    Binding {
        name: String,
        is_mut: bool,
        /// `Some(mutating)` for a `&x` / `&mutating x` binder.
        by_ref: Option<bool>,
    },
    Tuple {
        elements: Vec<ParamPattern>,
    },
    Struct {
        type_name: String,
        fields: Vec<StructPatternField>,
        has_rest: bool,
    },
    Wildcard,
}

/// A field in a struct destructuring pattern.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct StructPatternField {
    pub field_name: String,
    pub pattern: ParamPattern,
}

/// How a method receives its self argument.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ReceiverKind {
    Borrowing,
    Mutating,
    Consuming,
}

/// How every setter — property or subscript, hand-written or synthesized —
/// receives its new value: CONSUMING (user decision 2026-10-28). A setter
/// exists to store the value, so it takes ownership: a temporary moves
/// straight into storage, and a non-Copyable property can be set at all.
/// The single source of truth — the implicit `newValue` param
/// ([`AstParam::new_value`]) and MIR's setter call sites both derive from it.
pub const SETTER_NEW_VALUE_MODE: ReceiverKind = ReceiverKind::Consuming;

impl AstParam {
    /// A setter's implicit `newValue` parameter, typed `ty`, passed per
    /// [`SETTER_NEW_VALUE_MODE`].
    pub fn new_value(ty: Option<AstType>) -> AstParam {
        let is_consuming = SETTER_NEW_VALUE_MODE == ReceiverKind::Consuming;
        AstParam {
            label: None,
            name: "newValue".into(),
            ty,
            default_entity: None,
            pattern: None,
            is_mut: is_consuming || SETTER_NEW_VALUE_MODE == ReceiverKind::Mutating,
            is_consuming,
            by_ref: false,
            closure_bound: false,
        }
    }
}

/// Marker: can be read as a value.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Gettable;

/// Marker: can be written to.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Settable;

/// Marker on a `NodeKind::RefAccessor` entity: this is the `mutating ref`
/// accessor (returns `&mutating T`, Mutating receiver) rather than the
/// shared `ref` accessor (returns `&T`, Borrowing receiver).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct MutatingAccessor;

/// Marker on a Field/Subscript whose READ provider is a `modifying get` or
/// `modifying ref` accessor: the accessor takes a mutable receiver, so every
/// read needs a mutable base, exactly like a `mutating` method call. The
/// single source of truth for "reading this member mutates self" — the
/// analyzers (receiver mutability) and MIR lowering (receiver convention)
/// both ask this marker.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct MutatingRead;

/// The accessor clauses a Field/Subscript spells, as written. Provider
/// exclusivity (E619/E620) and the observer/lazy checks read this, because
/// two clauses of one provider role land on the same entity slot (`get` and
/// `modifying get` both own the member's body) and would otherwise be
/// invisible once built.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct DeclaredAccessors {
    pub get: bool,
    pub modifying_get: bool,
    pub set: bool,
    pub ref_: bool,
    pub modifying_ref: bool,
    pub mutating_ref: bool,
    pub will_set: bool,
    pub did_set: bool,
}

impl DeclaredAccessors {
    /// How many read providers are spelled (`get`, `modifying get`, `ref`,
    /// `modifying ref`, or the `{ expr }` shorthand counted as `get`).
    pub fn read_providers(&self) -> usize {
        [self.get, self.modifying_get, self.ref_, self.modifying_ref]
            .iter()
            .filter(|b| **b)
            .count()
    }

    /// A `modifying` accessor is spelled.
    pub fn any_modifying(&self) -> bool {
        self.modifying_get || self.modifying_ref
    }

    /// `willSet` and/or `didSet` is spelled.
    pub fn any_observer(&self) -> bool {
        self.will_set || self.did_set
    }
}

/// Marker on the synthesized `NodeKind::Setter` of an observed stored field
/// (`var x: T = v { willSet { … } didSet { … } }`). The field stays stored;
/// this setter (`Valued` = the accessor block) runs `willSet`, stores
/// `newValue` directly, then runs `didSet`. Writes from outside route through
/// it; its own body and the container's initializers write the storage
/// directly (observers never fire during initialization).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ObserverSetter;

/// A field spelled `lazy`. When well-formed (an instance `var` of a
/// concrete type with a type and an `= expr` initializer, no accessors),
/// `cache` is its hidden stored `Optional` sibling (named `$name`, see
/// [`FieldClass::lazy_cache`]) and the field itself is computed: a
/// synthesized `modifying get` (`Valued` = the initializer expression) fills
/// the cache on first read, and a [`LazySetter`] child stores into it.
/// `cache` is `None` for a malformed `lazy` (E639 reports it; the field
/// builds as a plain stored field).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Lazy {
    pub cache: Option<Entity>,
}

/// Marker on the synthesized `NodeKind::Setter` of a `lazy var`: its body
/// stores `.Some(newValue)` into the cache.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LazySetter;

/// Marker on a Field/Subscript declared failable (`var first?: T`,
/// `subscript(i: Int64)? -> T`): the place may not exist. Reads produce
/// `Optional` of what the read provider yields, and assignment is rejected.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Failable;

/// Marker on a computed Field/Subscript declared `T throws E` (a property
/// with accessors, or any subscript): reads produce `Result[T, E]`, and,
/// like a [`Failable`] place, it has no `set` and can't be assigned. Its
/// `ref` / `mutating ref` lend `Result[&T, E]` / `Result[&mutating T, E]`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Throwing;

/// A place that may not exist: [`Failable`] (`?`) or [`Throwing`]
/// (`throws E`). Reads go through the accessor's effect-wrapped type, a
/// `&mutating` payload binder writes through its `mutating ref`, and it
/// can't be assigned (E214) or declare `set` (E637).
pub fn is_effectful_place(c: &impl crate::syntax::Components, entity: Entity) -> bool {
    c.component::<Failable>(entity).is_some() || c.component::<Throwing>(entity).is_some()
}

/// Has a body to lower — a handle to the body subtree: a `CodeBlock`, a
/// function's `= expr` (`FunctionBody`), a parameter default's `= expr`
/// (`DefaultValue`), or a field initializer `Expression`. Resolve it with
/// [`crate::syntax::valued_node`]; `kestrel-hir-lower`'s `LowerBody` lowers
/// it on demand. This is the one "has a body" marker — every body entity
/// carries it, and nothing else does.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Valued(pub SyntaxNodePtr);

impl Valued {
    /// The body's node in `root` (its file's tree).
    pub fn to_node(&self, root: &SyntaxNode) -> Option<SyntaxNode> {
        self.0.try_to_node(root)
    }
}

/// Marker: accessed through type, not instance.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Static;

/// Marker: accessed via call syntax on parent (`obj(key)`).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Subscript;

/// The enclosing type-level container (Struct, Enum, Extension, Protocol,
/// Module) for entities that sit more than one hop below it in the tree.
/// Set at build time on Setter entities (Setter → Subscript/Field → Container)
/// so downstream code doesn't need to walk parents and remember the extra hop.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct EnclosingContainer(pub Entity);

/// Whether a Field was declared with `var` (mutable) or `let` (read-only).
/// Captured at build time so downstream analyzers don't have to inspect
/// tokens. Only present on entities with NodeKind::Field.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FieldMutability {
    Var,
    Let,
}

/// Marker: this Field declares an accessor block (`{ get }`, `{ get set }`,
/// `{ get { … } }`, `{ ref { … } }`, …), bodyless or not. Set by the field
/// builder when the CST has PropertyAccessors.
///
/// This is the *accessor-shape* question (drives E413, E622, doc rendering).
/// It is NOT the storage question — a bodyless block on a concrete type
/// declares access to storage, not a replacement for it. For storage, read
/// [`FieldClass`]; never infer it from the absence of this marker.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Computed;

/// How a [`NodeKind::Field`] is backed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FieldBacking {
    /// Occupies storage — inline in the instance, or a global for `static` and
    /// module-level fields. A *bodyless* accessor block (`var b: Int { get set }`)
    /// on a concrete type is Stored: the block declares access, not a body.
    Stored,
    /// Backed by accessor bodies — a bodied `get`/`set`, the `{ expr }`
    /// shorthand, or a `ref`/`mutating ref` clause. Occupies no storage.
    Computed,
}

/// Which kind of container a [`NodeKind::Field`] is declared in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FieldOwner {
    /// A `struct` or `enum` — the only owner whose stored fields get a FieldIdx.
    Nominal,
    /// A `protocol`: a requirement to witness, never storage, whatever its backing.
    Protocol,
    /// An `extend` block.
    Extension,
    /// Module level. A module-level `var g = 0;` is a global *without* carrying
    /// [`Static`], which is why global-ness is `is_static || owner == Module`
    /// rather than a `Static` test.
    Module,
}

/// The storage classification of a [`NodeKind::Field`], computed once by the
/// field builder — the only code that inspects the accessor CST — and stored
/// rather than re-derived.
///
/// Downstream code must read this instead of reconstructing storage-ness from
/// the *absence* of [`Computed`]/[`Callable`]/[`Static`]. Classification by
/// absent marker is precisely what caused the F3 divergence: [`Computed`] is
/// set for any accessor block but [`Callable`] only for a bodied one, so
/// `!Callable` and `!Computed` disagreed and the layout, memberwise-init and
/// pattern-arity rosters drifted apart — silently, because struct construction
/// maps argument position to field index with no name check.
///
/// Use the helpers; do not match the fields ad hoc.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct FieldClass {
    pub backing: FieldBacking,
    pub owner: FieldOwner,
    /// The `static` modifier only. Orthogonal to `owner`.
    pub is_static: bool,
    /// The hidden `Optional` cache of a `lazy var` (see [`Lazy`]): stored,
    /// but never a memberwise-init parameter — every initializer starts it
    /// empty.
    pub lazy_cache: bool,
}

impl FieldClass {
    /// Occupies inline storage in an instance, i.e. gets a `FieldIdx` in the
    /// type's layout. THE storage test — layout, memberwise init, pattern
    /// arity, and the copy/drop folds must all agree with this and nothing else.
    pub fn is_stored_instance(&self) -> bool {
        self.backing == FieldBacking::Stored
            && !self.is_static
            && matches!(self.owner, FieldOwner::Nominal)
    }

    /// Stored instance storage the user declared: not a `lazy var`'s hidden
    /// cache. The roster of memberwise-init parameters, of the fields a
    /// struct pattern names, and (syntactically,
    /// `FieldDeclaration::is_declared_instance_storage`) of derived
    /// conformances. Layout and pattern indices still use
    /// [`Self::is_stored_instance`].
    pub fn is_declared_storage(&self) -> bool {
        self.is_stored_instance() && !self.lazy_cache
    }

    /// Backed by a `GlobalRef` rather than by instance storage.
    pub fn is_global_storage(&self) -> bool {
        self.backing == FieldBacking::Stored
            && (self.is_static || matches!(self.owner, FieldOwner::Module))
    }

    /// A protocol requirement: witness-dispatched, storage nowhere.
    pub fn is_protocol_requirement(&self) -> bool {
        matches!(self.owner, FieldOwner::Protocol)
    }
}

// ===== Generics =====

/// Entity IDs of type parameter children.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TypeParams(pub Vec<Entity>);

/// Marker: a type parameter desugared from a `some P` parameter. It is not
/// written in the declaration's `[...]`, so explicit type arguments at a
/// call site (`r.orElse[Int64](...)`) skip it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct OpaqueTypeParam;

/// Where clause constraints on generic parameters.
#[derive(Clone, Debug)]
pub struct WhereClause(pub Vec<WhereConstraint>);

/// A single constraint in a where clause.
#[derive(Clone, Debug)]
pub enum WhereConstraint {
    /// `T: Protocol` — subject conforms to protocols
    Bound {
        subject: AstType,
        protocols: Vec<AstType>,
        node: SyntaxNodePtr,
    },
    /// `T.Assoc == Concrete` — associated type equality
    Equality {
        lhs: AstType,
        rhs: AstType,
        node: SyntaxNodePtr,
    },
    /// `T: not Protocol` — negative conformance bound
    NegativeBound {
        subject: AstType,
        protocol: AstType,
        node: SyntaxNodePtr,
    },
    /// The signature half of a function-type bound (`some (A) -> R`): pins
    /// the subject's calling-protocol associated types, `T.Args = args` and
    /// `T.Result = result`. Desugared from the bound alongside a plain
    /// `Bound` on the calling protocol; it is an equality whose left sides
    /// are named by `@builtin` tag (`CallableArgs` / `CallableResult`), not
    /// by spelling.
    CallableSignature {
        subject: AstType,
        args: AstType,
        result: AstType,
        /// The function-type bound as written, for rendering it back.
        written: AstType,
        node: SyntaxNodePtr,
    },
}

// ===== Type relations =====

/// Conformance list (positive and negative protocol conformances).
#[derive(Clone, Debug)]
pub struct Conformances(pub Vec<ConformanceItem>);

/// A single conformance entry.
#[derive(Clone, Debug)]
pub enum ConformanceItem {
    /// `T: Protocol`. The flag is `T: unsafe Protocol`: the conformer
    /// vouches for an unsafe protocol's contract.
    Positive(AstType, SyntaxNodePtr, bool),
    /// `T: not Protocol`
    Negative(AstType, SyntaxNodePtr),
}

/// The type being extended by an extension declaration.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExtensionTarget(pub AstType);

/// Names the extension's target LHS *introduces* as type parameters —
/// `extend Pair[T, U]` → `["T", "U"]`, `extend Pair[Int64, U]` → `["U"]`,
/// `extend Int64` → `[]`. For a ref target `extend &T` the pointee is the
/// parameter position, so → `["T"]`.
///
/// The entities these names bind belong to the *target nominal*, not to the
/// extension, so an extension carries no `TypeParams` for them. This component
/// is the single record of which of the target's parameters the LHS actually
/// bound; without it, consumers either miss them entirely (E439's shadowing
/// walk) or over-approximate by taking every parameter the target declares
/// (which leaks `T` into `extend Box[Int64]` bodies).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExtensionLhsParamNames(pub Vec<String>);

/// On an extension written on one of its own params, `extend[T, R] R: P[T]
/// where R: Q`: the param's name, `R`. The builder retargets such an
/// extension at `Q` (it is the blanket conformance `extend[T] Q: P[T]`), and
/// `R` names that extension's `Self` (`kestrel_name_res::is_self_name`).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExtensionSelfAlias(pub String);

/// Candidate type parameters a NESTED position of an extension's target
/// introduces: `X` in `extend Box[W[X]]`, `A`/`B` in `extend Box[(A, B)]`.
/// A pattern parameter binds by matching the receiver's arg against the
/// written pattern, not positionally against a target parameter.
///
/// These are only CANDIDATES: the builder can't tell `X` (a new parameter)
/// from `Int64` (a type) in `extend Box[W[Int64]]`. Name resolution keeps
/// the ones that resolve to no type (`ExtensionPatternParams`), the same
/// rule a structural target's elements use. They are `TypeParameter`
/// children of the extension but deliberately NOT in its `TypeParams`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExtensionPatternCandidates(pub Vec<Entity>);

/// On a TypeAlias declared as `type Protocol.Assoc = T` — the qualifying
/// protocol path. Absence means the alias is unqualified (`type Assoc = T`).
/// Captured at build time so analyzers can resolve the protocol entity via
/// ResolveTypePath instead of walking CST tokens.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct QualifiedTarget(pub AstType);

// ===== Derives =====

/// On the file entity of the source one `@derive(...)` expanded to (see
/// `crate::derive`). The file has a `FileSyntax` but no `SourceText`: it is
/// never shown. Its declarations are owned by `origin` (unbuilding `origin`
/// removes them), and diagnostics inside it are reported at `attr_span`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DerivedFile {
    pub origin: Entity,
    /// The declaration carrying the `@derive`.
    pub site: Entity,
    /// The whole attribute, `@` to `)`.
    pub attr_span: Span,
}

/// On an extension `@derive` generated: `extend S: P { <witnesses> }`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DerivedFrom {
    /// The declaration carrying the `@derive` (the type, or an extension of it).
    pub site: Entity,
    /// The type whose fields the witnesses read. Code in the extension sees
    /// the type's private members as if written inside it.
    pub ty: Entity,
    /// The protocol path as written in `@derive(...)`.
    pub protocol: Vec<String>,
}

// ===== Modifiers =====

/// Marker: enum has indirect representation.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct IsIndirect;

/// Marker: `unsafe` was written on this declaration (or it is an unsafe
/// `lang` intrinsic). Read through [`crate::unsafety::UnsafetyOf`], which
/// also covers `@extern` functions; on a protocol it means conformances must
/// be written `unsafe P` (see [`crate::unsafety::is_unsafe_protocol`]).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct IsUnsafe;

/// Marker: the seeded `lang` module. THE way to find it — never by its name,
/// which a user module could share.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LangModule;

/// Which compiler-known type a seeded `lang` entity is. Set once by
/// `seed_lang_module`; every site that maps a `lang` entity to its structural
/// or primitive type reads this instead of the entity's spelling.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum LangType {
    I1,
    I8,
    I16,
    I32,
    I64,
    F16,
    F32,
    F64,
    Str,
    Ptr,
    Slice,
    /// Synthetic `()` extension target.
    Unit,
    /// Synthetic `!` extension target.
    Never,
    /// Synthetic `&T` / `&mutating T` extension target.
    Ref {
        mutating: bool,
    },
    /// Synthetic `(A, B, …)` extension target of this arity (≥ 2).
    Tuple(usize),
    /// Synthetic function-type extension target: `kind (P0, …) -> R` of this
    /// arity. Bit `i` of `borrowed` marks parameter `i` borrowed (`&Pi`);
    /// every other parameter takes the default (owned) convention. Type
    /// params are the parameters then the result, so `extend (A) -> R:
    /// Callable` binds `A` and `R` positionally. A `mutating` parameter has
    /// no target.
    Function {
        kind: kestrel_ast::FnTypeKind,
        arity: usize,
        borrowed: u8,
    },
}

impl LangType {
    /// The function-type target for `kind` with these parameter
    /// conventions, `None` when one is `mutating` (no target exists).
    pub fn function(
        kind: kestrel_ast::FnTypeKind,
        conventions: &[kestrel_ast::ParamConvention],
    ) -> Option<LangType> {
        let mut borrowed = 0u8;
        for (i, c) in conventions.iter().enumerate() {
            match c {
                kestrel_ast::ParamConvention::Consuming => {},
                kestrel_ast::ParamConvention::Borrow if i < 8 => borrowed |= 1 << i,
                _ => return None,
            }
        }
        Some(LangType::Function {
            kind,
            arity: conventions.len(),
            borrowed,
        })
    }

    /// The parameter conventions a function-type target stands for (see
    /// [`LangType::function`]); empty for any other target.
    pub fn function_conventions(self) -> Vec<kestrel_ast::ParamConvention> {
        let LangType::Function {
            arity, borrowed, ..
        } = self
        else {
            return Vec::new();
        };
        (0..arity)
            .map(|i| {
                if i < 8 && borrowed & (1 << i) != 0 {
                    kestrel_ast::ParamConvention::Borrow
                } else {
                    kestrel_ast::ParamConvention::Consuming
                }
            })
            .collect()
    }
}

impl LangType {
    /// The entity's name in the `lang` module (`lang.i64`, `lang.&`, …).
    pub fn name(self) -> String {
        let fixed = match self {
            LangType::I1 => "i1",
            LangType::I8 => "i8",
            LangType::I16 => "i16",
            LangType::I32 => "i32",
            LangType::I64 => "i64",
            LangType::F16 => "f16",
            LangType::F32 => "f32",
            LangType::F64 => "f64",
            LangType::Str => "str",
            LangType::Ptr => "ptr",
            LangType::Slice => "slice",
            LangType::Unit => "()",
            LangType::Never => "!",
            LangType::Ref { mutating: false } => "&",
            LangType::Ref { mutating: true } => "&mutating",
            LangType::Tuple(arity) => return crate::lang_module::lang_tuple_name(arity),
            LangType::Function {
                kind,
                arity,
                borrowed,
            } => {
                return crate::lang_module::lang_function_name(kind, arity, borrowed);
            },
        };
        fixed.to_string()
    }
}

/// Marker: this is a compiler-intrinsic entity (lang module type or function).
/// Codegen handles these specially — they don't have real bodies or layouts.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Intrinsic;

// ===== Metadata =====

/// Attributes on a declaration (e.g. `@inline`, `@deprecated`), as written.
///
/// This is the raw syntax and the only stored form. Typed values come from
/// the `AttrsOf` query (`crate::attrs`), which is the one place argument text
/// is interpreted.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Attributes(pub Vec<AstAttribute>);

/// A single attribute (e.g. `@inline(.Always)`).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct AstAttribute {
    pub name: String,
    pub args: Vec<AstAttributeArg>,
    /// Span of the attribute's name token.
    pub span: Span,
}

/// A single argument within an attribute: `label: value` or `value`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct AstAttributeArg {
    pub label: Option<String>,
    /// Span of the label token, when there is one.
    pub label_span: Option<Span>,
    pub value: AttrLiteral,
    /// Span of the whole argument (label and value).
    pub span: Span,
}

/// The syntactic shape of an attribute argument's value. Literal text is kept
/// raw (a string keeps its quotes and escapes); `crate::attrs` decodes it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum AttrLiteral {
    /// A string literal, as written (with quotes).
    Str(String),
    /// An integer literal, as written.
    Int(String),
    /// A float literal, as written.
    Float(String),
    Bool(bool),
    /// An implicit member `.Name`: the name, no dot.
    Case(String),
    /// A dotted path `a.b.C`.
    Path(Vec<String>),
    /// Nothing parseable (the parser already reported it).
    Missing,
}

impl AttrLiteral {
    /// The value as it reads in source, for diagnostics.
    pub fn display(&self) -> String {
        match self {
            AttrLiteral::Str(s) | AttrLiteral::Int(s) | AttrLiteral::Float(s) => s.clone(),
            AttrLiteral::Bool(b) => b.to_string(),
            AttrLiteral::Case(c) => format!(".{c}"),
            AttrLiteral::Path(p) => p.join("."),
            AttrLiteral::Missing => String::new(),
        }
    }
}

/// Documentation comment text.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Documentation(pub String);

/// Marker: this ParamDefault entity's expression references a sibling parameter.
/// Stores the referenced parameter name for diagnostic messages.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DefaultReferencesParam(pub String);

// ===== Import-specific =====

/// Module path for an import declaration.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ModulePath(pub Vec<String>);

/// Alias for a module import (`import Foo as Bar`).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ImportAlias(pub String);

/// Specific items imported from a module.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ImportItems(pub Vec<ImportItem>);

/// A single item from a selective import.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ImportItem {
    pub name: String,
    pub alias: Option<String>,
}

// ===== Compilation target =====

/// The compilation target, used here for `@platform` filtering. Defined in
/// `kestrel-target` so every stage shares one target.
pub use kestrel_target::{Os, TargetConfig};
