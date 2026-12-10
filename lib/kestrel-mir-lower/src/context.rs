//! Lowering context — central state during HIR → MIR lowering.

use kestrel_ast_builder::{
    Callable, EnclosingContainer, MutatingAccessor, Name, NodeKind, ReceiverKind, Settable,
    Subscript,
};
use kestrel_hecs::{Entity, QueryContext, QueryFn, World};
use kestrel_mir::{
    FieldIdx, MirModule, MirTy, ParamConvention, TyId, VariantIdx, WitnessMethodKey,
};
use kestrel_name_res::ExtensionTargetEntity;

use kestrel_ast_builder::qualified_name;

/// Central state maintained during lowering.
pub struct LowerCtx<'w> {
    pub world: &'w World,
    pub query: QueryContext<'w>,
    pub root: Entity,
    pub module: MirModule,
    pub closure_counter: u32,
    synthetic_counter: u32,
    /// The module-wide no-op retain/release shim used by capture-free
    /// `escaping` closure values (see `body/closure_box.rs`). Synthesized on
    /// first use so a module with no escaping closures gains nothing.
    pub escaping_nop_shim: Option<Entity>,
    /// Existential thunks and table templates built so far.
    pub existentials: crate::existential::ExistentialState,
    /// The environment struct entity of each closure literal that has its
    /// own type (`some` holders), keyed by its site (owner body, literal).
    /// Allocated on first sight: a caller may lower the type (through an
    /// opaque return) before the owner's body builds the struct.
    closure_types: std::collections::HashMap<(Entity, kestrel_hir::body::HirExprId), Entity>,
}

