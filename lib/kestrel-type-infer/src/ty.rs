//! Type representation for inference.
//!
//! All types during inference are `TyVar` — indices into a flat `Vec<TySlot>`.
//! This eliminates HashMap-based registries and substitution chains.

use kestrel_hecs::Entity;

/// Index into `InferCtx::types`. Cheap to copy.
#[derive(Copy, Clone, Eq, PartialEq, Hash, Debug)]
pub struct TyVar(pub(crate) u32);

/// State of a type variable.
#[derive(Clone, Debug)]
pub enum TySlot {
    /// Fresh, unconstrained. May have a literal marker.
    Unresolved { literal: Option<LiteralKind> },

    /// Redirects to another TyVar (unification link).
    Redirect(TyVar),

    /// Bound to a concrete type.
    Resolved(TyKind),
}

/// Concrete type representation used by the solver.
///
/// The `Named`-style variants are split by category so that consumers can't
/// silently forget to disambiguate via NodeKind lookups. Abstract associated
/// types carry their receiver explicitly via `AssocProjection`.
#[derive(Clone, Debug)]
pub enum TyKind {
    /// Struct type (includes Optional, Array, Dictionary, Result sugar targets).
    Struct { entity: Entity, args: Vec<TyVar> },

    /// Enum type.
    Enum { entity: Entity, args: Vec<TyVar> },

    /// Protocol type (used as a bound or, eventually, as an existential).
    Protocol { entity: Entity, args: Vec<TyVar> },

    /// Abstract `Self` inside `extend P` / `protocol P { ... }`. Behaves like
    /// `Protocol(P)` for associated-type lookup and conformance but preserves
    /// the "this is Self" identity through inference output so MIR receives
    /// `MirTy::SelfType` and monomorphization substitutes with the caller's
    /// concrete self type. Without this, `Self` leaked as `Named(P)` into call-
    /// site type-args and broke per-concrete-I generic adapter layouts.
    SelfType { entity: Entity },

    /// Reducible alias reference. The solver equates it to the substituted
    /// definition (and emits bound obligations) via the `Reduce` constraint.
    /// An AliasUse without a concrete `TypeAnnotation` (i.e. an abstract
    /// associated type referenced without a known base) stays as TypeAlias
    /// and is resolved via protocol-bound lookup.
    TypeAlias { entity: Entity, args: Vec<TyVar> },

    /// Tuple type.
    Tuple(Vec<TyVar>),

    /// Function type: (params) → return. `conventions` is parallel to `params`
    /// (a `mutating` closure/function param is `MutBorrow`, else `Consuming`).
    /// `kind` is the whole-type closure tier (`escaping (T) -> R`) and is
    /// orthogonal to the per-param `conventions`; `unify` requires it to be
    /// EQUAL (the directional passing table lives in `solve_coerce`), except
    /// for bare function values registered in `InferCtx::kind_flex`, which
    /// adopt the other side's kind.
    Function {
        kind: kestrel_ast::FnTypeKind,
        params: Vec<TyVar>,
        conventions: Vec<kestrel_ast::ParamConvention>,
        ret: TyVar,
    },

    /// A closure literal's own concrete type (closure-types design,
    /// "Closure literal types"): each literal is a distinct type, named by
    /// its site (`owner` body + `expr`). `sig` is the `TyKind::Function` it
    /// is called as (inline, so the resolver can read its shape), whose
    /// `kind` is the calling tier its holder asked for (`Normal`, `Mutating`
    /// or `Consuming`). `owned`: the environment holds its captures by value
    /// (a `some` return, a `some consuming` param) instead of viewing the
    /// frame. Only a `some` destination creates one.
    Closure {
        owner: Entity,
        expr: kestrel_hir::body::HirExprId,
        sig: Box<TyKind>,
        owned: bool,
    },

    /// Type parameter from a generic declaration.
    Param { entity: Entity },

    /// Abstract associated-type projection: `base.assoc`.
    /// Used when the receiver is known at HIR construction time (e.g. `T.Item`,
    /// `Self.Output`, nested `T.Iter.Item`). Member resolution consults the
    /// receiver's bounds via `base`.
    AssocProjection { base: TyVar, assoc: Entity },

