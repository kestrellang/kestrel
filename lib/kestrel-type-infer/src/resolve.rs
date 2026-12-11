//! Type resolver trait and world implementation.
//!
//! `TypeResolver` abstracts world queries for testability. The solver
//! depends on this trait, not on concrete `QueryContext`. `WorldResolver`
//! is the real implementation; tests can provide mocks.

use kestrel_ast_builder::arg_binding::{BindArg, BindParam, binds};
use kestrel_ast_builder::{
    AstType, Callable, ConformanceItem, Conformances, Gettable, Name, NodeKind, Settable, Static,
    TypeParams, Vis,
};
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::Builtin;
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::{
    LowerCallableReturnType, LowerCallableTypes, LowerExtensionTargetTypeArgs, LowerTypeAnnotation,
};
use kestrel_name_res::{
    ConformingProtocols, ResolveBuiltin, TypeMemberSource, TypeMembersByName,
    expand_protocol_closure_in_place,
};
use kestrel_semantics::{
    CopyRequirement, CopySemantics, IsBuiltinProtocol, NominalCopySemantics, NominalStaticness,
    StaticRequirement, Staticness, TypeParamCopyRequirement, TypeParamStaticRequirement,
};
use kestrel_span::Span;

use crate::ty::{TyKind, TyVar};

/// Result of resolving a member on a type.
#[derive(Clone, Debug)]
pub struct MemberResolution {
    /// The resolved entity (function, field, getter, etc.)
    pub entity: Entity,
    /// Type parameters of the member (to be instantiated with fresh TyVars).
    pub type_params: Vec<Entity>,
    /// Parameter types (with type param placeholders as `HirTy::Param`).
    pub param_types: Vec<ParamInfo>,
    /// Return type (with type param placeholders).
    pub return_type: HirTy,
    /// Where clauses on this member.
    pub where_clauses: Vec<WhereClause>,
    /// What kind of member this is.
    pub kind: MemberKind,
    /// The entity that `Self` resolves to in the member's scope.
    /// For protocol extension methods, this is the protocol entity.
    /// The solver substitutes this with the actual receiver type.
    pub self_type: Option<Entity>,
    /// Set when resolved through a protocol conformance rather than directly.
    /// The solver emits a Conforms constraint to validate the receiver
    /// conforms to this protocol with the inferred type args.
    pub via_protocol: Option<Entity>,
    /// Type arguments applied to the protocol in the where clause (e.g., `[lang.i64]`
    /// for `F: Factory[lang.i64]`). Used to substitute protocol type params
    /// in the method's return type and parameter types.
    pub protocol_type_args: Vec<HirTy>,
    /// The extension entity this member was resolved from (if any).
    /// Used by the solver to check type arg compatibility and where clause satisfaction.
    pub from_extension: Option<Entity>,
}

/// Info about a member's parameter, for overload resolution.
#[derive(Clone, Debug)]
pub struct ParamInfo {
    pub label: Option<String>,
    /// The internal (body) name, for diagnostics.
    pub name: String,
    pub ty: HirTy,
    pub has_default: bool,
    /// `AstParam::takes_closure`: a trailing closure may fill it.
    pub takes_closure: bool,
    /// Borrowed (`Some(false)`), mutably borrowed (`Some(true)`) or
    /// `consuming` (`None`): `AstParam::view`. A borrowed param's argument
    /// may peel through `Indirection`.
    pub view: Option<bool>,
}

/// What kind of member was resolved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MemberKind {
    Field { mutable: bool },
    Method,
    ComputedProperty { has_setter: bool },
    Subscript,
    Init,
}

/// Error from member resolution.
#[derive(Clone, Debug)]
pub enum MemberError {
    NotFound,
    /// Ambiguous candidates, ranked by extension specificity (most specific first).
    /// Each entry: (candidate_entity, from_extension, specificity).
    /// Direct members have specificity 0. Higher specificity = more concrete
    /// extension type args. The solver picks uniquely-top-specificity candidates
    /// after filtering by compatibility; ties at the top become AmbiguousMember.
    Ambiguous(Vec<(Entity, Option<Entity>, usize)>),
    /// Member exists but is not visible from the requesting context. Carries
    /// the offending entity and its declared visibility so the diagnostic can
    /// report which access modifier blocks the access.
    NotVisible {
        candidate: Entity,
        visibility: Vis,
    },
    /// Member exists but is static — cannot be called on an instance.
    IsStatic {
        candidate: Entity,
    },
}

/// Result of resolving an associated type.
#[derive(Clone, Debug)]
pub struct AssociatedTypeResolution {
    /// The concrete type this associated type resolves to.
    pub resolved: HirTy,
    /// The extension that supplied this binding, if any.
    /// Set when an `extend ConcreteType: Proto[FreeParams]` block introduces
    /// the binding — `solve_associated` reads this to substitute the
    /// extension's free TypeParams with the call-site's protocol args.
    /// `None` when resolved directly off the type, off a protocol's abstract
    /// declaration, or off where-clause bounds.
    pub source_extension: Option<Entity>,
}

/// What a where-clause bound is *about* (decision D7).
///
/// One type for every spelling, so no code path can hold a subject whose
/// receiver it has silently dropped. Nests to arbitrary depth: `T.Iter.Item`
/// is `Projection { base: Projection { base: Param(T), assoc: Iter }, assoc: Item }`.
///
/// Invariant: a `Projection` chain always bottoms out at `Param` or
/// `SelfType`; there is no baseless projection. Keeping the base is what stops
/// a method returning `T.Assoc` from resolving to a bare `Param(Assoc)` that
/// leaks past monomorphization (#184).
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub enum WhereSubject {
    /// `T`
    Param(Entity),
    /// The `Self` position. NOT collapsed to the enclosing entity: in a
    /// protocol extension `Self` is the *conformer*, resolved per-conformance,
    /// so pinning it to the protocol entity is receiver loss one level up.
    ///
    /// Payload-free on purpose (D8, `docs/fragility/G14-G17/decisions.md`):
    /// there is no entity that is correct here, and a "compatibility" field
    /// holding the enclosing one would be a known-false value stored where
    /// people look for the truth. A reader that wants a type for `Self` gets it
    /// from the **receiver it is judging** — see `conformance::subject_type`,
    /// the reference implementation. A reader with no receiver in hand (the
    /// entailment checker, the call-site emitters) cannot answer, and must
    /// **permit**: that is the conservative contract for abstract positions.
    SelfType,
    /// `<base>.<assoc>`, to any depth.
    Projection {
        base: Box<WhereSubject>,
        assoc: Entity,
    },
}

impl WhereSubject {
    /// Read an equality clause's subject as one of the two shapes
    /// `WhereClausesOf` produces. `None` for any other shape (a `Self` root, a
    /// deeper chain) — no producer emits one today, and a reader that meets it
    /// must skip, i.e. permit.
    pub(crate) fn equality_lhs(&self) -> Option<EqualityLhs> {
        match self {
            WhereSubject::Param(e) => Some(EqualityLhs::Direct(*e)),
            WhereSubject::Projection { base, assoc } => match **base {
                WhereSubject::Param(root) => Some(EqualityLhs::Assoc {
                    root,
                    assoc: *assoc,
                }),
                _ => None,
            },
            WhereSubject::SelfType => None,
        }
    }

    /// The subject entity iff this is a bare `Param` — the exact set of
    /// subjects the pre-D7 `WhereClause::Bound { param }` could hold.
    ///
    /// Every site that used to destructure `param` goes through this, so
    /// "projections are skipped here" is one grep rather than twenty match
    /// arms. A `None` return is a projection or a `Self`-rooted subject; both
    /// mean "this site cannot name the subject", which must **permit**.
    pub fn as_param(&self) -> Option<Entity> {
        match self {
            WhereSubject::Param(e) => Some(*e),
            _ => None,
        }
    }

    /// The entity this subject is finally *about*: the param itself, or a
    /// projection's last associated type (`T.Iter.Item` → `Item`). `None` for
    /// `Self`, which names a position, not an entity.
    pub fn tail(&self) -> Option<Entity> {
        match self {
            WhereSubject::Param(e) | WhereSubject::Projection { assoc: e, .. } => Some(*e),
            WhereSubject::SelfType => None,
        }
    }

    /// Flatten to `(root type parameter, then each projected alias)` — the
    /// receiver spine. `T` is `[T]`, `T.Item` is `[T, Item]`, `T.Iter.Item` is
    /// `[T, Iter, Item]`.
    ///
    /// `None` for anything with no nameable root — a `Self`-rooted chain, whose
    /// root is a position rather than an entity. Callers must read `None` as
    /// "cannot compare", never as "different".
    ///
    /// The same flattening applied to a `TyKind::AssocProjection` chain yields
    /// a directly comparable spine; that is the one bridge between the
    /// declaration world and the inference world in `assoc_projection_base_admits`.
    pub fn spine(&self) -> Option<Vec<Entity>> {
        match self {
            WhereSubject::Param(e) => Some(vec![*e]),
            WhereSubject::SelfType => None,
            WhereSubject::Projection { base, assoc } => {
                let mut spine = base.spine()?;
                spine.push(*assoc);
                Some(spine)
            },
        }
    }
}

/// What receiver a where-clause subject names, relative to one alias entity.
/// See [`subject_receiver_of`].
enum SubjectReceiver {
    /// The subject is about some other type — ignore it.
    NotThisAlias,
    /// The subject is about this alias but names no receiver we can compare
    /// (a bare `Item`, or a `Self`-rooted chain). Conservatively permits.
    Unnamed,
    /// The subject is `<spine>.<alias>`.
    Spine(Vec<Entity>),
}

/// Classify a where-clause subject against the alias a projection is asking
/// about. `where A.Item: Show` seen from a query about `Producer.Item` yields
/// `Spine([A])`; `where Item: Show` inside `protocol Producer` yields
/// `Unnamed`; `where T: Copyable` yields `NotThisAlias`.
fn subject_receiver_of(subject: &WhereSubject, assoc: Entity) -> SubjectReceiver {
    match subject {
        // A bare-assoc subject: `where Item: Show` in a scope where `Item`
        // resolves to the alias. No receiver written, so no receiver to check.
        WhereSubject::Param(e) if *e == assoc => SubjectReceiver::Unnamed,
        WhereSubject::Projection { base, assoc: a } if *a == assoc => match base.spine() {
            Some(spine) => SubjectReceiver::Spine(spine),
            None => SubjectReceiver::Unnamed,
        },
        _ => SubjectReceiver::NotThisAlias,
    }
}

/// The receiver spine of a projection base written as a type (`U` in
/// `T.A = U.A`, `U.Iter` in `T.A = U.Iter.A`) — the HIR twin of
/// [`WhereSubject::spine`].
fn hir_spine(ty: &HirTy) -> Option<Vec<Entity>> {
    match ty {
        HirTy::Param(e, _) => Some(vec![*e]),
        HirTy::AssocProjection { base, assoc, .. } => {
            let mut spine = hir_spine(base)?;
            spine.push(*assoc);
            Some(spine)
        },
        _ => None,
    }
}

/// Where clause on a declaration.
#[derive(Clone, Debug, Hash)]
pub enum WhereClause {
    /// `T: Protocol`, `T: Protocol[Args]`, or `T.Assoc: Protocol` — the
    /// subject carries its own shape, so a projection is the *same* arm as a
    /// bare param rather than a sibling variant readers can forget to handle.
    Bound {
        subject: WhereSubject,
        protocol: Entity,
        /// Type arguments applied to the protocol (e.g., `[lang.i64]` in `Factory[lang.i64]`).
        /// Empty for non-generic protocols.
        protocol_type_args: Vec<HirTy>,
    },
    /// `T.Item = SomeType` or `V = Array[E]`. The subject is the same
    /// `WhereSubject` a bound carries, so the assoc is an **entity**, never a
    /// name string (D7's deferred fold, G25 step 3). `WhereClausesOf` produces
    /// exactly two shapes, read through [`WhereSubject::equality_lhs`].
    Equality { subject: WhereSubject, rhs: HirTy },
    /// `T: not P` — a relaxation of an implicit marker bound (Copyable,
    /// Static, Sized): `T` *may* lack `P`. Never a requirement, so the
    /// entailment kernel has no goal for it; lowered to MIR's
    /// `NotImplements` so copy and drop behavior know `T` may lack `P`.
    NotBound {
        subject: WhereSubject,
        protocol: Entity,
    },
}

/// The source name of an associated-type entity. The `Associated` constraint
/// is name-keyed, so an equality clause's assoc entity is spelled back out
/// here, at the one place a consumer needs the string.
pub(crate) fn assoc_name(qctx: &kestrel_hecs::QueryContext<'_>, assoc: Entity) -> String {
    qctx.get::<kestrel_ast_builder::Name>(assoc)
        .map(|n| n.0.clone())
        .unwrap_or_default()
}

/// The two left-hand shapes an [`WhereClause::Equality`] is produced in.
#[derive(Clone, Copy, Debug)]
pub(crate) enum EqualityLhs {
    /// `root.assoc = X` — the former `TypeEquality`. `root` is a type
    /// parameter or an associated-type alias (`TargetIterator.Item`).
    Assoc { root: Entity, assoc: Entity },
    /// `V = X` — the former `DirectEquality`.
    Direct(Entity),
}