impl<'w> LowerCtx<'w> {
    pub fn new(world: &'w World, root: Entity, name: &str) -> Self {
        let query = world.query_context();
        // Resolve the copy/clone lang items once here: MIR has no `World`, so
        // without this it falls back to matching protocol names by suffix.
        let mut module = MirModule::new(name);
        module.copyable_protocol = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::Copyable,
            root,
        });
        module.cloneable_protocol = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::Cloneable,
            root,
        });
        module.static_protocol = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::Static,
            root,
        });
        module.sized_protocol = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::Sized,
            root,
        });
        // Implicit-condition lowering needs both of these at *every* branch
        // site (~1835 in a trivial stdlib program), so resolve them once here
        // rather than re-querying per branch.
        module.boolean_conditional_protocol = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::BooleanConditional,
            root,
        });
        module.bool_struct = query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::Bool,
            root,
        });
        Self {
            world,
            query,
            root,
            module,
            closure_counter: 0,
            synthetic_counter: 0,
            escaping_nop_shim: None,
            existentials: Default::default(),
            closure_types: Default::default(),
        }
    }

    /// The environment struct entity that is closure literal `expr`'s own
    /// type (see `closure_types`).
    pub fn closure_type_entity(
        &mut self,
        owner: Entity,
        expr: kestrel_hir::body::HirExprId,
    ) -> Entity {
        if let Some(&entity) = self.closure_types.get(&(owner, expr)) {
            return entity;
        }
        let entity = self.next_synthetic_entity();
        self.closure_types.insert((owner, expr), entity);
        entity
    }

    /// Register an entity's qualified name in the module's name map.
    pub fn register_name(&mut self, entity: Entity) -> String {
        let name = qualified_name(self.world, entity);
        self.module.register_name(entity, name.clone());
        name
    }

    /// Record a nominal type marked `@observabledrop` (dropping it has an
    /// observable effect). Called from struct and enum lowering.
    pub fn record_observable_drop(&mut self, entity: Entity) {
        if kestrel_ast_builder::attrs::attrs_of(&self.query, entity).is_observable_drop() {
            self.module.observable_drop.insert(entity);
        }
    }

    /// Intern a MirTy into the arena, returning its TyId.
    pub fn intern(&mut self, ty: MirTy) -> TyId {
        self.module.ty_arena.intern(ty)
    }

    /// Generate a unique synthetic entity for closures, thunks, etc.
    /// Uses the high end of the u32 range to avoid collisions with real entities.
    pub fn next_synthetic_entity(&mut self) -> Entity {
        let id = self.synthetic_counter;
        self.synthetic_counter += 1;
        let entity = Entity::from_raw(u32::MAX / 2 - id);
        debug_assert!(
            entity.index() > 1_000_000,
            "synthetic entity space exhausted or colliding with real entities"
        );
        entity
    }

    /// Resolve a stored field name to its FieldIdx within a lowered StructDef.
    ///
    /// The struct must already be lowered (items phase completes before bodies).
    /// Panics if the struct or field is not found — field names are validated
    /// upstream by name resolution.
    pub fn resolve_field_idx(&self, struct_entity: Entity, field_name: &str) -> Option<FieldIdx> {
        let def = self.module.structs.get(&struct_entity)?;
        let idx = def.fields.iter().position(|f| f.name == field_name)?;
        Some(FieldIdx::new(idx))
    }

    /// The `NodeKind::Field` member of nominal `owner` named `name` (stored
    /// or computed).
    pub fn field_named(&self, owner: Entity, name: &str) -> Option<Entity> {
        self.world.children_of(owner).iter().copied().find(|&c| {
            self.world.get::<NodeKind>(c) == Some(&NodeKind::Field)
                && self.world.get::<Name>(c).is_some_and(|n| n.0 == name)
        })
    }

    /// The `FieldIdx` of stored field entity `field` in its owner's lowered
    /// struct.
    pub fn field_idx_of(&self, field: Entity) -> Option<FieldIdx> {
        let owner = self.world.parent_of(field)?;
        let name = &self.world.get::<Name>(field)?.0;
        self.resolve_field_idx(owner, name)
    }

    pub fn resolve_field_ty(&self, struct_entity: Entity, field_idx: FieldIdx) -> Option<TyId> {
        let def = self.module.structs.get(&struct_entity)?;
        def.fields.get(field_idx.index()).map(|f| f.ty)
    }

    /// The VariantIdx of an enum case entity: its position among its enum's
    /// cases, the order `enum_lower` lowers them in.
    pub fn variant_idx_of_case(&self, case: Entity) -> Option<VariantIdx> {
        let owner = self.world.parent_of(case)?;
        self.world
            .children_of(owner)
            .iter()
            .filter(|&&c| self.world.get::<NodeKind>(c) == Some(&NodeKind::EnumCase))
            .position(|&c| c == case)
            .map(VariantIdx::new)
    }

    /// The VariantIdx of a builtin-tagged case (`Builtin::OptionalNoneCase`),
    /// identified by its tag, never by its spelling.
    pub fn builtin_variant_idx(&self, case: kestrel_hir::Builtin) -> Option<VariantIdx> {
        let entity = self.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: case,
            root: self.root,
        })?;
        self.variant_idx_of_case(entity)
    }

    /// The (success, failure) case indices of an effectful init's result:
    /// `Optional`'s `Some`/`None` for a failable init, `Result`'s `Ok`/`Err`
    /// for a throwing one. `None` when std (which tags them) isn't loaded.
    pub fn effect_variant_idxs(
        &self,
        effect: &kestrel_ast_builder::InitEffect,
    ) -> Option<(VariantIdx, VariantIdx)> {
        use kestrel_ast_builder::InitEffect;
        use kestrel_hir::Builtin;
        let (success, failure) = match effect {
            InitEffect::Failable => (Builtin::OptionalSomeCase, Builtin::OptionalNoneCase),
            InitEffect::Throwing => (Builtin::ResultOkCase, Builtin::ResultErrCase),
        };
        Some((
            self.builtin_variant_idx(success)?,
            self.builtin_variant_idx(failure)?,
        ))
    }

    /// Resolve an enum case name to its VariantIdx within a lowered EnumDef.
    pub fn resolve_variant_idx(&self, enum_entity: Entity, case_name: &str) -> Option<VariantIdx> {
        let def = self.module.enums.get(&enum_entity)?;
        let idx = def.cases.iter().position(|c| c.name == case_name)?;
        Some(VariantIdx::new(idx))
    }

    // --- hECS query wrappers ---

    /// Check if an entity is a protocol method (direct or extension default).
    /// Returns the protocol entity if so.
    pub fn is_protocol_method(&self, entity: Entity) -> Option<Entity> {
        self.query.query(IsProtocolMethod {
            entity,
            root: self.root,
        })
    }

    /// Build a WitnessMethodKey for a protocol method entity.
    ///
    /// Uses the entity's Name + Callable param labels to construct a key
    /// that matches the witness table's binding keys.
    pub fn witness_method_key(&self, entity: Entity) -> WitnessMethodKey {
        if self.world.get::<NodeKind>(entity) == Some(&NodeKind::RefAccessor) {
            return self.witness_ref_key(entity);
        }
        let name = self
            .world
            .get::<Name>(entity)
            .map(|n| n.0.clone())
            .unwrap_or_else(|| {
                if self.world.get::<Subscript>(entity).is_some() {
                    "subscript".to_string()
                } else {
                    "init".to_string()
                }
            });
        let labels = self
            .world
            .get::<Callable>(entity)
            .map(|c| c.params.iter().map(|p| p.label.clone()).collect())
            .unwrap_or_default();
        WitnessMethodKey::new(name, labels)
    }

    /// The witness key of the `@builtin`-tagged requirement `builtin` — how
    /// the compiler names a requirement it calls itself (`boolValue`,
    /// `report`, `consumePointee`), never a string literal. `None` without
    /// the stdlib tag.
    pub fn builtin_witness_key(&self, builtin: kestrel_hir::Builtin) -> Option<WitnessMethodKey> {
        let requirement = self.query.query(kestrel_name_res::ResolveBuiltin {
            builtin,
            root: self.root,
        })?;
        Some(self.witness_method_key(requirement))
    }

    /// Every member of `type_entity` (its own body and its extensions) that
    /// can witness `requirement`: same node kind, same witness key. Callers
    /// that need one answer must reject zero or several matches themselves —
    /// "first hit wins" is what made selection depend on declaration order.
    pub fn witness_candidates(&self, type_entity: Entity, requirement: Entity) -> Vec<Entity> {
        let key = self.witness_method_key(requirement);
        let kind = self.query.get::<NodeKind>(requirement).cloned();
        let mut parents = vec![type_entity];
        parents.extend(
            self.query
                .query(kestrel_name_res::extensions::ExtensionsFor {
                    target: type_entity,
                    root: self.root,
                }),
        );
        parents
            .into_iter()
            .flat_map(|parent| self.query.children_of(parent).to_vec())
            .filter(|&child| {
                self.query.get::<NodeKind>(child) == kind.as_ref()
                    && self.witness_method_key(child) == key
            })
            .collect()
    }

    /// Build a WitnessMethodKey for a Setter entity by deriving
    /// `"{parent_name}.set"` from the parent Field/Subscript.
    /// Uses the parent's labels (not the setter's own Callable params)
    /// to match the witness table key built by witness_lower.rs.
    /// A bodyless `{ get set }` protocol requirement has no Setter child and
    /// stands for its own setter (see `requirement_setter`): its key is
    /// derived from the requirement itself.
    pub fn witness_setter_key(&self, setter: Entity) -> WitnessMethodKey {
        let parent = match self.world.get::<NodeKind>(setter) {
            Some(NodeKind::Setter) => self.world.parent_of(setter),
            _ => Some(setter),
        };
        let parent_key = parent
            .map(|p| self.witness_method_key(p))
            .unwrap_or_else(|| WitnessMethodKey::simple("unknown"));
        WitnessMethodKey::new(format!("{}.set", parent_key.name), parent_key.labels)
    }

    /// Build a WitnessMethodKey for a RefAccessor entity: `"{parent}.ref"` or
    /// `"{parent}.mutref"`, with the parent's labels, like the setter key.
    /// Witness tables bind the same keys (witness_lower.rs).
    pub fn witness_ref_key(&self, accessor: Entity) -> WitnessMethodKey {
        let parent_key = self
            .world
            .parent_of(accessor)
            .map(|p| self.witness_method_key(p))
            .unwrap_or_else(|| WitnessMethodKey::simple("unknown"));
        let mutating = self.world.get::<MutatingAccessor>(accessor).is_some();
        WitnessMethodKey::new(
            ref_witness_name(&parent_key.name, mutating),
            parent_key.labels,
        )
    }

    /// A settable protocol property requirement (`var n: Int64 { get set }`)
    /// with no Setter child: it is its own witness-dispatched setter
    /// (`"n.set"`). `None` for any other member.
    pub fn requirement_setter(&self, member: Entity) -> Option<Entity> {
        if self.world.get::<NodeKind>(member) != Some(&NodeKind::Field)
            || self.world.get::<Settable>(member).is_none()
            || self.find_setter_child(member).is_some()
        {
            return None;
        }
        let parent = self.world.parent_of(member)?;
        (self.world.get::<NodeKind>(parent) == Some(&NodeKind::Protocol)).then_some(member)
    }

    /// Find a `NodeKind::Setter` child of a Field or Subscript entity.
    pub fn find_setter_child(&self, parent: Entity) -> Option<Entity> {
        self.world
            .children_of(parent)
            .iter()
            .copied()
            .find(|&e| self.world.get::<NodeKind>(e) == Some(&NodeKind::Setter))
    }

    /// The `mutating ref` a plain `=` on `member` stores through. `None`
    /// when it has none, or when it is failable with a `set`: there `=` may
    /// target a missing place, so the setter (`newValue: Optional[T]`) takes
    /// it, and the `mutating ref` serves `&mutating` binders only.
    pub fn assignment_ref_accessor(&self, member: Entity) -> Option<Entity> {
        if self
            .world
            .get::<kestrel_ast_builder::Failable>(member)
            .is_some()
            && self.find_setter_child(member).is_some()
        {
            return None;
        }
        self.find_ref_accessor_child(member, true)
    }

    /// Find a `NodeKind::RefAccessor` child of a Field or Subscript entity
    /// (`mutating` selects the `mutating ref` vs the shared `ref` accessor).
    pub fn find_ref_accessor_child(&self, parent: Entity, mutating: bool) -> Option<Entity> {
        self.world.children_of(parent).iter().copied().find(|&e| {
            self.world.get::<NodeKind>(e) == Some(&NodeKind::RefAccessor)
                && self.world.get::<MutatingAccessor>(e).is_some() == mutating
        })
    }

    /// The receiver convention a member READ passes to its provider (`get`
    /// body or `ref` accessor): `MutBorrow` for a `modifying get` /
    /// `modifying ref` provider, whose receiver is mutable, else `Borrow`.
    pub fn read_receiver_convention(&self, provider: Entity) -> ParamConvention {
        let mutating = self
            .world
            .get::<Callable>(provider)
            .and_then(|c| c.receiver.as_ref())
            .is_some_and(|r| matches!(r, ReceiverKind::Mutating));
        if mutating {
            ParamConvention::MutBorrow
        } else {
            ParamConvention::Borrow
        }
    }

    /// Consume the context and return the built MIR module.
    pub fn finish(self) -> MirModule {
        self.module
    }
}