    /// Bottom type — diverging control flow (break, return, loop).
    /// Unifies with anything.
    Never,

    /// The raw existential `any P and Q` (the payload of a box): bounds in
    /// canonical order, with their type args, and the associated types the
    /// existential pins (`Item = Int64`). Unsized; never `Copyable`.
    RawExistential {
        bounds: Vec<(Entity, Vec<TyVar>)>,
        bindings: Vec<(Entity, TyVar)>,
    },

    /// Opaque return type: `some P`. Callers see only the protocol bounds;
    /// the concrete type is hidden. Created at call sites for functions with
    /// opaque return types. Never created inside the defining body.
    /// `not_copyable` mirrors an `and not Copyable` negative bound on the
    /// origin's annotation: the value must be treated as move-only.
    Opaque {
        origin: Entity,
        bounds: Vec<(Entity, Vec<TyVar>)>,
        /// Associated types the annotation pins, as for `RawExistential`:
        /// `some (A) -> R` is `some Callable` with `Args = (A,)`,
        /// `Result = R`, so callers can type `f(x)`.
        bindings: Vec<(Entity, TyVar)>,
        origin_args: Vec<TyVar>,
        index: u32,
        not_copyable: bool,
    },

    /// Second-class reference `&T` / `&mutating T` (stage 1). Legal ONLY as
    /// a return type and, transiently, as a call result's expression type —
    /// member dispatch peels it (transparent place), value contexts decay to
    /// the pointee, and `validate_ref_placement` rejects everything else
    /// (nested in args E492, function types E491).
    Ref { pointee: TyVar, mutating: bool },

    /// Error poison — only created after a diagnostic is emitted.
    /// Unifies with anything silently, preventing cascading errors.
    Error,
}

impl TyKind {
    /// Entity associated with nominal types (Struct/Enum/Protocol/TypeAlias/Param).
    /// Returns None for Tuple/Function/AssocProjection/Never/Error.
    pub fn entity(&self) -> Option<Entity> {
        match self {
            TyKind::Struct { entity, .. }
            | TyKind::Enum { entity, .. }
            | TyKind::Protocol { entity, .. }
            | TyKind::TypeAlias { entity, .. } => Some(*entity),
            TyKind::Param { entity } | TyKind::SelfType { entity } => Some(*entity),
            _ => None,
        }
    }

    /// The params and result of a `Function`, or of a `Closure`'s signature.
    pub fn fn_parts(&self) -> Option<(&[TyVar], TyVar)> {
        match self {
            TyKind::Function { params, ret, .. } => Some((params, *ret)),
            TyKind::Closure { sig, .. } => sig.fn_parts(),
            _ => None,
        }
    }

    /// Type arguments for parameterized nominal types.
    /// Empty slice for variants that don't carry args.
    pub fn args(&self) -> &[TyVar] {
        match self {
            TyKind::Struct { args, .. }
            | TyKind::Enum { args, .. }
            | TyKind::Protocol { args, .. }
            | TyKind::TypeAlias { args, .. } => args,
            _ => &[],
        }
    }

    /// True for Struct/Enum/Protocol (has a direct, statically known member table).
    pub fn is_nominal_concrete(&self) -> bool {
        matches!(
            self,
            TyKind::Struct { .. } | TyKind::Enum { .. } | TyKind::Protocol { .. }
        )
    }

    /// True for TypeAlias variants.
    pub fn is_type_alias(&self) -> bool {
        matches!(self, TyKind::TypeAlias { .. })
    }
}

/// Literal kind marker on unresolved TyVars.
/// Controls which `ExpressibleBy*` protocol is required for unification
/// and which default type alias is applied when unconstrained.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub enum LiteralKind {
    Integer,
    Float,
    String,
    Bool,
    Char,
    Null,
    /// Array literal — default: `@builtin(.DefaultArrayLiteralType)[_]`
    Array,
    /// Dictionary literal — default: `@builtin(.DefaultDictionaryLiteralType)[_, _]`
    Dictionary,
    /// Interpolated string literal (the `init(interpolation:)` result) —
    /// default: `@builtin(.DefaultStringLiteralType)`; protocol:
    /// `@builtin(.ExpressibleByStringInterpolation)`
    StringInterpolation,
}