/// Slim trait abstracting world queries for testability.
pub trait TypeResolver {
    /// Resolve a member on a type by name and arguments.
    fn resolve_member(
        &self,
        receiver_ty: &TyKind,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError>;

    /// Resolve a static member on a type (e.g., Result.fromResidual).
    /// Like resolve_member but searches static methods instead of instance ones.
    ///
    /// `is_call` separates `T.zero` (a property read) from `T.zero()` when a
    /// type has both a `static var zero` and a `static func zero()`.
    ///
    /// `extension_applies` answers whether a type extension's target type
    /// args admit the receiver (`extend Wrap[Bool, Bool]` does not admit
    /// `Wrap[String, String]`). Candidates are keyed on the type entity, so
    /// only the solver — which can see the receiver's args — can tell.
    fn resolve_static_member(
        &self,
        receiver_ty: &TyKind,
        name: &str,
        args: &[crate::constraint::CallArg],
        is_call: bool,
        extension_applies: &dyn Fn(Entity) -> bool,
    ) -> Result<MemberResolution, MemberError> {
        let _ = (receiver_ty, name, args, is_call, extension_applies);
        Err(MemberError::NotFound)
    }

    /// Check if a concrete type conforms to a protocol.
    fn conforms_to(&self, ty: &TyKind, protocol: Entity) -> bool;

    /// The entity a receiver's members live on, plus the arguments for that
    /// entity's type params — THE pair member lookup and substitution share,
    /// so they can never disagree. Nominal types answer themselves; the
    /// world resolver also maps structural types to their `lang` entities.
    fn entity_and_args(&self, ty: &TyKind) -> Option<(Entity, Vec<TyVar>)> {
        ty.entity().map(|e| (e, ty.args().to_vec()))
    }

    /// G17 — the base-aware half of [`Self::conforms_to`]'s
    /// `TyKind::AssocProjection` answer.
    ///
    /// `conforms_to` answers *declares-only* for a projection: it collects the
    /// bounds filed against the alias **entity** and never asks which receiver
    /// the projection is rooted at, so `where A.Item: Show` — recorded under
    /// the entity `Producer.Item` — is handed to `B.Item` as well. This asks
    /// the question the arm cannot: does a clause that could have produced
    /// that grant actually name *this* receiver?
    ///
    /// `base_spine` is the query's base flattened to `(root type parameter,
    /// then each projected alias)`; `[B]` for `B.Item`, `[T, Iter]` for
    /// `T.Iter.Item`. The caller computes it because only an `InferCtx` can
    /// resolve a `TyVar`.
    ///
    /// **Permits unless it can prove otherwise** — the same conservative
    /// contract the rest of this module keeps for abstract positions. The
    /// default impl permits outright, so a resolver that models no where
    /// clauses (the solver's test stubs) answers exactly as before.
    fn assoc_projection_base_admits(
        &self,
        assoc: Entity,
        protocol: Entity,
        base_spine: &[Entity],
    ) -> bool {
        let _ = (assoc, protocol, base_spine);
        true
    }

    /// G17 S4 — [`Self::resolve_member`] for a caller that can also name the
    /// receiver's base. The member-lookup twin of
    /// [`Self::assoc_projection_base_admits`]: a `TyKind::AssocProjection`
    /// receiver's bound search otherwise collects every bound filed against
    /// the alias **entity**, so `where A.Item: Show` hands `show()` to
    /// `B.Item`. `base_spine` is the same flattened base that method takes;
    /// `None` means "cannot compare" and permits.
    ///
    /// The default ignores the spine, so a resolver that models no where
    /// clauses answers exactly as `resolve_member` does.
    fn resolve_member_with_base(
        &self,
        receiver_ty: &TyKind,
        base_spine: Option<&[Entity]>,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let _ = base_spine;
        self.resolve_member(receiver_ty, name, args)
    }

    /// Resolve an associated type on a container (e.g., Array[Int].Element → Int).
    fn resolve_associated_type(
        &self,
        container: &TyKind,
        name: &str,
    ) -> Option<AssociatedTypeResolution>;

    /// [`Self::resolve_associated_type`] for a caller that holds the
    /// associated type's **entity** (G29 — `AssocKey::Entity`). On an abstract
    /// container the answer is that requirement, never a same-named one
    /// reached first through another bound. `name` is the entity's spelling,
    /// which is how a *concrete* conformer's binding witnesses a requirement.
    ///
    /// The default answers by name, for resolvers that model no protocols.
    fn resolve_associated_type_by_entity(
        &self,
        container: &TyKind,
        assoc: Entity,
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        let _ = assoc;
        self.resolve_associated_type(container, name)
    }

    /// Look up a builtin entity by language feature.
    fn builtin(&self, feature: Builtin) -> Option<Entity>;

    // Note: where clauses are not exposed on this trait. Callers use
    // `crate::where_clauses::WhereClausesOf { entity, root }` directly —
    // that query resolves names in the entity's own scope, avoiding the
    // "ambient owner" leak that motivated this design.

    /// Build a MemberResolution for a specific known member entity.
    /// Used by the solver when picking from ranked ambiguous candidates.
    fn resolve_single_member(
        &self,
        receiver_ty: &TyKind,
        member: Entity,
    ) -> Result<MemberResolution, MemberError>;

    /// Can `to` be built from a value via FromValue promotion? Returns the
    /// `FromValue.from` REQUIREMENT when `to` conforms; the caller checks the
    /// source against the conformance's `Output` arg.
    fn check_promotion(&self, from: &TyKind, to: &TyKind) -> Option<Entity>;
}

// ===== WorldResolver: real implementation over QueryContext =====

/// Implements TypeResolver using the ECS world.
///
/// `body_owner` is the body being inferred — the name-resolution context for
/// things like member lookups and variable references. It is deliberately
/// named with the `body_` prefix so it's obvious at the call site that any
/// reference to it ties the lookup to "wherever this method call is written",
/// not to a type-declaration scope. Type-declaration-scoped resolution (e.g.
/// where clauses) must NOT use `body_owner` — use the `WhereClausesOf` query
/// (or pass the target entity explicitly) so resolution is stable regardless
/// of which body triggered it.
pub struct WorldResolver<'a> {
    pub ctx: &'a QueryContext<'a>,
    pub root: Entity,
    pub body_owner: Entity,
}