/// The witness slot name of a place requirement's `ref` / `mutating ref`
/// accessor: `"{member}.ref"` / `"{member}.mutref"`.
pub fn ref_witness_name(member: &str, mutating: bool) -> String {
    format!("{member}.{}", if mutating { "mutref" } else { "ref" })
}

/// The inverse of [`ref_witness_name`]: `(member, mutating)` for a ref
/// accessor slot name, `None` for any other key.
pub fn parse_ref_witness_name(name: &str) -> Option<(&str, bool)> {
    name.strip_suffix(".mutref")
        .map(|m| (m, true))
        .or_else(|| name.strip_suffix(".ref").map(|m| (m, false)))
}

// === IsProtocolMethod query ===

/// Cached query: does `entity` live on a protocol (as a direct member or
/// a protocol extension default)?
///
/// Returns `Some(protocol_entity)` if so, `None` otherwise. This replaces
/// 8 scattered parent-chain walks in the old lowerer with a single memoized
/// query.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct IsProtocolMethod {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for IsProtocolMethod {
    type Output = Option<Entity>;

    fn execute(&self, ctx: &QueryContext<'_>) -> Option<Entity> {
        // EnclosingContainer jumps straight to the container for setters;
        // everything else uses the direct parent.
        let parent = ctx
            .get::<EnclosingContainer>(self.entity)
            .map(|ec| ec.0)
            .or_else(|| ctx.parent_of(self.entity))?;
        match ctx.get::<NodeKind>(parent)? {
            NodeKind::Protocol => Some(parent),
            NodeKind::Extension => {
                let target = ctx.query(ExtensionTargetEntity {
                    extension: parent,
                    root: self.root,
                })?;
                match ctx.get::<NodeKind>(target)? {
                    NodeKind::Protocol => Some(target),
                    _ => None,
                }
            },
            _ => None,
        }
    }
}

// `RetRefPointerDerived` (the ptr_ref/ptr_mut_ref thin-wrapper query that
// stamps PointerDerived roots at call sites) moved to kestrel-type-infer so
// the analyze crate's dangle lint (E504) can share it — see
// `kestrel_type_infer::RetRefPointerDerived`.