impl TypeResolver for WorldResolver<'_> {
    fn resolve_member(
        &self,
        receiver_ty: &TyKind,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let found = self.resolve_member_nominal(receiver_ty, name, args);
        // A protocol's abstract `Self` also sees its parents' requirements,
        // which the nominal lookup (children + extensions) does not list.
        match receiver_ty {
            TyKind::SelfType { entity }
                if matches!(found, Err(MemberError::NotFound))
                    && self.ctx.get::<NodeKind>(*entity) == Some(&NodeKind::Protocol) =>
            {
                self.resolve_protocol_self_member(*entity, name, args)
            },
            _ => found,
        }
    }

    fn resolve_single_member(
        &self,
        _receiver_ty: &TyKind,
        member: Entity,
    ) -> Result<MemberResolution, MemberError> {
        self.build_member_resolution(member)
    }

    fn entity_and_args(&self, ty: &TyKind) -> Option<(Entity, Vec<TyVar>)> {
        self.structural_view(ty)
            .or_else(|| ty.entity().map(|e| (e, ty.args().to_vec())))
    }

    fn conforms_to(&self, ty: &TyKind, protocol: Entity) -> bool {
        // Copyable / Cloneable are structural (copy-semantics), not *declared*
        // conformances — `ConformingProtocols` only materializes explicit
        // conformances + inheritance, so it never reports the implicit Copyable
        // that default types carry. Answer these two builtins via the
        // copy-semantics classifier instead, so plain types satisfy Copyable and
        // only `not Copyable` (or non-copyable-child) types are rejected.
        if self.ctx.query(IsBuiltinProtocol {
            protocol,
            builtin: Builtin::Copyable,
            root: self.root,
        }) {
            return self.copy_semantics_of(ty) != CopySemantics::NotCopyable
                && !matches!(ty, TyKind::RawExistential { .. });
        }
        if self.ctx.query(IsBuiltinProtocol {
            protocol,
            builtin: Builtin::Cloneable,
            root: self.root,
        }) {
            return self.copy_semantics_of(ty) == CopySemantics::Cloneable;
        }
        // Sized is structural too. Permissive like Static below: only a raw
        // existential is rejected here; the precise per-instantiation answer
        // (unsized tails, relaxed params) is the solver's `solver_ty_is_sized`.
        if self.ctx.query(IsBuiltinProtocol {
            protocol,
            builtin: Builtin::Sized,
            root: self.root,
        }) {
            return !matches!(ty, TyKind::RawExistential { .. });
        }
        // Static is likewise structural, never declared. DELIBERATELY
        // permissive (arg-independent — this resolver answer must never
        // block member routing): only a `NotStatic` base, an unrelaxed-less
        // param, or a bare ref reject; conditional bases pass and the
        // precise per-instantiation answer is the solver's
        // `solver_ty_is_static` / `type_satisfies`.
        if self.ctx.query(IsBuiltinProtocol {
            protocol,
            builtin: Builtin::Static,
            root: self.root,
        }) {
            return match ty {
                TyKind::Ref { .. } => false,
                TyKind::Struct { entity, .. }
                | TyKind::Enum { entity, .. }
                | TyKind::SelfType { entity } => !matches!(
                    self.ctx
                        .query(NominalStaticness {
                            entity: *entity,
                            root: self.root,
                        })
                        .staticness,
                    Staticness::NotStatic
                ),
                TyKind::Param { entity } => {
                    let context = self.ctx.parent_of(*entity).unwrap_or(*entity);
                    self.ctx.query(TypeParamStaticRequirement {
                        param: *entity,
                        context,
                        root: self.root,
                    }) == StaticRequirement::RequiresStatic
                },
                _ => true,
            };
        }
        match ty {
            TyKind::Struct { entity, .. }
            | TyKind::Enum { entity, .. }
            | TyKind::Protocol { entity, .. } => {
                let all_protocols = self.ctx.query(kestrel_name_res::ConformingProtocols {
                    entity: *entity,
                    root: self.root,
                });
                all_protocols.contains(&protocol)
            },
            TyKind::SelfType { entity } => {
                // Abstract Self of protocol P conforms to P itself and P's
                // parents. `ConformingProtocols(P)` lists only the parents.
                *entity == protocol
                    || self
                        .ctx
                        .query(kestrel_name_res::ConformingProtocols {
                            entity: *entity,
                            root: self.root,
                        })
                        .contains(&protocol)
            },
            TyKind::TypeAlias { entity, .. } => {
                // Associated-type bounds (e.g. `type Item: Equatable`) live on
                // the TypeAlias entity itself.
                let bound_protocols = self.collect_assoc_type_protocol_bounds(*entity);
                bound_protocols.contains(&protocol)
            },
            TyKind::Param { entity } => {
                let bound_protocols = self.collect_param_protocol_bounds(*entity);
                bound_protocols.contains(&protocol)
            },
            TyKind::AssocProjection { assoc, .. } => {
                // Conformance bounds on the associated type.
                let bound_protocols = self.collect_assoc_type_protocol_bounds(*assoc);
                bound_protocols.contains(&protocol)
            },
            TyKind::Opaque { bounds, .. } | TyKind::RawExistential { bounds, .. } => {
                // Expand all bounds through superprotocol chains
                let mut all_protocols: Vec<Entity> = bounds.iter().map(|(p, _)| *p).collect();
                let mut visited = crate::collections::HashSet::default();
                for p in &all_protocols {
                    visited.insert(*p);
                }
                kestrel_name_res::expand_protocol_closure_in_place(
                    self.ctx,
                    self.root,
                    &mut all_protocols,
                    &mut visited,
                );
                all_protocols.contains(&protocol)
            },
            // Structural types (`&T`, `()`, `!`, `(A, B)`) conform via their
            // synthetic `lang` entities (`extend &T: P`, `extend (X, Y): P`),
            // keyed the same as nominal types. Declares-only — the element
            // types are opaque here; the bound-aware answer (the extension's
            // `where X: P` at the real elements) is `type_satisfies`'.
            _ => self
                .structural_view(ty)
                .map(|(e, _)| {
                    self.ctx
                        .query(kestrel_name_res::ConformingProtocols {
                            entity: e,
                            root: self.root,
                        })
                        .contains(&protocol)
                })
                .unwrap_or(false),
        }
    }

    /// G17 C4 — see the trait docs. Three questions, in order, and any one of
    /// them answering "not my business" permits:
    ///
    /// 1. Is the grant receiver-free (a bound on the alias declaration, or on
    ///    the owning protocol's own `Item`)? Then every receiver has it.
    /// 2. Otherwise it came from the owner hierarchy. Which clauses there could
    ///    have produced it, and what receiver does each name? A bare `Item`
    ///    subject names none, so it permits.
    /// 3. Does any of them name *this* receiver?
    ///
    /// Only "at least one clause could have granted it, every one of them names
    /// a receiver, and none of those receivers is ours" rejects.
    fn assoc_projection_base_admits(
        &self,
        assoc: Entity,
        protocol: Entity,
        base_spine: &[Entity],
    ) -> bool {
        // (1) A bound the alias carries regardless of receiver.
        if self
            .collect_assoc_type_receiver_free_bounds(assoc)
            .contains(&protocol)
        {
            return true;
        }

        // (2)/(3) The owner-hierarchy where clauses — the same walk
        // `collect_assoc_type_direct_bounds_inner` does, but reading the
        // *structured* subject (`WhereClausesOf`) so the receiver survives
        // instead of `gather_bounds_from_where_clause`'s last-segment collapse,
        // which is the aliasing this check exists to undo.
        // `where T.A = U.A` makes `T.A` and `U.A` one type: a bound on either
        // receiver holds for both (M14).
        let receivers = self.same_type_spines(assoc, base_spine);
        let mut saw_other_receiver = false;
        let mut checked = crate::collections::HashSet::default();
        let mut current = Some(self.body_owner);
        while let Some(entity) = current {
            if checked.insert(entity) {
                for clause in self.ctx.query(crate::where_clauses::WhereClausesOf {
                    entity,
                    root: self.root,
                }) {
                    let WhereClause::Bound {
                        subject,
                        protocol: granted,
                        ..
                    } = clause
                    else {
                        continue;
                    };
                    if !self.protocol_closure_contains(granted, protocol) {
                        continue;
                    }
                    match subject_receiver_of(&subject, assoc) {
                        SubjectReceiver::NotThisAlias => {},
                        // About this alias but with no receiver we can name —
                        // a bare `Item`, or a `Self`-rooted chain (D8). Permit.
                        SubjectReceiver::Unnamed => return true,
                        SubjectReceiver::Spine(spine) => {
                            if receivers.contains(&spine) {
                                return true;
                            }
                            saw_other_receiver = true;
                        },
                    }
                }
            }
            current = self.ctx.parent_of(entity);
        }

        !saw_other_receiver
    }

    fn resolve_member_with_base(
        &self,
        receiver_ty: &TyKind,
        base_spine: Option<&[Entity]>,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let TyKind::AssocProjection { assoc, .. } = receiver_ty else {
            return self.resolve_member(receiver_ty, name, args);
        };
        self.resolve_projection_member(*assoc, base_spine, name, args)
    }

    fn resolve_associated_type(
        &self,
        container: &TyKind,
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        match container {
            TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. } => {
                // Concrete type — search children for a TypeAlias with matching name,
                // then extensions (e.g. Dictionary's `type Key = K` lives on an
                // `extend Dictionary[K, V, H]: _ExpressibleByDictionaryLiteral` block).
                self.find_associated_type_in_entity_and_extensions(*entity, name)
            },
            // Structural singletons (`()` / `!`) resolve assoc types via their
            // synthetic `lang` entities, so `().Mark` finds a binding declared in
            // `extend (): Marked { type Mark = … }` (#215) — mirrors the member
            // and conformance lookups in `resolve_member` / `conforms_to`.
            TyKind::Tuple(_) | TyKind::Never | TyKind::Function { .. } | TyKind::Closure { .. } => {
                let (entity, _) = self.structural_view(container)?;
                self.find_associated_type_in_entity_and_extensions(entity, name)
            },
            TyKind::Protocol { .. }
            | TyKind::SelfType { .. }
            | TyKind::TypeAlias { .. }
            | TyKind::Param { .. }
            | TyKind::AssocProjection { .. } => {
                let bound_protocols = self.abstract_container_bounds(container)?;
                self.find_associated_type_in_protocols(&bound_protocols, name)
            },
            _ => None,
        }
    }

    fn resolve_associated_type_by_entity(
        &self,
        container: &TyKind,
        assoc: Entity,
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        // A concrete conformer: the alias its conformance to `assoc`'s
        // protocol supplies — its own, an extension's, or the blanket
        // protocol extension's (`extend Comparable: Less[Self] { type
        // Less.Output = Bool }`), qualifier-aware. Name lookup alone neither
        // reaches the blanket nor tells `Less.Output` from `Equal.Output`.
        let Some(protocols) = self.abstract_container_bounds(container) else {
            // `entity_and_args`, not `entity()`: a tuple's bindings live on its
            // synthetic `lang.(,)` entity's extensions.
            if let Some((entity, _)) = self.entity_and_args(container)
                && let Some((alias, owner)) =
                    self.ctx.query(kestrel_name_res::AssociatedTypeBinding {
                        type_entity: entity,
                        assoc,
                        conformance_source: None,
                        root: self.root,
                    })
                && let Some(resolved) = self.ctx.query(LowerTypeAnnotation {
                    entity: alias,
                    root: self.root,
                })
            {
                let source_extension = (owner != entity
                    && self.ctx.get::<NodeKind>(owner) == Some(&NodeKind::Extension))
                .then_some(owner);
                return Some(AssociatedTypeResolution {
                    resolved,
                    source_extension,
                });
            }
            return self.resolve_associated_type(container, name);
        };
        self.find_associated_type_in_protocols_where(&protocols, |e| e == assoc)
    }

    fn builtin(&self, feature: Builtin) -> Option<Entity> {
        self.ctx.query(ResolveBuiltin {
            builtin: feature,
            root: self.root,
        })
    }

    fn check_promotion(&self, _from: &TyKind, to: &TyKind) -> Option<Entity> {
        if !matches!(
            to,
            TyKind::Struct { .. } | TyKind::Enum { .. } | TyKind::Protocol { .. }
        ) {
            return None;
        }
        let protocol = self.builtin(Builtin::FromValueProtocol)?;
        if !self.conforms_to(to, protocol) {
            return None;
        }
        self.builtin(Builtin::FromValueMethod)
            .filter(|&m| self.ctx.parent_of(m) == Some(protocol))
    }

    fn resolve_static_member(
        &self,
        receiver_ty: &TyKind,
        name: &str,
        args: &[crate::constraint::CallArg],
        is_call: bool,
        extension_applies: &dyn Fn(Entity) -> bool,
    ) -> Result<MemberResolution, MemberError> {
        let Some(entity) = receiver_ty.entity() else {
            return Err(MemberError::NotFound);
        };

        // Candidates come from `TypeMembersByName`, layered the way name
        // resolution's path walk sees them: the type's own (direct) members,
        // then own-extension members, then conformed-protocol-extension
        // defaults. A later layer joins only with a label signature no
        // earlier layer took — so `extend Duration: Addable { static var
        // zero { Duration.zero } }` forwards to the direct `zero` instead of
        // colliding with it, and a protocol default never competes with the
        // type's own `tag()` — while overloads with other labels stay
        // reachable (`resolve_extension_static_member`, F10).
        let type_members = self.ctx.query(TypeMembersByName {
            type_entity: entity,
            name: name.to_string(),
            context: self.body_owner,
            root: self.root,
        });
        let layer = |source: &TypeMemberSource| match source {
            TypeMemberSource::Direct => 0,
            TypeMemberSource::Extension(_) => 1,
            TypeMemberSource::ProtocolExtension { .. } => 2,
        };
        // An extension for other type args contributes nothing — filtered
        // before layering, so it can neither shadow nor tie with a member
        // that does apply.
        let applies = |source: &TypeMemberSource| match source {
            TypeMemberSource::Extension(ext) => extension_applies(*ext),
            _ => true,
        };
        let mut seen: crate::collections::HashSet<String> = Default::default();
        let mut static_candidates: Vec<kestrel_hecs::Entity> = Vec::new();
        for current in 0..3 {
            let members: Vec<kestrel_hecs::Entity> = type_members
                .iter()
                .filter(|tm| {
                    layer(&tm.source) == current
                        && self.ctx.has::<Static>(tm.entity)
                        && applies(&tm.source)
                })
                .map(|tm| tm.entity)
                .collect();
            let fresh: Vec<kestrel_hecs::Entity> = members
                .into_iter()
                .filter(|&e| !seen.contains(&self.label_signature(e)))
                .collect();
            seen.extend(fresh.iter().map(|&e| self.label_signature(e)));
            static_candidates.extend(fresh);
        }

        // A read names the property, a call the function, when a type has
        // both (`static var zero` + `static func zero()`). A lone candidate of
        // the other kind still applies — a function-typed `static var` is
        // callable, an unapplied `static func` is a function value.
        let is_function =
            |e: &kestrel_hecs::Entity| self.ctx.get::<NodeKind>(*e) == Some(&NodeKind::Function);
        if static_candidates.iter().any(is_function) && !static_candidates.iter().all(is_function) {
            static_candidates.retain(|e| is_function(e) == is_call);
        }

        if static_candidates.is_empty() {
            return Err(MemberError::NotFound);
        }

        // A read (`Box[Int64].make` as a function value) has no argument
        // labels to match: a lone candidate is the member.
        if !is_call && args.is_empty() {
            return match static_candidates.as_slice() {
                [member] => self.build_member_resolution(*member),
                _ => Err(MemberError::Ambiguous(
                    static_candidates
                        .into_iter()
                        .map(|e| (e, None, 0))
                        .collect(),
                )),
            };
        }

        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let matches: Vec<kestrel_hecs::Entity> = static_candidates
            .iter()
            .copied()
            .filter(|&c| self.matches_labels(c, &arg_labels))
            .collect();

        kestrel_debug::ktrace!(
            "infer",
            "static member {name}: arg_labels={arg_labels:?} matches={}",
            matches.len()
        );

        let member = match matches.len() {
            0 => {
                if static_candidates.len() == 1
                    && self.matches_arity(static_candidates[0], arg_labels.len())
                {
                    static_candidates[0]
                } else {
                    return Err(MemberError::NotFound);
                }
            },
            1 if witnesses_parameterized_requirement(self.ctx, self.root, entity, matches[0]) => {
                match self.try_resolve_through_protocol(entity, name, args, &matches) {
                    Some(proto_res) => return Ok(proto_res),
                    None => matches[0],
                }
            },
            1 => matches[0],
            _ => {
                // Same-label overloads that all witness one requirement of a
                // parameterized protocol (`static func exactly(_: Int64)` +
                // `exactly(_: Bool)` via `Exactly[Int64]` + `Exactly[Bool]`)
                // collapse to that requirement, exactly as instance members
                // and inits do in `resolve_member_nominal`; the solver then
                // infers the protocol args from the call's arguments.
                if let Some(proto_res) =
                    self.try_resolve_through_protocol(entity, name, args, &matches)
                {
                    return Ok(proto_res);
                }
                return Err(MemberError::Ambiguous(
                    matches.into_iter().map(|e| (e, None, 0)).collect(),
                ));
            },
        };

        self.build_member_resolution(member)
    }
}

/// Whether init `member` of `type_entity` witnesses a requirement of a
/// PARAMETERIZED protocol the type conforms to with args that appear in the
/// member's own parameter types: `Int8.init(from: Int8)` for
/// `Convertible[Int8]`. Such a call resolves through the protocol even with
/// a single candidate, so it is checked like the multi-witness case
/// (`Int64(from:)`): a wrong argument fails as `Int8 !: Convertible[Int64]`,
/// which names the conversion that does exist, not as a bare mismatch.
pub(crate) fn witnesses_parameterized_requirement(
    ctx: &QueryContext<'_>,
    root: Entity,
    type_entity: Entity,
    member: Entity,
) -> bool {
    // Inits only: an init's result is the type itself, so collapsing loses
    // nothing. A method's result can name an associated type (`Equals.Output`)
    // that the abstract requirement leaves open.
    if ctx.get::<NodeKind>(member) != Some(&NodeKind::Initializer) {
        return false;
    }
    let Some(param_tys) = ctx.query(LowerCallableTypes {
        entity: member,
        root,
    }) else {
        return false;
    };
    let param_tys: Vec<HirTy> = param_tys.into_iter().flatten().collect();
    let insts = ctx.query(kestrel_name_res::ConformingProtocolInstantiations {
        entity: type_entity,
        root,
    });
    insts.iter().any(|(protocol, source, ast_args)| {
        if ast_args.is_empty() {
            return false;
        }
        let args =
            kestrel_hir_lower::conformance_protocol_args(ctx, root, *protocol, *source, ast_args);
        !args.is_empty()
            && args
                .iter()
                .all(|a| param_tys.iter().any(|p| p.same_type(a)))
    })
}

/// Compatibility check between a protocol method's parameter types and a
/// concrete candidate's parameter types. Type params, `Self`, `Infer`, and
/// `Error` act as wildcards (they can stand for anything). Concrete
/// constructors must match at every non-wildcard position.
///
/// This is intentionally conservative: it rejects clear mismatches (e.g.
/// `lang.ptr[Element]` vs `Int64`, or `lang.i64` vs `(Int64) -> T`) so that
/// unrelated overloads sharing a label signature don't collapse into a
/// protocol requirement they don't actually implement. Full unification
/// isn't needed here — we just need to keep genuinely-incompatible overloads
/// out of the protocol-abstract representation.
fn param_shapes_compatible(proto: &[HirTy], concrete: &[HirTy]) -> bool {
    if proto.len() != concrete.len() {
        return false;
    }
    proto
        .iter()
        .zip(concrete.iter())
        .all(|(p, c)| ty_shape_compatible(p, c))
}

fn ty_shape_compatible(a: &HirTy, b: &HirTy) -> bool {
    // Wildcards — a protocol param or a recovery/infer slot matches anything.
    if is_shape_wildcard(a) || is_shape_wildcard(b) {
        return true;
    }
    match (a, b) {
        (
            HirTy::Struct {
                entity: ea,
                args: aa,
                ..
            },
            HirTy::Struct {
                entity: eb,
                args: ab,
                ..
            },
        ) => ea == eb && args_compatible(aa, ab),
        (
            HirTy::Enum {
                entity: ea,
                args: aa,
                ..
            },
            HirTy::Enum {
                entity: eb,
                args: ab,
                ..
            },
        ) => ea == eb && args_compatible(aa, ab),
        (
            HirTy::Protocol {
                entity: ea,
                args: aa,
                ..
            },
            HirTy::Protocol {
                entity: eb,
                args: ab,
                ..
            },
        ) => ea == eb && args_compatible(aa, ab),
        (HirTy::Alias { expanded, .. }, other) | (other, HirTy::Alias { expanded, .. }) => {
            ty_shape_compatible(expanded, other)
        },
        (HirTy::AbstractAssoc { entity: ea, .. }, HirTy::AbstractAssoc { entity: eb, .. }) => {
            ea == eb
        },
        (HirTy::Tuple(aa, _), HirTy::Tuple(ab, _)) => args_compatible(aa, ab),
        (
            HirTy::Function {
                params: pa,
                ret: ra,
                ..
            },
            HirTy::Function {
                params: pb,
                ret: rb,
                ..
            },
        ) => args_compatible(pa, pb) && ty_shape_compatible(ra, rb),
        (HirTy::Never(_), HirTy::Never(_)) => true,
        _ => false,
    }
}

fn args_compatible(a: &[HirTy], b: &[HirTy]) -> bool {
    a.len() == b.len()
        && a.iter()
            .zip(b.iter())
            .all(|(x, y)| ty_shape_compatible(x, y))
}

fn is_shape_wildcard(t: &HirTy) -> bool {
    matches!(
        t,
        HirTy::Param(..)
            | HirTy::SelfType(..)
            | HirTy::AssocProjection { .. }
            | HirTy::Infer(..)
            | HirTy::Error(..)
    )
}

/// Extract type arguments from a protocol type in a where clause.
/// E.g., for `Factory[lang.i64]`, returns `[HirTy for lang.i64]`.
fn extract_protocol_type_args(
    ctx: &QueryContext<'_>,
    owner: Entity,
    root: Entity,
    protocol_ty: &AstType,
) -> Vec<HirTy> {
    match protocol_ty {
        AstType::Named { segments, .. } => {
            let result: Vec<HirTy> = segments
                .last()
                .map(|seg| {
                    seg.type_args
                        .iter()
                        .map(|a| {
                            // Protocol bound type args are Strict ref
                            // territory (pre-2b: no reject walk here).
                            kestrel_hir_lower::reject_ref_types(
                                ctx,
                                kestrel_hir_lower::lower_ast_type(ctx, owner, root, a),
                                kestrel_hir_lower::RefPosition::GenericArg,
                                kestrel_hir_lower::RefPolicy::Strict,
                            )
                        })
                        .collect()
                })
                .unwrap_or_default();
            result
        },
        _ => Vec::new(),
    }
}

/// A function type's synthetic `lang` entity and its args (the params, then
/// the result): `kind (P…) -> R` with every parameter at the default owned
/// convention. `None` for any other function type (a `mutating` parameter,
/// a C function), which has no extension target.
pub(crate) fn function_structural_view(
    ctx: &QueryContext<'_>,
    root: Entity,
    ty: &TyKind,
) -> Option<(Entity, Vec<TyVar>)> {
    let TyKind::Function {
        kind,
        params,
        conventions,
        ret,
    } = ty
    else {
        return None;
    };
    if conventions
        .iter()
        .any(|c| *c != kestrel_ast::ParamConvention::Consuming)
    {
        return None;
    }
    let lang_ty = kestrel_ast_builder::LangType::Function {
        kind: *kind,
        arity: params.len(),
    };
    let entity = kestrel_name_res::extensions::resolve_lang_type(ctx, root, lang_ty)?;
    let mut args = params.clone();
    args.push(*ret);
    Some((entity, args))
}

/// The function type a closure literal's own type conforms as: its
/// signature read all by value. Parameter conventions don't change which
/// calling protocol it conforms to (its synthesized witnesses take `&` /
/// `&mutating` `Args` elements, and `solve_associated` answers `Args` from
/// the real signature), but a function type with a borrowed or `mutating`
/// parameter has no std extension to conform through.
pub(crate) fn closure_conformance_sig(sig: &TyKind) -> TyKind {
    let mut sig = sig.clone();
    if let TyKind::Function { conventions, .. } = &mut sig {
        conventions.fill(kestrel_ast::ParamConvention::Consuming);
    }
    sig
}

/// Reverse of [`WorldResolver::structural_view`]: the structural type a
/// synthetic `lang` entity stands for, at `args`. A body inside
/// `extend (X, Y)` / `extend &T` sees `self` as the tuple / ref itself —
/// never the synthetic entity — so `self.0` and the ref receiver peel work.
pub(crate) fn structural_ty_kind(
    ctx: &QueryContext<'_>,
    entity: Entity,
    args: &[TyVar],
) -> Option<TyKind> {
    use kestrel_name_res::extensions::{lang_ref_mutability, lang_tuple_arity};
    if let Some(mutating) = lang_ref_mutability(ctx, entity) {
        return Some(TyKind::Ref {
            pointee: *args.first()?,
            mutating,
        });
    }
    if let Some(arity) = lang_tuple_arity(ctx, entity) {
        return (args.len() == arity).then(|| TyKind::Tuple(args.to_vec()));
    }
    if let Some((kind, arity)) = kestrel_name_res::extensions::lang_function_type(ctx, entity) {
        if args.len() != arity + 1 {
            return None;
        }
        return Some(TyKind::Function {
            kind,
            params: args[..arity].to_vec(),
            conventions: vec![kestrel_ast::ParamConvention::Consuming; arity],
            ret: args[arity],
        });
    }
    match ctx.get::<kestrel_ast_builder::LangType>(entity)? {
        kestrel_ast_builder::LangType::Unit => Some(TyKind::Tuple(Vec::new())),
        kestrel_ast_builder::LangType::Never => Some(TyKind::Never),
        _ => None,
    }
}

impl WorldResolver<'_> {
    /// THE map from a structural type to the synthetic `lang` entity its
    /// extensions target, plus the arguments for that entity's type params:
    /// `&T` / `&mutating T` → (`lang.&`, `[T]`), `()` / `!` → no args, and
    /// `(A, B, …)` → (`lang.(,)` of that arity, the elements). `None` for
    /// every other type. The reverse is [`structural_ty_kind`].
    pub(crate) fn structural_view(&self, ty: &TyKind) -> Option<(Entity, Vec<TyVar>)> {
        use kestrel_ast_builder::LangType;
        let (lang_ty, args) = match ty {
            TyKind::Ref { mutating, pointee } => (
                LangType::Ref {
                    mutating: *mutating,
                },
                vec![*pointee],
            ),
            TyKind::Tuple(elems) if elems.is_empty() => (LangType::Unit, Vec::new()),
            TyKind::Tuple(elems) => (LangType::Tuple(elems.len()), elems.clone()),
            TyKind::Never => (LangType::Never, Vec::new()),
            TyKind::Function { .. } => return function_structural_view(self.ctx, self.root, ty),
            // A closure literal's type extends like the function type it is
            // called as (its calling-protocol conformance and `Args`).
            TyKind::Closure { sig, .. } => {
                return self.structural_view(&closure_conformance_sig(sig));
            },
            _ => return None,
        };
        let entity = kestrel_name_res::extensions::resolve_lang_type(self.ctx, self.root, lang_ty)?;
        Some((entity, args))
    }

    /// Every receiver spine the owner's same-type clauses equate with
    /// `base_spine` for `assoc` (including `base_spine` itself):
    /// `where T.A = U.A` makes `[T]` and `[U]` interchangeable receivers of
    /// `A`, transitively.
    fn same_type_spines(&self, assoc: Entity, base_spine: &[Entity]) -> Vec<Vec<Entity>> {
        let mut pairs: Vec<(Vec<Entity>, Vec<Entity>)> = Vec::new();
        let mut checked = crate::collections::HashSet::default();
        let mut current = Some(self.body_owner);
        while let Some(entity) = current {
            if checked.insert(entity) {
                for clause in self.ctx.query(crate::where_clauses::WhereClausesOf {
                    entity,
                    root: self.root,
                }) {
                    let WhereClause::Equality { subject, rhs } = clause else {
                        continue;
                    };
                    let SubjectReceiver::Spine(lhs) = subject_receiver_of(&subject, assoc) else {
                        continue;
                    };
                    let HirTy::AssocProjection { base, assoc: a, .. } = &rhs else {
                        continue;
                    };
                    if *a != assoc {
                        continue;
                    }
                    if let Some(rhs) = hir_spine(base) {
                        pairs.push((lhs, rhs));
                    }
                }
            }
            current = self.ctx.parent_of(entity);
        }
        let mut class = vec![base_spine.to_vec()];
        loop {
            let before = class.len();
            for (l, r) in &pairs {
                if class.contains(l) && !class.contains(r) {
                    class.push(r.clone());
                } else if class.contains(r) && !class.contains(l) {
                    class.push(l.clone());
                }
            }
            if class.len() == before {
                return class;
            }
        }
    }

    /// Member lookup on a protocol's abstract `Self` through the protocol and
    /// its parents (requirements + extension defaults), like a `T: P` bound.
    fn resolve_protocol_self_member(
        &self,
        protocol: Entity,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let mut protocols = vec![protocol];
        let mut visited = crate::collections::HashSet::default();
        visited.insert(protocol);
        kestrel_name_res::expand_protocol_closure_in_place(
            self.ctx,
            self.root,
            &mut protocols,
            &mut visited,
        );
        match self.select_bound_candidate(&protocols, name, &arg_labels)? {
            Some(m) => self.build_member_resolution(m),
            None => Err(MemberError::NotFound),
        }
    }

    /// Nominal member lookup (the trait entry point minus the protocol-`Self`
    /// fallback).
    fn resolve_member_nominal(
        &self,
        receiver_ty: &TyKind,
        name: &str,
        _args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        // Type parameters: search protocol bounds for the member
        if let TyKind::Param { entity } = receiver_ty {
            return self.resolve_param_member(*entity, name, _args);
        }

        // Abstract associated-type projection: member-lookup through the
        // assoc entity's bounds (same machinery as TypeAlias below). No base
        // spine reaches this entry point, so nothing is filtered — callers
        // that can name the base use `resolve_member_with_base` (G17 S4).
        if let TyKind::AssocProjection { assoc, .. } = receiver_ty {
            return self.resolve_projection_member(*assoc, None, name, _args);
        }

        // TypeAlias receiver: abstract associated types consult protocol bounds;
        // concrete aliases should have been reduced by the solver's Reduce rule
        // before reaching here (but handle defensively in case they show up).
        // A bare alias has already lost its base, so it cannot be filtered.
        if let TyKind::TypeAlias { entity, .. } = receiver_ty {
            return self.resolve_projection_member(*entity, None, name, _args);
        }

        // Opaque types and raw existentials: delegate member resolution to
        // the protocol bounds. Only the protocol interface and protocol
        // extensions are visible; concrete-type extensions must NOT leak
        // through.
        if let TyKind::Opaque { bounds, .. } | TyKind::RawExistential { bounds, .. } = receiver_ty {
            let bound_protocols: Vec<Entity> = bounds.iter().map(|(p, _)| *p).collect();
            let arg_labels: Vec<BindArg> = _args.iter().map(BindArg::from).collect();
            match self.select_bound_candidate(&bound_protocols, name, &arg_labels)? {
                Some(m) => return self.build_member_resolution(m),
                None => {
                    // Expand to parent protocols for the full closure
                    let mut expanded = bound_protocols;
                    let mut visited = crate::collections::HashSet::default();
                    for p in &expanded {
                        visited.insert(*p);
                    }
                    kestrel_name_res::expand_protocol_closure_in_place(
                        self.ctx,
                        self.root,
                        &mut expanded,
                        &mut visited,
                    );
                    match self.select_bound_candidate(&expanded, name, &arg_labels)? {
                        Some(m) => return self.build_member_resolution(m),
                        None => return Err(MemberError::NotFound),
                    }
                },
            }
        }

        // Structural types (`()`, `!`, `(A, B)`, `&T`) resolve members via
        // their synthetic `lang` entities, so `(a, b).m()` finds what
        // `extend (X, Y)` declares; the solver binds X/Y from the same view.
        let (entity, _) = self
            .entity_and_args(receiver_ty)
            .ok_or(MemberError::NotFound)?;
        let entity = &entity;

        // Discover every type-side candidate by name in one pass: direct
        // children, own-extension members, and conformed-protocol-extension
        // defaults (transitively, via parent protocols). Provenance lets us
        // partition by priority below.
        let type_members = self.ctx.query(TypeMembersByName {
            type_entity: *entity,
            name: name.to_string(),
            context: self.body_owner,
            root: self.root,
        });
        // Direct + own-extension candidates compete equally; protocol-extension
        // defaults are held back as fallback (see below).
        let mut all_candidates: Vec<Entity> = Vec::new();
        let mut candidate_extensions: Vec<(Entity, Entity)> = Vec::new();
        for tm in &type_members {
            match tm.source {
                TypeMemberSource::Direct => {
                    all_candidates.push(tm.entity);
                },
                TypeMemberSource::Extension(ext) => {
                    all_candidates.push(tm.entity);
                    candidate_extensions.push((tm.entity, ext));
                },
                TypeMemberSource::ProtocolExtension { .. } => { /* fallback */ },
            }
        }
        // On a protocol's abstract `Self`, a member of `extend P` with a
        // requirement's labels is that requirement's default: call the
        // requirement, which dispatches to the conformer's witness (as on a
        // `T: P` param), rather than tie with it.
        if self.ctx.get::<NodeKind>(*entity) == Some(&NodeKind::Protocol) {
            let required: crate::collections::HashSet<_> = type_members
                .iter()
                .filter(|tm| matches!(tm.source, TypeMemberSource::Direct))
                .map(|tm| self.label_signature(tm.entity))
                .collect();
            let defaults: crate::collections::HashSet<Entity> = candidate_extensions
                .iter()
                .map(|(c, _)| *c)
                .filter(|&c| required.contains(&self.label_signature(c)))
                .collect();
            all_candidates.retain(|c| !defaults.contains(c));
            candidate_extensions.retain(|(c, _)| !defaults.contains(c));
        }

        // `extensions` is still needed downstream for the "exists but hidden"
        // probe (visibility error reporting) and for the init/subscript
        // NodeKind fallbacks below.
        let extensions = self.ctx.query(kestrel_name_res::ExtensionsFor {
            target: *entity,
            root: self.root,
        });

        // Protocol-extension defaults (e.g. `lessThan` from `extend Comparable`,
        // or `isEqual` from `extend Slice[T] where T: Equatable` reached via
        // Array's `Slice` conformance) are a fallback. They fire only when no
        // direct/own-ext candidate matches the call's labels — preserving
        // overload precedence so `Slice.sorted()` can fall through to the
        // protocol default when `Array` only declares `sorted(by:)` /
        // `sorted(byKey:)` (different signatures), but a direct overload that
        // does match wins.
        let arg_labels_for_fallback: Vec<BindArg> = _args.iter().map(BindArg::from).collect();
        let direct_label_match = !all_candidates.is_empty()
            && all_candidates
                .iter()
                .any(|&c| self.matches_labels(c, &arg_labels_for_fallback));
        if !direct_label_match {
            let mut seen_signatures: crate::collections::HashSet<_> = all_candidates
                .iter()
                .map(|&c| self.label_signature(c))
                .collect();
            for tm in &type_members {
                let TypeMemberSource::ProtocolExtension { extension, .. } = tm.source else {
                    continue;
                };
                let sig = self.label_signature(tm.entity);
                if seen_signatures.insert(sig) {
                    all_candidates.push(tm.entity);
                    candidate_extensions.push((tm.entity, extension));
                }
            }
        }

        // If receiver is a protocol and we're inside a protocol extension with
        // where clauses like `Self: Sortable`, also search those constraint protocols.
        // `ProtocolMembersByName` walks the constraint protocol's direct children,
        // extension defaults, parent protocols, and parents' extension defaults in
        // one pass — so a `where Self: Comparable` extension can resolve methods
        // declared on `Equatable` (Comparable's parent).
        if all_candidates.is_empty()
            && self.ctx.get::<NodeKind>(*entity) == Some(&NodeKind::Protocol)
        {
            let extra_protocols = self.collect_extension_where_clause_protocols(*entity);
            for proto in &extra_protocols {
                let members = self.ctx.query(kestrel_name_res::ProtocolMembersByName {
                    protocol: *proto,
                    name: name.to_string(),
                    context: self.body_owner,
                    root: self.root,
                });
                all_candidates.extend(members.into_iter().map(|m| m.entity));
            }
        }

        // (Initializers and subscripts are nameless but `TypeMembersByName`
        // recognizes the keyword sentinels `"init"` / `"subscript"`, so the
        // discovery above already covers them on direct + own-extension +
        // protocol-extension targets.)

        // Filter out static members (we're resolving on an instance)
        let instance_candidates: Vec<Entity> = all_candidates
            .into_iter()
            .filter(|&c| !self.ctx.has::<Static>(c))
            .collect();

        if instance_candidates.is_empty() {
            // Check if any candidates were filtered for being static.
            // all_candidates was consumed by the filter, so re-check the
            // original type members for a static match.
            if let Some(static_member) = type_members
                .iter()
                .find(|tm| self.ctx.has::<Static>(tm.entity))
            {
                return Err(MemberError::IsStatic {
                    candidate: static_member.entity,
                });
            }
            // A matching member that was filtered out by visibility?
            if let Some((candidate, visibility)) =
                self.find_hidden_member(*entity, name, &extensions, None)
            {
                return Err(MemberError::NotVisible {
                    candidate,
                    visibility,
                });
            }
            return Err(MemberError::NotFound);
        }

        // Overload resolution: filter by matching argument labels and arity
        let arg_labels: Vec<BindArg> = _args.iter().map(BindArg::from).collect();
        let matches: Vec<Entity> = instance_candidates
            .iter()
            .copied()
            .filter(|&c| self.matches_labels(c, &arg_labels))
            .collect();

        let member = match matches.len() {
            0 => {
                // A hidden overload these labels pick (`d(0)` next to a
                // public `d(checked:)`) is a visibility error, not a label one.
                if let Some((candidate, visibility)) =
                    self.find_hidden_member(*entity, name, &extensions, Some(&arg_labels))
                {
                    return Err(MemberError::NotVisible {
                        candidate,
                        visibility,
                    });
                }
                // No label match — recover a representative candidate so the
                // downstream arg-binding emits a precise "wrong argument label"
                // diagnostic instead of a vague "no member". Safe when exactly
                // one candidate is arity-compatible, OR when several share ONE
                // label signature: a type conforming to the same parameterized
                // protocol more than once contributes `conv(x: Int64)` +
                // `conv(x: Int32)` — the same requirement, expecting the same
                // labels, so any one of them yields the same label diagnostic.
                // Genuinely distinct overloads (different label signatures) stay
                // NotFound — there's no single label to suggest.
                let arity_ok: Vec<Entity> = instance_candidates
                    .iter()
                    .copied()
                    .filter(|&c| self.matches_arity(c, arg_labels.len()))
                    .collect();
                match arity_ok.first() {
                    Some(&first)
                        if arity_ok
                            .iter()
                            .all(|&c| self.label_signature(c) == self.label_signature(first)) =>
                    {
                        first
                    },
                    _ => return Err(MemberError::NotFound),
                }
            },
            1 if witnesses_parameterized_requirement(self.ctx, self.root, *entity, matches[0]) => {
                match self.try_resolve_through_protocol(*entity, name, _args, &matches) {
                    Some(proto_res) => return Ok(proto_res),
                    None => matches[0],
                }
            },
            1 => matches[0],
            _ => {
                // Multiple candidates with same labels — try protocol-based resolution.
                // This is only valid when every concrete match is an implementation
                // of the same protocol requirement. Unrelated overloads sharing a
                // label signature (e.g., Array's internal `_arrayLiteralPointer:`
                // protocol init alongside its separate `count:generator:` overload)
                // must fall through to genuine ambiguity, not be silently resolved
                // to the protocol's method.
                if let Some(proto_res) =
                    self.try_resolve_through_protocol(*entity, name, _args, &matches)
                {
                    return Ok(proto_res);
                }

                // Rank by extension specificity: more concrete type args = more specific.
                // Return candidates sorted by specificity for solver-side filtering.
                let ranked = self.rank_by_extension_specificity(&matches, &candidate_extensions);
                return Err(MemberError::Ambiguous(ranked));
            },
        };

        let mut resolution = self.build_member_resolution(member)?;
        // Track which extension the member came from (for solver-side type arg filtering)
        if let Some(&(_, ext)) = candidate_extensions.iter().find(|(c, _)| *c == member) {
            resolution.from_extension = Some(ext);
        }
        Ok(resolution)
    }

    /// Probe for a member that `VisibleChildrenByName` filtered out due to
    /// visibility. Walks direct children of the type and its extensions for a
    /// name match, returning the first hit along with its declared `Vis`.
    /// Used only when normal resolution came up empty, so the diagnostic can
    /// distinguish "is private" from "no member".
    /// A member named `name` (keyword sentinels included, so subscripts and
    /// inits count) that the visibility filter hid from this body, for an
    /// E115 instead of "no member". With `labels`, only one the call's
    /// labels would have matched.
    fn find_hidden_member(
        &self,
        entity: Entity,
        name: &str,
        extensions: &[Entity],
        labels: Option<&[BindArg<'_>]>,
    ) -> Option<(Entity, Vis)> {
        let probe = |parent: Entity| -> Option<(Entity, Vis)> {
            self.ctx
                .children_of(parent)
                .iter()
                .copied()
                .find_map(|child| {
                    if kestrel_name_res::helpers::member_lookup_name(self.ctx, child) != Some(name)
                    {
                        return None;
                    }
                    if labels.is_some_and(|l| !self.matches_labels(child, l)) {
                        return None;
                    }
                    let visible = self.ctx.query(kestrel_name_res::IsVisibleFrom {
                        target: child,
                        context: self.body_owner,
                    });
                    (!visible).then(|| (child, kestrel_name_res::effective_vis(self.ctx, child)))
                })
        };
        std::iter::once(entity)
            .chain(extensions.iter().copied())
            .find_map(probe)
    }

    /// Search a concrete type entity's children, then its conforming extensions,
    /// for an associated-type binding named `name` (records the source extension
    /// so `solve_associated` can substitute the extension's free TypeParams).
    /// Shared by the nominal (Struct/Enum) and structural (`()`/`!`) cases.
    fn find_associated_type_in_entity_and_extensions(
        &self,
        entity: Entity,
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        if let Some(res) = self.find_associated_type_in_entity(entity, name) {
            return Some(res);
        }
        let extensions = self.ctx.query(kestrel_name_res::ExtensionsFor {
            target: entity,
            root: self.root,
        });
        for ext in &extensions {
            if let Some(mut res) = self.find_associated_type_in_entity(*ext, name) {
                res.source_extension = Some(*ext);
                return Some(res);
            }
        }
        None
    }

    /// Search children of an entity for a TypeAlias with the given name.
    fn find_associated_type_in_entity(
        &self,
        entity: Entity,
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        for &child in self.ctx.children_of(entity) {
            if self.ctx.get::<NodeKind>(child) == Some(&NodeKind::TypeAlias)
                && self.ctx.get::<Name>(child).is_some_and(|n| n.0 == name)
            {
                // Try to lower the TypeAnnotation (concrete associated type)
                if let Some(hir_ty) = self.ctx.query(LowerTypeAnnotation {
                    entity: child,
                    root: self.root,
                }) {
                    return Some(AssociatedTypeResolution {
                        resolved: hir_ty,
                        source_extension: None,
                    });
                }
                // Abstract associated type (no TypeAnnotation) — kept abstract
                // so the solver can detect the missing definition and dispatch
                // via protocol bounds.
                return Some(AssociatedTypeResolution {
                    resolved: kestrel_hir::ty::HirTy::AbstractAssoc {
                        entity: child,
                        span: kestrel_span::Span::synthetic(0),
                    },
                    source_extension: None,
                });
            }
        }
        None
    }

    /// The protocols an **abstract** container's associated types come from,
    /// in lookup order; `None` for a concrete container, whose own bindings
    /// answer instead. The one list both the name and the entity lookup
    /// search (G29).
    fn abstract_container_bounds(&self, container: &TyKind) -> Option<Vec<Entity>> {
        match container {
            TyKind::Protocol { entity, .. } | TyKind::SelfType { entity } => Some(vec![*entity]),
            // Protocol associated type (`Iter: Iterator`) — its bound protocols.
            TyKind::TypeAlias { entity, .. } => {
                Some(self.collect_assoc_type_protocol_bounds(*entity))
            },
            TyKind::Param { entity } => Some(self.collect_param_protocol_bounds(*entity)),
            // Nested `T.Iter.Item` — `Iter`'s bound protocols.
            TyKind::AssocProjection { assoc, .. } => {
                Some(self.collect_assoc_type_protocol_bounds(*assoc))
            },
            _ => None,
        }
    }

    /// Search protocol bounds for an associated type with the given name.
    /// Uses `ProtocolAssociatedTypes` which walks protocol direct children,
    /// extension defaults, parent protocols, and their extensions in one pass.
    /// Qualified associated types (`type Equal.Output = Bool`) are excluded —
    /// they bind a *specific* protocol's assoc type and must not leak into
    /// unqualified `T.Output` lookups.
    fn find_associated_type_in_protocols(
        &self,
        protocols: &[Entity],
        name: &str,
    ) -> Option<AssociatedTypeResolution> {
        self.find_associated_type_in_protocols_where(protocols, |e| {
            self.ctx.get::<Name>(e).is_some_and(|n| n.0 == name)
        })
    }

    /// The first associated type of `protocols` (same traversal and order as
    /// [`Self::find_associated_type_in_protocols`]) whose entity `matches`.
    fn find_associated_type_in_protocols_where(
        &self,
        protocols: &[Entity],
        matches: impl Fn(Entity) -> bool,
    ) -> Option<AssociatedTypeResolution> {
        for &proto in protocols {
            let members = self.ctx.query(kestrel_name_res::ProtocolAssociatedTypes {
                protocol: proto,
                root: self.root,
            });
            for m in members {
                if !matches(m.entity) {
                    continue;
                }
                // Concrete (has TypeAnnotation) → lower and return.
                if let Some(hir_ty) = self.ctx.query(LowerTypeAnnotation {
                    entity: m.entity,
                    root: self.root,
                }) {
                    return Some(AssociatedTypeResolution {
                        resolved: hir_ty,
                        source_extension: None,
                    });
                }
                // Abstract associated type — kept abstract so the solver
                // detects the missing definition and dispatches via bounds.
                return Some(AssociatedTypeResolution {
                    resolved: kestrel_hir::ty::HirTy::AbstractAssoc {
                        entity: m.entity,
                        span: kestrel_span::Span::synthetic(0),
                    },
                    source_extension: None,
                });
            }
        }
        None
    }

    /// Build a MemberResolution from a resolved member entity.
    fn build_member_resolution(&self, member: Entity) -> Result<MemberResolution, MemberError> {
        let kind = self.ctx.get::<NodeKind>(member);

        // Determine MemberKind and extract type info
        let member_kind = match kind {
            Some(NodeKind::Field) => {
                let mutable = self.ctx.has::<Settable>(member);
                MemberKind::Field { mutable }
            },
            Some(NodeKind::Function) => MemberKind::Method,
            Some(NodeKind::Initializer) => MemberKind::Init,
            Some(NodeKind::Subscript) => MemberKind::Subscript,
            _ if self.ctx.has::<Gettable>(member) => MemberKind::ComputedProperty {
                has_setter: self.ctx.has::<Settable>(member),
            },
            _ => MemberKind::Method, // default to method
        };

        // Get type parameters. When the member sits inside an extension
        // that declares its own type params (e.g., `extend[T] Int64:
        // ArrayIndex[T]`), append those so the
        // call-site gets fresh inferable TyVars for them — they can't be
        // substituted from the receiver (concrete target like `Int64` carries
        // no args).
        let mut type_params: Vec<Entity> = self
            .ctx
            .get::<kestrel_ast_builder::TypeParams>(member)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        if let Some(parent) = self.ctx.parent_of(member)
            && matches!(self.ctx.get::<NodeKind>(parent), Some(NodeKind::Extension))
            && let Some(ext_params) = self.ctx.get::<kestrel_ast_builder::TypeParams>(parent)
        {
            for &tp in &ext_params.0 {
                if !type_params.contains(&tp) {
                    type_params.push(tp);
                }
            }
        }

        // Build parameter types from Callable component + lowered types
        let lowered_param_tys = self.ctx.query(LowerCallableTypes {
            entity: member,
            root: self.root,
        });
        let param_types: Vec<ParamInfo> = if let Some(callable) = self.ctx.get::<Callable>(member) {
            let hir_tys = lowered_param_tys.as_ref();
            callable
                .params
                .iter()
                .enumerate()
                .map(|(i, p)| {
                    let ty = hir_tys
                        .and_then(|tys| tys.get(i))
                        .and_then(|t| t.as_ref())
                        .cloned()
                        .unwrap_or(HirTy::Error(Span::synthetic(0)));
                    ParamInfo {
                        label: p.label.clone(),
                        name: p.name.clone(),
                        ty,
                        has_default: p.default_entity.is_some(),
                        takes_closure: p.takes_closure(),
                        view: p.view(),
                    }
                })
                .collect()
        } else {
            vec![]
        };

        // Build return type. Fields/properties are typed by their annotation
        // (no annotation = Error; a field without a type is malformed).
        // Callables go through the central `LowerCallableReturnType` query
        // so the unit default is applied in one place.
        let return_type = match &member_kind {
            MemberKind::Field { .. } | MemberKind::ComputedProperty { .. } => self
                .ctx
                .query(LowerTypeAnnotation {
                    entity: member,
                    root: self.root,
                })
                .unwrap_or(HirTy::Error(Span::synthetic(0))),
            _ => self.ctx.query(LowerCallableReturnType {
                entity: member,
                root: self.root,
            }),
        };

        // Get where clauses
        let where_clauses = self.ctx.query(crate::where_clauses::WhereClausesOf {
            entity: member,
            root: self.root,
        });

        // Determine self_type: what entity `Self` resolves to in this member's scope.
        // For protocol/extension methods, this is the protocol entity (needs substitution).
        // For struct/enum methods, self_type matches the receiver so no substitution needed.
        let self_type = self.find_member_self_type(member);

        Ok(MemberResolution {
            entity: member,
            type_params,
            param_types,
            return_type,
            where_clauses,
            kind: member_kind,
            self_type,
            via_protocol: None,
            protocol_type_args: vec![],
            from_extension: None,
        })
    }

    /// Find what entity `Self` resolves to for a member's enclosing type.
    /// Returns Some(entity) for protocol/extension methods where Self-substitution
    /// is needed (Self = protocol entity, not the concrete receiver).
    fn find_member_self_type(&self, member: Entity) -> Option<Entity> {
        let parent = self.ctx.parent_of(member)?;
        match self.ctx.get::<NodeKind>(parent)? {
            NodeKind::Protocol => Some(parent),
            NodeKind::Extension => {
                // Extension's Self is its target type (the protocol or type)
                self.ctx.query(kestrel_name_res::ExtensionTargetEntity {
                    extension: parent,
                    root: self.root,
                })
            },
            _ => None, // Struct/Enum — Self matches receiver, no substitution needed
        }
    }

    /// True when `candidate` takes one of its own type params at a position
    /// where `protocol`'s requirement takes one of the protocol's params.
    fn generic_where_protocol_param(
        &self,
        protocol: Entity,
        candidate: Entity,
        proto_tys: &[HirTy],
        candidate_tys: &[HirTy],
    ) -> bool {
        let params_of = |e: Entity| {
            self.ctx
                .get::<TypeParams>(e)
                .map(|tp| tp.0.clone())
                .unwrap_or_default()
        };
        let own = params_of(candidate);
        if own.is_empty() {
            return false;
        }
        let protocol_params = params_of(protocol);
        proto_tys.iter().zip(candidate_tys).any(|(p, c)| {
            matches!((p, c), (HirTy::Param(pp, _), HirTy::Param(cp, _))
                if protocol_params.contains(pp) && own.contains(cp))
        })
    }

    /// Try to resolve an ambiguous member through protocol conformances.
    ///
    /// When multiple candidates match the same name+labels, check if a single
    /// protocol declares a matching method. If found — and every concrete
    /// match in `concrete_matches` is an implementation of that same protocol
    /// requirement (same parameter bind-names, not just labels) — return the
    /// protocol's abstract method signature with protocol type params as
    /// generics. The solver creates fresh TyVars and infers them from args.
    ///
    /// If any concrete match has a different bind-name signature than the
    /// protocol method, the matches are unrelated overloads that merely share
    /// a label signature; this is a real ambiguity, so we return None and let
    /// the caller propagate MemberError::Ambiguous.
    fn try_resolve_through_protocol(
        &self,
        type_entity: Entity,
        name: &str,
        args: &[crate::constraint::CallArg],
        concrete_matches: &[Entity],
    ) -> Option<MemberResolution> {
        let protocols = self.ctx.query(ConformingProtocols {
            entity: type_entity,
            root: self.root,
        });

        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let mut found: Option<(Entity, Entity)> = None; // (protocol, method)

        for &proto in &protocols {
            // The protocol's own requirements (`protocols` already holds its
            // parents); `"init"` / `"subscript"` match nameless members.
            let candidates = self.ctx.query(kestrel_name_res::VisibleChildrenByName {
                parent: proto,
                name: name.to_string(),
                context: self.body_owner,
            });

            // Filter by label match
            let matched: Vec<Entity> = candidates
                .into_iter()
                .filter(|&c| self.matches_labels(c, &arg_labels))
                .collect();

            if matched.len() == 1 {
                if found.is_some() {
                    // Multiple protocols match — can't disambiguate
                    return None;
                }
                found = Some((proto, matched[0]));
            }
        }

        let (protocol, method) = found?;

        // Verify every concrete match is structurally compatible with the
        // protocol method — same parameter type constructors at each position,
        // with protocol type params acting as wildcards. If any concrete
        // match's param types differ in SHAPE from the protocol method's,
        // the matches are unrelated overloads that merely share a label
        // signature (e.g. Array's internal `_arrayLiteralPointer:lang.ptr[T],
        // _arrayLiteralCount:lang.i64` vs its `count:Int64, generator:(Int64)
        // -> T` overload), and this is a real ambiguity — not a case where
        // the abstract protocol method can represent them all.
        let proto_param_tys = self.param_type_shapes(method);
        for &c in concrete_matches {
            if c == method {
                continue;
            }
            // A non-callable stored field can never implement a callable
            // protocol requirement — its empty param shape trivially
            // "matches" a zero-arg method, silently absorbing the field and
            // binding every access to the (recursive) method (#130). Reject
            // the collapse so the caller reports a genuine ambiguity.
            if self.ctx.get::<Callable>(c).is_none() && self.ctx.get::<Callable>(method).is_some() {
                return None;
            }
            let concrete_param_tys = self.param_type_shapes(c);
            if !param_shapes_compatible(&proto_param_tys, &concrete_param_tys) {
                return None;
            }
            // A candidate generic in a parameter of its own (`init[I](from: I)`)
            // can't witness a requirement whose parameter there is the
            // protocol's (`Convertible[From].init(from: From)`): every
            // conformance fixes `From`. Collapsing would pin `I` to a
            // conformance's `From` and reject the call's real argument.
            if self.generic_where_protocol_param(protocol, c, &proto_param_tys, &concrete_param_tys)
            {
                return None;
            }
        }

        // Build MemberResolution from the protocol's abstract method
        // Use the protocol's type params (not the method's) for generic resolution
        let proto_type_params: Vec<Entity> = self
            .ctx
            .get::<TypeParams>(protocol)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();

        // Also include the method's own type params (if any)
        let method_type_params: Vec<Entity> = self
            .ctx
            .get::<TypeParams>(method)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();

        let mut all_type_params = proto_type_params;
        all_type_params.extend(method_type_params);

        // Lower param types and return type from the protocol method
        let param_types = self.build_param_types(method);
        let return_type = self.ctx.query(LowerCallableReturnType {
            entity: method,
            root: self.root,
        });

        let where_clauses = self.ctx.query(crate::where_clauses::WhereClausesOf {
            entity: method,
            root: self.root,
        });

        // Determine member kind
        let kind = match self.ctx.get::<NodeKind>(method) {
            Some(NodeKind::Initializer) => MemberKind::Init,
            Some(NodeKind::Subscript) => MemberKind::Subscript,
            _ => MemberKind::Method,
        };

        Some(MemberResolution {
            entity: method,
            type_params: all_type_params,
            param_types,
            return_type,
            where_clauses,
            kind,
            self_type: Some(protocol),
            via_protocol: Some(protocol),
            protocol_type_args: vec![],
            from_extension: None,
        })
    }

    /// Build parameter info list from a callable entity.
    fn build_param_types(&self, entity: Entity) -> Vec<ParamInfo> {
        let Some(callable) = self.ctx.get::<Callable>(entity) else {
            return Vec::new();
        };
        let lowered = self.ctx.query(LowerCallableTypes {
            entity,
            root: self.root,
        });
        callable
            .params
            .iter()
            .enumerate()
            .map(|(i, p)| ParamInfo {
                label: p.label.clone(),
                name: p.name.clone(),
                ty: lowered
                    .as_ref()
                    .and_then(|tys| tys.get(i))
                    .and_then(|t| t.clone())
                    .unwrap_or(HirTy::Error(Span::synthetic(0))),
                has_default: p.default_entity.is_some(),
                takes_closure: p.takes_closure(),
                view: p.view(),
            })
            .collect()
    }

    /// Check if a callable's parameter labels match the given argument labels.
    /// Handles arity with default parameters.
    fn matches_labels(&self, entity: Entity, arg_labels: &[BindArg<'_>]) -> bool {
        // Fields and computed properties carry `Callable { params: [] }` for
        // the getter's signature, but for member-resolution purposes they are
        // value accesses, not function calls. Trailing `(args)` after a
        // property is the property's value being called/subscripted — which
        // the solver handles in the field-as-call path. Match any args here
        // and let downstream dispatch decide.
        if self.ctx.get::<NodeKind>(entity) == Some(&NodeKind::Field) {
            return true;
        }
        let Some(callable) = self.ctx.get::<Callable>(entity) else {
            // Non-callable members (fields, properties) match if no args
            return arg_labels.is_empty();
        };

        // Match args to params in declaration order, allowing defaulted params
        // to be skipped anywhere (not just trailing). Single source of truth:
        // `arg_binding::bind_arguments`.
        let bind_params: Vec<BindParam> = callable.params.iter().map(BindParam::of).collect();
        binds(&bind_params, arg_labels)
    }

    /// Check whether an entity could accept `arg_count` args based on arity alone
    /// (ignores labels). Used to gate the single-candidate fallback in member
    /// resolution: if arity doesn't even match, don't accept the candidate.
    ///
    /// For non-callable members (fields, properties), always returns true — the
    /// solver handles the "field used as call" pattern (e.g., `self.data(idx)`
    /// where `data: Array[T]` and `(idx)` is an Array subscript) downstream.
    fn matches_arity(&self, entity: Entity, arg_count: usize) -> bool {
        // See matches_labels: fields/properties are value accesses regardless
        // of the synthesized 0-arity Callable on computed properties.
        if self.ctx.get::<NodeKind>(entity) == Some(&NodeKind::Field) {
            return true;
        }
        let Some(callable) = self.ctx.get::<Callable>(entity) else {
            return true;
        };
        let params = &callable.params;
        let required = params.iter().filter(|p| p.default_entity.is_none()).count();
        arg_count >= required && arg_count <= params.len()
    }

    /// Build a signature string from a callable's param labels for deduplication.
    /// Two methods with the same name and label signature are considered equivalent overloads.
    /// Includes method name to avoid collisions between different no-arg methods.
    fn label_signature(&self, entity: Entity) -> String {
        let name = self
            .ctx
            .get::<Name>(entity)
            .map(|n| n.0.as_str())
            .unwrap_or("");
        let Some(callable) = self.ctx.get::<Callable>(entity) else {
            return name.to_string();
        };
        let labels = callable
            .params
            .iter()
            .map(|p| p.label.as_deref().unwrap_or("_"))
            .collect::<Vec<_>>()
            .join(",");
        format!("{}({})", name, labels)
    }

    /// Lowered parameter types (one per param position). Used to check
    /// whether a concrete overload's shape matches a protocol requirement's
    /// shape — see `param_shapes_compatible`.
    fn param_type_shapes(&self, entity: Entity) -> Vec<HirTy> {
        let lowered = self
            .ctx
            .query(LowerCallableTypes {
                entity,
                root: self.root,
            })
            .unwrap_or_default();
        lowered
            .into_iter()
            .map(|t| t.unwrap_or(HirTy::Error(Span::synthetic(0))))
            .collect()
    }

    /// The type entity an annotation names, resolved from `self.body_owner`
    /// (the body being inferred). For type-definition-scoped resolution (e.g.
    /// where clauses), use the `WhereClausesOf` query instead of threading
    /// `self.body_owner` through to non-body contexts.
    fn resolve_type_entity(&self, ast_ty: &kestrel_ast_builder::AstType) -> Option<Entity> {
        kestrel_name_res::annotation_entity(self.ctx, ast_ty, self.body_owner, self.root)
    }

    /// Resolve a member on a type parameter by searching its protocol bounds.
    /// E.g., for `T: Iterable`, calling `.iter()` on T searches the Iterable
    /// protocol and its extensions.
    fn resolve_param_member(
        &self,
        param_entity: Entity,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let direct_bounds = self.collect_param_direct_bounds(param_entity);
        if direct_bounds.is_empty() && self.collect_param_protocol_bounds(param_entity).is_empty() {
            return Err(MemberError::NotFound);
        }

        // Prefer candidates from protocols the param is *directly* bounded by
        // (e.g., `T: Equatable`) over candidates only reached through parent-
        // protocol inheritance or `extend P: Q` conformance extensions. This
        // resolves name collisions between a primary bound and its inherited
        // conformances (e.g., Equatable.equals vs Equal.equals introduced by
        // `extend Equatable: Equal[Self]`).
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let member =
            if let Some(m) = self.select_bound_candidate(&direct_bounds, name, &arg_labels)? {
                m
            } else {
                let expanded = self.collect_param_protocol_bounds(param_entity);
                match self.select_bound_candidate(&expanded, name, &arg_labels)? {
                    Some(m) => m,
                    None => return Err(MemberError::NotFound),
                }
            };
        let mut resolution = self.build_member_resolution(member)?;

        // Attach protocol type args from the where clause bound.
        // E.g., for `F: Factory[lang.i64]`, the method's protocol is Factory,
        // and its type args are [lang.i64]. These substitute the protocol's
        // type params (T → i64) in the method's return/param types.
        if let Some(self_entity) = resolution.self_type {
            resolution.protocol_type_args =
                self.find_protocol_type_args_from_bounds(param_entity, self_entity);
        }

        Ok(resolution)
    }

    /// Find the type arguments for a protocol bound on a type parameter.
    /// Searches the owner's where clauses for `param: Protocol[Args]`,
    /// and also checks inherited protocol conformances (e.g., IntConverter: Converter[i64]).
    fn find_protocol_type_args_from_bounds(
        &self,
        param_entity: Entity,
        protocol_entity: Entity,
    ) -> Vec<HirTy> {
        // The clauses written on the param's owner (the function/init/type that
        // declares it). Shared with the entailment tier so the hop lives once.
        let clauses =
            crate::where_clauses::param_owner_where_clauses(self.ctx, param_entity, self.root);

        // Direct match: where clause says T: Protocol[Args]
        // TODO(G17 stage 3a): `as_param()` skips projection subjects, matching
        // the pre-D7 behaviour where `ProjectionBound` was a different variant.
        for clause in &clauses {
            if let WhereClause::Bound {
                subject,
                protocol,
                protocol_type_args,
                ..
            } = clause
                && subject.as_param() == Some(param_entity)
                && *protocol == protocol_entity
            {
                return protocol_type_args.clone();
            }
        }

        // Inherited match: where clause says T: ParentProtocol, and
        // ParentProtocol: Protocol[Args] in its conformance list.
        // E.g., T: IntConverter, IntConverter: Converter[i64] → find [i64] for Converter.
        for clause in &clauses {
            if let WhereClause::Bound {
                subject, protocol, ..
            } = clause
                && subject.as_param() == Some(param_entity)
                && let Some(args) =
                    self.find_inherited_protocol_type_args(*protocol, protocol_entity)
            {
                return args;
            }
        }

        Vec::new()
    }

    /// Search a protocol's conformance chain for inherited type args.
    /// E.g., IntConverter: Converter[i64] → returns [i64] when searching for Converter.
    fn find_inherited_protocol_type_args(
        &self,
        from_protocol: Entity,
        target_protocol: Entity,
    ) -> Option<Vec<HirTy>> {
        let conformances = self.ctx.get::<Conformances>(from_protocol)?;
        for item in &conformances.0 {
            let ConformanceItem::Positive(ast_ty, ..) = item else {
                continue;
            };
            let Some(resolved) = self.resolve_type_entity(ast_ty) else {
                continue;
            };
            if resolved == target_protocol {
                // Extract type args from the conformance path
                return Some(extract_protocol_type_args(
                    self.ctx,
                    self.body_owner,
                    self.root,
                    ast_ty,
                ));
            }
            // Recurse into inherited protocols
            if self.ctx.get::<NodeKind>(resolved) == Some(&NodeKind::Protocol)
                && let Some(args) =
                    self.find_inherited_protocol_type_args(resolved, target_protocol)
            {
                return Some(args);
            }
        }
        None
    }

    /// Search a set of protocols (and their extensions) for a member by name.
    /// Handles named members via VisibleChildrenByName and subscripts/inits
    /// by NodeKind when using sentinel names.
    fn search_protocols_for_member(&self, protocols: &[Entity], name: &str) -> Vec<Entity> {
        // Dedup within a protocol by signature (inherited methods collapse).
        // Across protocols, dedup by entity only: the same entity reached
        // through two bounds (e.g., `I: Iterator, I: DoubleEndedIterator` both
        // surfacing `Iterator.next`) is one method, not an ambiguity. Distinct
        // entities with the same signature still surface as ambiguity.
        //
        // `ProtocolMembersByName` handles direct children, extension defaults,
        // parent protocols, and the `"init"` / `"subscript"` sentinels for
        // nameless Callable entities.
        let mut all_candidates = Vec::new();
        let mut seen_entities = crate::collections::HashSet::default();
        for proto in protocols {
            let mut seen_in_proto = crate::collections::HashSet::default();
            let members = self.ctx.query(kestrel_name_res::ProtocolMembersByName {
                protocol: *proto,
                name: name.to_string(),
                context: self.body_owner,
                root: self.root,
            });
            for m in members {
                let sig = self.label_signature(m.entity);
                if seen_in_proto.insert(sig) && seen_entities.insert(m.entity) {
                    all_candidates.push(m.entity);
                }
            }
        }

        all_candidates
    }

    /// Search a list of protocols for a label-matching member. Used by
    /// param/associated-type member resolution to try direct bounds before
    /// falling back to transitively-expanded bounds.
    ///
    /// Returns:
    ///   - `Ok(Some(entity))` — exactly one candidate matches by labels/arity.
    ///   - `Ok(None)` — no candidates at all (caller may try a broader bound set).
    ///   - `Err(Ambiguous)` — multiple candidates match; genuine ambiguity among
    ///     this bound set, so the caller should propagate rather than widen.
    fn select_bound_candidate(
        &self,
        protocols: &[Entity],
        name: &str,
        arg_labels: &[BindArg<'_>],
    ) -> Result<Option<Entity>, MemberError> {
        if protocols.is_empty() {
            return Ok(None);
        }
        let all_candidates = self.search_protocols_for_member(protocols, name);
        if all_candidates.is_empty() {
            return Ok(None);
        }
        let matches: Vec<Entity> = all_candidates
            .iter()
            .copied()
            .filter(|&c| self.matches_labels(c, arg_labels))
            .collect();
        match matches.len() {
            0 => {
                // If there's exactly one candidate, accept it even when labels
                // don't match so downstream label-checking can report the real
                // "wrong argument label" diagnostic instead of "no member".
                if all_candidates.len() == 1 {
                    Ok(Some(all_candidates[0]))
                } else {
                    Ok(None)
                }
            },
            1 => Ok(Some(matches[0])),
            _ => Err(MemberError::Ambiguous(
                matches.into_iter().map(|e| (e, None, 0)).collect(),
            )),
        }
    }

    /// From a list of candidates, filter by instance (non-static), match labels,
    /// and select a single member. Returns (instance_candidates, chosen_member).
    fn select_member_candidate(
        &self,
        all_candidates: Vec<Entity>,
        args: &[crate::constraint::CallArg],
    ) -> Result<(Vec<Entity>, Entity), MemberError> {
        let instance_candidates: Vec<Entity> = all_candidates
            .into_iter()
            .filter(|&c| !self.ctx.has::<Static>(c))
            .collect();

        if instance_candidates.is_empty() {
            return Err(MemberError::NotFound);
        }

        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let matches: Vec<Entity> = instance_candidates
            .iter()
            .copied()
            .filter(|&c| self.matches_labels(c, &arg_labels))
            .collect();

        let member = match matches.len() {
            0 => {
                if instance_candidates.len() == 1 {
                    instance_candidates[0]
                } else {
                    return Err(MemberError::NotFound);
                }
            },
            1 => matches[0],
            _ => {
                return Err(MemberError::Ambiguous(
                    matches.into_iter().map(|e| (e, None, 0)).collect(),
                ));
            },
        };

        Ok((instance_candidates, member))
    }

    /// Member lookup on an abstract associated type: instance members first,
    /// then static ones. `base_spine` narrows the bound search to the bounds
    /// this receiver's base admits (G17 S4); `None` narrows nothing.
    fn resolve_projection_member(
        &self,
        alias_entity: Entity,
        base_spine: Option<&[Entity]>,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        match self.resolve_assoc_type_member(alias_entity, base_spine, name, args) {
            Err(MemberError::NotFound) => {
                self.resolve_assoc_type_static_member_resolve(alias_entity, base_spine, name, args)
            },
            other => other,
        }
    }

    /// G17 S4 — drop every bound `protocols` holds that the projection's base
    /// does not admit. The per-bound verdict is C4's
    /// [`TypeResolver::assoc_projection_base_admits`], so member lookup and the
    /// conformance answer cannot disagree about which receiver a clause names.
    /// `None` (no comparable base) keeps everything — the module's permit.
    fn retain_base_admitted(
        &self,
        alias_entity: Entity,
        base_spine: Option<&[Entity]>,
        protocols: &mut Vec<Entity>,
    ) {
        let Some(spine) = base_spine else {
            return;
        };
        protocols.retain(|&p| self.assoc_projection_base_admits(alias_entity, p, spine));
    }

    /// Resolve a member on an associated type (TypeAlias entity, e.g., `Iter`, `Item`).
    ///
    /// Associated types in protocols have bounds (e.g., `type Iter: Iterator`).
    /// We collect protocol bounds from:
    /// - The TypeAlias's Conformances component (if present)
    /// - The parent protocol's where clause (`where Iter: Iterator`)
    ///
    /// Then search those protocols for the member, same as resolve_param_member.
    fn resolve_assoc_type_member(
        &self,
        alias_entity: Entity,
        base_spine: Option<&[Entity]>,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        // Prefer direct bounds over expanded bounds (same reason as
        // resolve_param_member — see the comment there).
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let mut direct = self.collect_assoc_type_direct_bounds(alias_entity);
        self.retain_base_admitted(alias_entity, base_spine, &mut direct);
        if let Some(m) = self.select_bound_candidate(&direct, name, &arg_labels)? {
            return self.build_member_resolution(m);
        }
        let mut expanded = self.collect_assoc_type_protocol_bounds(alias_entity);
        self.retain_base_admitted(alias_entity, base_spine, &mut expanded);
        if expanded.is_empty() {
            return Err(MemberError::NotFound);
        }
        let all_candidates = self.search_protocols_for_member(&expanded, name);
        let (_, member) = self.select_member_candidate(all_candidates, args)?;
        self.build_member_resolution(member)
    }

    /// Resolve a STATIC member on an associated type (e.g., `Item.zero`).
    /// Like resolve_assoc_type_member but searches static members only.
    fn resolve_assoc_type_static_member_resolve(
        &self,
        alias_entity: Entity,
        base_spine: Option<&[Entity]>,
        name: &str,
        args: &[crate::constraint::CallArg],
    ) -> Result<MemberResolution, MemberError> {
        let mut bound_protocols = self.collect_assoc_type_protocol_bounds(alias_entity);
        self.retain_base_admitted(alias_entity, base_spine, &mut bound_protocols);
        if bound_protocols.is_empty() {
            return Err(MemberError::NotFound);
        }

        let all_candidates = self.search_protocols_for_member(&bound_protocols, name);

        // Filter to static members only
        let static_candidates: Vec<Entity> = all_candidates
            .into_iter()
            .filter(|&c| self.ctx.has::<Static>(c))
            .collect();

        if static_candidates.is_empty() {
            return Err(MemberError::NotFound);
        }

        // Label matching for static members
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let matches: Vec<Entity> = static_candidates
            .iter()
            .copied()
            .filter(|&c| self.matches_labels(c, &arg_labels))
            .collect();

        let member = match matches.len() {
            0 if static_candidates.len() == 1 => static_candidates[0],
            0 => return Err(MemberError::NotFound),
            1 => matches[0],
            _ => {
                return Err(MemberError::Ambiguous(
                    matches.into_iter().map(|e| (e, None, 0)).collect(),
                ));
            },
        };

        self.build_member_resolution(member)
    }

    /// Collect protocol bounds on an associated type (TypeAlias).
    ///
    /// Searches the TypeAlias's Conformances component, the parent protocol's
    /// where clause, and the owner hierarchy for bounds like `Iter: Iterator`
    /// or `where Item: Equatable`.
    fn collect_assoc_type_protocol_bounds(&self, alias_entity: Entity) -> Vec<Entity> {
        let (mut protocols, mut visited) =
            self.collect_assoc_type_direct_bounds_inner(alias_entity);
        expand_protocol_closure_in_place(self.ctx, self.root, &mut protocols, &mut visited);
        protocols
    }

    /// Direct bounds on an associated type — Conformances, parent protocol's
    /// where clause, and owner-hierarchy where clauses — without walking
    /// parent-protocol or conformance-extension closures.
    fn collect_assoc_type_direct_bounds(&self, alias_entity: Entity) -> Vec<Entity> {
        self.collect_assoc_type_direct_bounds_inner(alias_entity).0
    }

    fn collect_assoc_type_direct_bounds_inner(
        &self,
        alias_entity: Entity,
    ) -> (Vec<Entity>, crate::collections::HashSet<Entity>) {
        let (mut protocols, mut visited, mut checked) =
            self.collect_assoc_type_receiver_free_bounds_inner(alias_entity);

        // Walk from owner upward — function/extension where clauses may also
        // constrain associated types. E.g., `func contains() where Item: Equatable`
        let mut current = Some(self.body_owner);
        while let Some(entity) = current {
            if checked.insert(entity) {
                self.gather_bounds_from_where_clause(
                    alias_entity,
                    entity,
                    &mut protocols,
                    &mut visited,
                );
            }
            current = self.ctx.parent_of(entity);
        }

        (protocols, visited)
    }

    /// The half of [`Self::collect_assoc_type_direct_bounds_inner`] that holds
    /// for **every** receiver: the alias's own `Conformances`
    /// (`type Iter: Iterator`) and the *owning protocol*'s where clause
    /// (`protocol P { type Item }` + `where Item: Equatable`). Both are
    /// statements about the alias itself, so every `X.Item` gets them.
    ///
    /// Split out from the owner-hierarchy walk because that walk is the one
    /// that can name a specific receiver (`where A.Item: Show`) — G17. Returns
    /// the `checked` set so the caller resumes the walk without re-visiting the
    /// parent protocol.
    fn collect_assoc_type_receiver_free_bounds_inner(
        &self,
        alias_entity: Entity,
    ) -> (
        Vec<Entity>,
        crate::collections::HashSet<Entity>,
        crate::collections::HashSet<Entity>,
    ) {
        let mut protocols = Vec::new();
        let mut visited = crate::collections::HashSet::default();
        let mut checked = crate::collections::HashSet::default();

        // Check Conformances on the TypeAlias itself (e.g., `type Iter: Iterator`)
        if let Some(conformances) = self.ctx.get::<Conformances>(alias_entity) {
            for item in &conformances.0 {
                if let ConformanceItem::Positive(ast_ty, ..) = item
                    && let Some(proto) = self.resolve_type_entity(ast_ty)
                    && self.ctx.get::<NodeKind>(proto) == Some(&NodeKind::Protocol)
                    && visited.insert(proto)
                {
                    protocols.push(proto);
                }
            }
        }

        // Check parent protocol's where clause for bounds on this alias.
        // E.g., `protocol Iterable { type Iter }` with `where Iter: Iterator`
        if let Some(parent) = self.ctx.parent_of(alias_entity) {
            checked.insert(parent);
            // Reuse the same where clause extraction — it resolves subjects by entity
            self.gather_bounds_from_where_clause(
                alias_entity,
                parent,
                &mut protocols,
                &mut visited,
            );
        }

        (protocols, visited, checked)
    }

    /// Receiver-free bounds on `alias_entity`, superprotocol closure included.
    fn collect_assoc_type_receiver_free_bounds(&self, alias_entity: Entity) -> Vec<Entity> {
        let (mut protocols, mut visited, _) =
            self.collect_assoc_type_receiver_free_bounds_inner(alias_entity);
        expand_protocol_closure_in_place(self.ctx, self.root, &mut protocols, &mut visited);
        protocols
    }

    /// Does declaring `declared` also grant `wanted`? True for `declared ==
    /// wanted` and for any superprotocol of `declared`, so a clause spelling
    /// `A.Item: Comparable` still answers a `Equatable` query.
    fn protocol_closure_contains(&self, declared: Entity, wanted: Entity) -> bool {
        if declared == wanted {
            return true;
        }
        let mut protocols = vec![declared];
        let mut visited: crate::collections::HashSet<Entity> = protocols.iter().copied().collect();
        expand_protocol_closure_in_place(self.ctx, self.root, &mut protocols, &mut visited);
        protocols.contains(&wanted)
    }

    /// Collect all protocol entities a type parameter is bound to,
    /// from where clauses on the param's parent AND ancestor entities of
    /// the current owner (including transitive protocol inheritance).
    ///
    /// Collect additional protocols from enclosing extension where clauses.
    /// For `extend Filterable where Self: Sortable`, returns `[Sortable]` when
    /// called with `target_protocol = Filterable`.
    fn collect_extension_where_clause_protocols(&self, target_protocol: Entity) -> Vec<Entity> {
        let mut protocols = Vec::new();

        // Walk from owner up to find the enclosing extension
        let mut current = Some(self.body_owner);
        while let Some(entity) = current {
            if self.ctx.get::<NodeKind>(entity) == Some(&NodeKind::Extension) {
                // Check if this extension targets our protocol
                let ext_target = self.ctx.query(kestrel_name_res::ExtensionTargetEntity {
                    extension: entity,
                    root: self.root,
                });
                if ext_target == Some(target_protocol) {
                    // Get where clause bounds where the subject is the target protocol (Self)
                    let clauses = self.ctx.query(crate::where_clauses::WhereClausesOf {
                        entity,
                        root: self.root,
                    });
                    for clause in clauses {
                        if let WhereClause::Bound {
                            subject, protocol, ..
                        } = clause
                        {
                            // `Self: Protocol`. `SelfType` is the spelling the
                            // resolver produces (G17 stage 3a); `Param(target)`
                            // still covers the same clause written with the
                            // protocol's own name. Projections stay skipped —
                            // `Self.Item: P` bounds the *alias*, not `Self`.
                            if matches!(subject, WhereSubject::SelfType)
                                || subject.as_param() == Some(target_protocol)
                            {
                                protocols.push(protocol);
                            }
                        }
                    }
                }
                break; // Found the extension, stop walking
            }
            current = self.ctx.parent_of(entity);
        }

        protocols
    }

    /// Where clauses can live on the param's direct parent (function/method),
    /// on an extension (`extend Array[T] where T: Comparable`), or on any
    /// ancestor entity of the owner being compiled.
    fn collect_param_protocol_bounds(&self, param_entity: Entity) -> Vec<Entity> {
        let (mut protocols, mut visited) = self.collect_param_direct_bounds_inner(param_entity);

        // Walk inherited protocols + extension-added conformances transitively.
        expand_protocol_closure_in_place(self.ctx, self.root, &mut protocols, &mut visited);

        protocols
    }

    /// Copy-semantics of a resolved `TyKind`. DELIBERATE NON-MEMBER of the
    /// shared decision tree in `kestrel-copy-fold` (`instance_semantics`):
    /// this variant is intentionally permissive and arg-independent — no
    /// `ConditionalCopyableParams` fold, `Tuple → Copyable`, `AssocProjection
    /// → NotCopyable` — because it answers a different question ("could this
    /// structurally conform; never block the resolver"), not the
    /// per-instantiation classification. Unifying it would change resolver
    /// behavior. Used to answer Copyable/Cloneable conformance structurally
    /// (those are not declared conformances). Nested args are `TyVar`s the
    /// resolver cannot resolve, but the entity-based queries
    /// (`NominalCopySemantics`, `TypeParamCopyRequirement`) don't need them —
    /// a struct/enum's copy-semantics is a function of its declared fields, and
    /// invariant 1 prevents instantiating a default-param container with a
    /// non-copyable arg in the first place, so the generic (arg-independent)
    /// nominal classification is sufficient here. Only `Tuple` would need the
    /// elements; it is handled permissively (the MIR layer's element-aware
    /// `copy_behavior` + `copy_check` backstop a genuinely non-copyable element).
    fn copy_semantics_of(&self, ty: &TyKind) -> CopySemantics {
        match ty {
            TyKind::SelfType { entity } => kestrel_semantics::self_type_copy_semantics(
                self.ctx,
                *entity,
                self.body_owner,
                self.root,
            ),
            TyKind::Struct { entity, .. } | TyKind::Enum { entity, .. } => {
                self.ctx
                    .query(NominalCopySemantics {
                        entity: *entity,
                        root: self.root,
                    })
                    .semantics
            },
            TyKind::Param { entity } => {
                let context = self.ctx.parent_of(*entity).unwrap_or(*entity);
                match self.ctx.query(TypeParamCopyRequirement {
                    param: *entity,
                    context,
                    root: self.root,
                }) {
                    CopyRequirement::RequiresCloneable => CopySemantics::Cloneable,
                    CopyRequirement::RequiresCopyable => CopySemantics::Copyable,
                    CopyRequirement::MayBeNonCopyable => CopySemantics::NotCopyable,
                }
            },
            // Protocol existentials / `some P` are Copyable. An abstract
            // associated projection is conservatively NotCopyable here (not
            // known to be copyable) — UNLIKE `ty_copy_semantics`, which makes
            // it Copyable-by-default; see this function's doc comment.
            TyKind::Protocol { .. } => CopySemantics::Copyable,
            // `some P and not Copyable` may hide a move-only underlier.
            TyKind::Opaque { not_copyable, .. } => {
                if *not_copyable {
                    CopySemantics::NotCopyable
                } else {
                    CopySemantics::Copyable
                }
            },
            TyKind::AssocProjection { .. } => CopySemantics::NotCopyable,
            TyKind::RawExistential { bounds, .. } => {
                kestrel_semantics::raw_existential_copy_semantics(
                    self.ctx,
                    bounds.iter().map(|(protocol, _)| *protocol),
                    self.root,
                )
            },
            // A closure value's copy class is its KIND's (plan D6) — the twin
            // of the `solver_copy_class` arm.
            TyKind::Function { kind, .. } => kestrel_copy_fold::fn_kind_semantics(*kind),
            // A closure literal's own type is move-only for now: its
            // environment may hold `&mutating` views or owned captures.
            TyKind::Closure { .. } => CopySemantics::NotCopyable,
            // Tuple elements aren't resolvable here; Never/Error and reducible
            // aliases never block a Copyable bound. Permissive — the MIR layer
            // is element-aware for the cases that matter.
            // Ref: never a stored value (decay copies the POINTEE; the copy
            // guards judge that copy) — permissive like the others.
            TyKind::Tuple(_)
            | TyKind::TypeAlias { .. }
            | TyKind::Ref { .. }
            | TyKind::Never
            | TyKind::Error => CopySemantics::Copyable,
        }
    }

    /// Collect only the protocols directly listed as bounds on `param_entity`
    /// in where clauses on the param's parent and the owner hierarchy.
    /// Does NOT walk parent-protocol inheritance or conformance extensions.
    /// Used to prefer direct bounds when a method name is declared on both a
    /// direct bound and an expanded bound (e.g., Equatable.equals vs Equal.equals
    /// reached via `extend Equatable: Equal[Self]`).
    fn collect_param_direct_bounds(&self, param_entity: Entity) -> Vec<Entity> {
        self.collect_param_direct_bounds_inner(param_entity).0
    }

    fn collect_param_direct_bounds_inner(
        &self,
        param_entity: Entity,
    ) -> (Vec<Entity>, crate::collections::HashSet<Entity>) {
        let mut protocols = Vec::new();
        let mut visited = crate::collections::HashSet::default();
        let mut checked = crate::collections::HashSet::default();

        // Check param's direct parent (function/method that declares the type param)
        if let Some(parent) = self.ctx.parent_of(param_entity) {
            checked.insert(parent);
            self.gather_bounds_from_where_clause(
                param_entity,
                parent,
                &mut protocols,
                &mut visited,
            );
        }

        // Walk from owner upward to find extension/protocol where clauses
        // that also constrain this type param. E.g., the method being compiled
        // is inside `extend Array[T] where T: Comparable`, and T is Array's param.
        let mut current = Some(self.body_owner);
        while let Some(entity) = current {
            if checked.insert(entity) {
                self.gather_bounds_from_where_clause(
                    param_entity,
                    entity,
                    &mut protocols,
                    &mut visited,
                );
            }
            current = self.ctx.parent_of(entity);
        }

        (protocols, visited)
    }

    /// Extract protocol bounds for `param_entity` from a single entity's WhereClause.
    ///
    /// **G17 S2 — scope.** The clause is *written on* `entity`, so its names
    /// mean whatever they mean in `entity`'s own scope, not in the body that
    /// happens to be under inference. Resolving them against `self.body_owner`
    /// (what this did before) let a method-local type parameter named `Item`
    /// capture a clause written about the protocol's `Item`, in both
    /// directions: the local param wrongly *gained* the bound and the real
    /// subject wrongly *lost* it. Per-holder resolution *is* the scope check —
    /// a name that does not resolve in `entity`'s scope cannot bind
    /// `param_entity` — so this also subsumes the "ancestor chain" leak for
    /// `TypeParameter` subjects; the walk itself (`body_owner` + ancestors)
    /// stays as it was, because that walk answers the different question of
    /// *which clauses are in force here*.
    ///
    /// **G29 — structure.** The clause is read through
    /// [`Self::where_clause_bounds_on`], not re-derived from the raw AST: a
    /// by-name re-resolution of `T.Out` picked the first `Out` in source order
    /// (`R.Out` through `Q` when the clause means `P.Out`) and re-granted
    /// bounds the structured layer had dropped as ambiguous (E479).
    fn gather_bounds_from_where_clause(
        &self,
        param_entity: Entity,
        entity: Entity,
        protocols: &mut Vec<Entity>,
        visited: &mut crate::collections::HashSet<Entity>,
    ) {
        for proto in self.where_clause_bounds_on(param_entity, entity) {
            if visited.insert(proto) {
                protocols.push(proto);
            }
        }
    }

    /// The protocols the clauses **written** on `entity` bound `param_entity`
    /// by, read off the structured `ExplicitWhereClauses` (G29 / G17's raw-AST
    /// half). A subject matches on its entity — the param itself, or a
    /// projection's tail associated type — so a clause resolution dropped
    /// (E479/E440) grants nothing here. `ExplicitWhereClauses`, not
    /// `WhereClausesOf`: the implicit `Copyable`/`Static` bounds are not
    /// written clauses (G17 `plan-scope.md` Q1).
    fn where_clause_bounds_on(&self, param_entity: Entity, entity: Entity) -> Vec<Entity> {
        let resolution = self.ctx.query(crate::where_clauses::ExplicitWhereClauses {
            entity,
            root: self.root,
        });
        resolution
            .clauses
            .iter()
            .filter_map(|clause| match clause {
                WhereClause::Bound {
                    subject, protocol, ..
                } if subject.tail() == Some(param_entity) => Some(*protocol),
                _ => None,
            })
            .collect()
    }

    /// Rank ambiguous candidates by extension specificity.
    /// Returns the winning candidate if one extension is strictly more specific.
    /// Specificity = number of concrete (non-type-parameter) type args in the extension target.
    /// Rank candidates by extension specificity (most specific first).
    /// Returns (candidate, from_extension) pairs sorted descending by concrete type arg count.
    fn rank_by_extension_specificity(
        &self,
        matches: &[Entity],
        candidate_extensions: &[(Entity, Entity)],
    ) -> Vec<(Entity, Option<Entity>, usize)> {
        let mut scored: Vec<(Entity, Option<Entity>, usize)> = Vec::new();

        for &candidate in matches {
            let ext = candidate_extensions
                .iter()
                .find(|(c, _)| *c == candidate)
                .map(|&(_, e)| e);

            let specificity = ext
                .and_then(|e| {
                    self.ctx.query(LowerExtensionTargetTypeArgs {
                        extension: e,
                        root: self.root,
                    })
                })
                .map(|args| {
                    args.iter()
                        .filter(|t| !matches!(t, HirTy::Param(..)))
                        .count()
                })
                .unwrap_or(0);

            scored.push((candidate, ext, specificity));
        }

        scored.sort_by_key(|(_, _, s)| std::cmp::Reverse(*s));
        scored
    }
}
