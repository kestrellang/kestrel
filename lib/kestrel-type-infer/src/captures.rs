//! Closure capture analysis — place-based (disjoint) capture plans.
//!
//! Single source of truth for "what does each closure capture". Runs
//! *after* type inference (it needs field resolutions + types), so it can
//! capture the *place* `self.cap` (a stored `Int64` field) by value instead
//! of capturing the whole `self`. That is what lets a closure over a
//! non-Copyable receiver compile: the receiver is never duplicated.
//!
//! Consumed by:
//! - MIR lowering (`kestrel-mir-lower`): env-struct fields, parent-side
//!   projection, and body rewriting (read the env value for `self.cap`).
//! - `kestrel-analyze` `ClosureAnalyzer` (E603): each place's `writes`.
//!
//! A write is any mutating use (`crate::mutating_use`), not just `=`: `+=`,
//! a `mutating` method, a `mutating` argument and a `modifying` read all make
//! a `Write` capture.
//!
//! The analysis follows RFC 2229 ("disjoint closure captures"): it records the
//! *maximal* place each access touches, then reduces per root local to the
//! minimal set of disjoint prefixes. A whole-local use of a root collapses all
//! of that root to a single whole-local capture (the safety fallback, which
//! preserves the historical behavior for non-place receivers).

use crate::collections::{HashMap, HashSet};
use std::sync::Arc;

use kestrel_ast_builder::{Callable, NodeKind, Static};
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir::body::{
    HirBlock, HirClosureParam, HirExpr, HirExprId, HirPat, HirPatId, HirStmt, HirStmtId,
};
use kestrel_hir::res::LocalId;
use kestrel_hir_lower::LowerBody;

use crate::InferBody;
use crate::result::{ResolvedTy, TypedBody};
use kestrel_ast::FnTypeKind;

// ===== Capture-plan data model =====

/// One projection step along an access path.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ProjElem {
    /// A stored struct field, identified by its resolved field entity.
    Field(Entity),
    /// A tuple element by index.
    TupleIndex(u32),
}

/// A captured place: a root local plus an ordered projection path.
/// An empty `path` means the whole local is captured.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct PlaceKey {
    pub root: LocalId,
    pub path: Vec<ProjElem>,
}

impl PlaceKey {
    pub fn whole(root: LocalId) -> Self {
        PlaceKey {
            root,
            path: Vec::new(),
        }
    }

    pub fn is_whole(&self) -> bool {
        self.path.is_empty()
    }

    /// True if `self.path` is a (non-strict) prefix of `other.path` and they
    /// share the same root. Public because the move checker's freeze rule
    /// (E507) tests a destroyed place against the frozen set for OVERLAP in
    /// either direction (plan D8: the freeze is place-granular).
    pub fn is_prefix_of(&self, other: &PlaceKey) -> bool {
        self.root == other.root
            && self.path.len() <= other.path.len()
            && self.path.iter().zip(&other.path).all(|(a, b)| a == b)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CaptureKind {
    /// Read-only access — by-copy when the projected type is Copyable.
    Read,
    /// The place (or a sub-place) is written through the closure — must be
    /// captured by reference so the write is observable.
    Write,
}

/// A single resolved capture in a closure's plan.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct CapturedPlace {
    pub key: PlaceKey,
    pub kind: CaptureKind,
    /// A representative access expression for this place — the `self.cap`
    /// `HirExpr::Field` (or the root `Local` for whole-local captures). MIR
    /// lowering walks its HIR chain to resolve field indices and the
    /// projected type. Not part of place identity.
    pub repr: HirExprId,
    /// Every expression that writes this place or a sub-place, in source
    /// order (an assignment target, a `mutating` receiver or argument). E603
    /// reports each one in a normal closure.
    pub writes: Vec<HirExprId>,
}

/// Per-body capture plan: each closure `HirExprId` → its captured places,
/// in deterministic order.
#[derive(Clone, Debug, Default)]
pub struct ClosureCaptureMap {
    map: HashMap<HirExprId, Vec<CapturedPlace>>,
}

impl ClosureCaptureMap {
    /// The captures for a given closure expression (empty if none / unknown).
    pub fn get(&self, closure: HirExprId) -> &[CapturedPlace] {
        self.map.get(&closure).map_or(&[], |v| v.as_slice())
    }
}

/// Deterministic hash: sort closures by raw id, then hash each place vector
/// (vectors are already in deterministic order). Mirrors `TypedBody`'s manual
/// `Hash` so memoization is stable across runs.
impl std::hash::Hash for ClosureCaptureMap {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        let mut pairs: Vec<_> = self.map.iter().collect();
        pairs.sort_by_key(|(k, _)| k.raw());
        for (k, places) in pairs {
            k.hash(state);
            places.hash(state);
        }
    }
}

// ===== ClosureCaptures query =====

/// Query: compute the place-based capture plan for every closure in a body.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct ClosureCaptures {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for ClosureCaptures {
    // Arc-wrapped: memo cache hits clone the Output, so share one allocation
    // instead of deep-copying the per-body capture map.
    type Output = Arc<ClosureCaptureMap>;

    fn describe(&self) -> String {
        format!("ClosureCaptures(entity={:?})", self.entity)
    }

    fn execute(&self, query_ctx: &QueryContext<'_>) -> Arc<ClosureCaptureMap> {
        let Some(hir) = query_ctx.query(LowerBody {
            entity: self.entity,
            root: self.root,
        }) else {
            return Arc::new(ClosureCaptureMap::default());
        };
        let Some(typed) = query_ctx.query(InferBody {
            entity: self.entity,
            root: self.root,
        }) else {
            return Arc::new(ClosureCaptureMap::default());
        };

        let mut map = HashMap::default();
        for (expr_id, expr) in hir.exprs.iter() {
            if let HirExpr::Closure { params, body, .. } = expr {
                let places = analyze_closure(query_ctx, self.root, &typed, &hir, params, body);
                map.insert(expr_id, places);
            }
        }
        Arc::new(ClosureCaptureMap { map })
    }
}

/// The kind each closure literal's body implies, for the literals typed
/// `Normal` that write a capture: `mutating` (docs/design/closures.md,
/// Inference). `InferBody` feeds these back as `closure_kind_hints` and
/// re-infers, so a literal with no expected type is built at its real kind; an
/// expected normal type still retrofits it back, and E603 reports the write.
pub(crate) fn implied_closure_kinds(
    world: &QueryContext<'_>,
    root: Entity,
    typed: &TypedBody,
    hir: &kestrel_hir::body::HirBody,
) -> HashMap<HirExprId, kestrel_ast::FnTypeKind> {
    let mut kinds = HashMap::default();
    for (expr_id, expr) in hir.exprs.iter() {
        let HirExpr::Closure { params, body, .. } = expr else {
            continue;
        };
        let sig = match typed.expr_types.get(&expr_id) {
            Some(ResolvedTy::Closure { sig, .. }) => sig.as_ref(),
            other => match other {
                Some(t) => t,
                None => continue,
            },
        };
        if !matches!(
            sig,
            ResolvedTy::Function {
                kind: kestrel_ast::FnTypeKind::Normal,
                ..
            }
        ) {
            continue;
        }
        let places = analyze_closure(world, root, typed, hir, params, body);
        if places.iter().any(|p| !p.writes.is_empty()) {
            kinds.insert(expr_id, kestrel_ast::FnTypeKind::Mutating);
        }
    }
    kinds
}

// ===== Shared place resolution (also used by MIR lowering) =====

/// True if `entity` is a *stored instance field* (not a getter, computed
/// property, static, or protocol property). Mirrors the discrimination in
/// `kestrel-mir-lower` `lower_field_access`.
pub fn resolved_is_stored_field(world: &QueryContext<'_>, entity: Entity) -> bool {
    if world.get::<Callable>(entity).is_some() {
        return false; // getter / computed property
    }
    if world.get::<Static>(entity).is_some() {
        return false; // static stored field — not an instance place
    }
    if world.get::<NodeKind>(entity) != Some(&NodeKind::Field) {
        return false;
    }
    // A `NodeKind::Field` whose parent is a protocol is a protocol property
    // (witness-dispatched), not a stored field.
    if let Some(parent) = world.parent_of(entity)
        && world.get::<NodeKind>(parent) == Some(&NodeKind::Protocol)
    {
        return false;
    }
    true
}

/// True if `entity` is a stored field with `willSet` / `didSet` observers.
/// Writes to it must go through its observer setter, so it is never a raw
/// write place: MIR routes writes through the setter (`write_setter`), and a
/// closure captures the field's receiver rather than the field's storage.
pub fn is_observed_field(world: &QueryContext<'_>, entity: Entity) -> bool {
    world.children_of(entity).iter().any(|&child| {
        world
            .get::<kestrel_ast_builder::ObserverSetter>(child)
            .is_some()
    })
}

/// Roots an OWNING closure (`escaping`/`consuming`) can capture field by
/// field: every capture of the root is a read of a projected place. Such a
/// closure moves (or copies) just those fields and leaves the rest of the
/// local in place (docs/design/partial-moves.md, phase 4); any whole
/// or written capture takes the whole local. The single rule MIR lowering
/// (`plan_slots`) and the move checker both apply, so they agree on what moved.
pub fn field_capturable_roots(plan: &[CapturedPlace]) -> HashSet<LocalId> {
    let mut roots: HashSet<LocalId> = plan.iter().map(|cp| cp.key.root).collect();
    for cp in plan {
        if cp.key.is_whole() || cp.kind != CaptureKind::Read {
            roots.remove(&cp.key.root);
        }
    }
    roots
}

/// For a `match` (or `if let`/`while let`) on an owned place whose arm
/// patterns only destructure structs and tuples on the way to their bindings,
/// the place each by-value binding names (`match p { P(a: x, ..) => … }`:
/// `x` ↦ `p.a`). Such a match — or `let`/parameter destructure — moves just
/// those places and leaves the rest of the scrutinee in place
/// (docs/design/partial-moves.md rule 7). `None` when the scrutinee is not a
/// place, or a pattern reaches a binding through an enum variant, array or
/// `@` binding — those consume the whole scrutinee.
///
/// The single rule MIR lowering and the move checker both apply. Callers
/// keep only the bindings whose type actually moves (non-Copyable).
pub fn match_bound_places(
    world: &QueryContext<'_>,
    typed: &TypedBody,
    hir: &kestrel_hir::body::HirBody,
    scrutinee: HirExprId,
    arms: &[kestrel_hir::body::HirMatchArm],
    source: kestrel_hir::body::MatchSource,
) -> Option<Vec<(LocalId, PlaceKey)>> {
    let _ = source;
    let base = place_key_of(world, typed, hir, scrutinee)?;
    let ty = typed.expr_types.get(&scrutinee).cloned();
    let mut out = Vec::new();
    for arm in arms {
        bound_places(world, hir, arm.pattern, base.clone(), ty.clone(), &mut out)?;
    }
    Some(out)
}

/// `ty` is the type of the place at `here` when it is known (it is carried
/// through tuple elements; a struct field's type is not needed and dropped),
/// so a tuple pattern's suffix after `..` can be indexed from the end.
fn bound_places(
    world: &QueryContext<'_>,
    hir: &kestrel_hir::body::HirBody,
    pat: kestrel_hir::body::HirPatId,
    here: PlaceKey,
    ty: Option<crate::result::ResolvedTy>,
    out: &mut Vec<(LocalId, PlaceKey)>,
) -> Option<()> {
    use crate::result::ResolvedTy;
    use kestrel_hir::body::HirPat;
    match &hir.pats[pat] {
        HirPat::Binding { local, by_ref, .. } => {
            if by_ref.is_none() {
                out.push((*local, here));
            }
        },
        HirPat::Wildcard { .. } | HirPat::Literal { .. } | HirPat::Range { .. } => {},
        HirPat::Tuple { prefix, suffix, .. } => {
            let elems = match &ty {
                Some(ResolvedTy::Tuple(elems)) => Some(elems.clone()),
                _ => None,
            };
            // A suffix after `..` counts from the end: it needs the arity.
            let suffix_start = match (&elems, suffix.is_empty()) {
                (_, true) => 0,
                (Some(elems), false) => elems.len().checked_sub(suffix.len())?,
                (None, false) => return None,
            };
            let positioned = prefix.iter().enumerate().chain(
                suffix
                    .iter()
                    .enumerate()
                    .map(|(i, p)| (suffix_start + i, p)),
            );
            for (i, &p) in positioned {
                let mut at = here.clone();
                at.path.push(ProjElem::TupleIndex(i as u32));
                let elem_ty = elems.as_ref().and_then(|e| e.get(i).cloned());
                bound_places(world, hir, p, at, elem_ty, out)?;
            }
        },
        HirPat::Struct { entity, fields, .. } => {
            for f in fields {
                let sub = f.pattern?;
                let name = f.field_name.as_str()?;
                let field = world.children_of(*entity).iter().copied().find(|&c| {
                    resolved_is_stored_field(world, c)
                        && world
                            .get::<kestrel_ast_builder::Name>(c)
                            .is_some_and(|n| n.0 == name)
                })?;
                let mut at = here.clone();
                at.path.push(ProjElem::Field(field));
                bound_places(world, hir, sub, at, None, out)?;
            }
        },
        _ => return None,
    }
    Some(())
}

/// Resolve an access expression to its `PlaceKey`, or `None` if it is not a
/// place chain (a call, literal, getter access, …). Shared with MIR lowering
/// so both layers agree on place identity.
pub fn place_key_of(
    world: &QueryContext<'_>,
    typed: &TypedBody,
    hir: &kestrel_hir::body::HirBody,
    expr_id: HirExprId,
) -> Option<PlaceKey> {
    match &hir.exprs[expr_id] {
        HirExpr::Local(local, _) => Some(PlaceKey::whole(*local)),
        HirExpr::Field { base, .. } => {
            let field_entity = typed.resolutions.get(&expr_id).copied()?;
            if !resolved_is_stored_field(world, field_entity) {
                return None;
            }
            let mut key = place_key_of(world, typed, hir, *base)?;
            key.path.push(ProjElem::Field(field_entity));
            Some(key)
        },
        HirExpr::TupleIndex { base, index, .. } => {
            let mut key = place_key_of(world, typed, hir, *base)?;
            key.path.push(ProjElem::TupleIndex(*index));
            Some(key)
        },
        HirExpr::Sugar { inner, .. } => place_key_of(world, typed, hir, *inner),
        _ => None,
    }
}

/// The local a field / tuple-index chain roots at (`c` for `c.n.0`), whether
/// or not every link is a capturable stored field.
fn chain_root(hir: &kestrel_hir::body::HirBody, expr_id: HirExprId) -> Option<LocalId> {
    match &hir.exprs[expr_id] {
        HirExpr::Local(local, _) => Some(*local),
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => chain_root(hir, *base),
        HirExpr::Sugar { inner, .. } => chain_root(hir, *inner),
        _ => None,
    }
}

// ===== Per-closure analysis =====

/// A raw recorded place use, before disjoint-prefix reduction.
struct RawUse {
    key: PlaceKey,
    repr: HirExprId,
    write: bool,
}

fn analyze_closure(
    world: &QueryContext<'_>,
    root: Entity,
    typed: &TypedBody,
    hir: &kestrel_hir::body::HirBody,
    params: &[HirClosureParam],
    body: &HirBlock,
) -> Vec<CapturedPlace> {
    // Locals bound *inside* the closure are never captures of it.
    let mut internal = HashSet::default();
    for p in params {
        internal.insert(p.local);
        if let Some(pat) = p.pattern {
            collect_pat_bindings(hir, pat, &mut internal);
        }
    }
    collect_bound_locals_block(hir, body, &mut internal);

    let mut rec = Recorder {
        world,
        root,
        typed,
        hir,
        internal: &internal,
        uses: Vec::new(),
        in_owning: false,
    };
    rec.walk_block(body, false);
    reduce(rec.uses)
}

/// Reduce raw place uses to a minimal disjoint capture plan, per root local.
fn reduce(uses: Vec<RawUse>) -> Vec<CapturedPlace> {
    // Group by root.
    let mut by_root: HashMap<LocalId, Vec<RawUse>> = HashMap::default();
    for u in uses {
        by_root.entry(u.key.root).or_default().push(u);
    }

    let mut out = Vec::new();
    for (root, group) in by_root {
        // Whole-local use collapses everything for this root.
        if let Some(whole) = group.iter().find(|u| u.key.is_whole()) {
            let writes = write_sites(group.iter().filter(|u| u.write));
            let write = !writes.is_empty();
            out.push(CapturedPlace {
                key: PlaceKey::whole(root),
                kind: if write {
                    CaptureKind::Write
                } else {
                    CaptureKind::Read
                },
                repr: whole.repr,
                writes,
            });
            continue;
        }

        // Minimal cover: keep a path iff no *other* present path is a strict
        // prefix of it. Every kept path corresponds to an actual access, so a
        // representative expr always exists.
        let mut kept: HashMap<Vec<ProjElem>, CapturedPlace> = HashMap::default();
        for u in &group {
            let subsumed = group.iter().any(|v| {
                v.key.path.len() < u.key.path.len() && prefix_of(&v.key.path, &u.key.path)
            });
            if subsumed {
                continue;
            }
            // Write-ness propagates from any use at or below this kept prefix.
            let writes = write_sites(
                group
                    .iter()
                    .filter(|v| u.key.is_prefix_of(&v.key) && v.write),
            );
            let write = !writes.is_empty();
            kept.entry(u.key.path.clone()).or_insert(CapturedPlace {
                key: u.key.clone(),
                kind: if write {
                    CaptureKind::Write
                } else {
                    CaptureKind::Read
                },
                repr: u.repr,
                writes,
            });
        }
        out.extend(kept.into_values());
    }

    // Deterministic order: by representative expr id.
    out.sort_by_key(|p| p.repr.raw());
    out
}

/// The write expressions of `uses`, deduplicated, in source (id) order.
fn write_sites<'a>(uses: impl Iterator<Item = &'a RawUse>) -> Vec<HirExprId> {
    let mut sites: Vec<HirExprId> = uses.map(|u| u.repr).collect();
    sites.sort_by_key(|e| e.raw());
    sites.dedup();
    sites
}

fn prefix_of(a: &[ProjElem], b: &[ProjElem]) -> bool {
    a.len() <= b.len() && a.iter().zip(b).all(|(x, y)| x == y)
}

// ===== Recording walk =====

struct Recorder<'a> {
    world: &'a QueryContext<'a>,
    root: Entity,
    typed: &'a TypedBody,
    hir: &'a kestrel_hir::body::HirBody,
    internal: &'a HashSet<LocalId>,
    uses: Vec<RawUse>,
    /// Inside a nested owning (`consuming`/`escaping`) closure: it writes its
    /// own copy, so for this closure its writes are reads of the source.
    in_owning: bool,
}

impl Recorder<'_> {
    /// Record an external place. When `force_whole` (inside a nested closure),
    /// collapse to a whole-local capture — nested closures re-project on their
    /// own, and we do not (yet) thread sub-places through their env structs.
    fn record(&mut self, key: PlaceKey, repr: HirExprId, write: bool, force_whole: bool) {
        if self.internal.contains(&key.root) {
            return; // bound inside the closure — not a capture
        }
        let key = if force_whole {
            PlaceKey::whole(key.root)
        } else {
            key
        };
        let write = write && !self.in_owning;
        self.uses.push(RawUse { key, repr, write });
    }

    fn walk_block(&mut self, block: &HirBlock, force_whole: bool) {
        for &stmt_id in &block.stmts {
            self.walk_stmt(stmt_id, force_whole);
        }
        if let Some(tail) = block.tail_expr {
            self.walk_expr(tail, force_whole);
        }
    }

    fn walk_stmt(&mut self, stmt_id: HirStmtId, force_whole: bool) {
        match &self.hir.stmts[stmt_id] {
            HirStmt::Let { value: Some(v), .. } => self.walk_expr(*v, force_whole),
            HirStmt::Expr { expr, .. } => self.walk_expr(*expr, force_whole),
            HirStmt::Let { value: None, .. } | HirStmt::Deinit { .. } => {},
        }
    }

    /// Does the place chain `expr_id` project through an observed field?
    /// Such a chain is not captured as a unit: its writes call the observer
    /// setter, which needs the receiver, so the receiver is captured.
    fn crosses_observed(&self, expr_id: HirExprId) -> bool {
        match &self.hir.exprs[expr_id] {
            HirExpr::Field { base, .. } => {
                self.typed
                    .resolutions
                    .get(&expr_id)
                    .is_some_and(|&field| is_observed_field(self.world, field))
                    || self.crosses_observed(*base)
            },
            HirExpr::TupleIndex { base, .. } => self.crosses_observed(*base),
            HirExpr::Sugar { inner, .. } => self.crosses_observed(*inner),
            _ => false,
        }
    }

    /// Record `expr_id` as written: its place, or — when it is no capturable
    /// place (it crosses an observed field) — the whole local its field chain
    /// roots at. Anything else (a temporary, a call result) is walked as read.
    fn record_write(&mut self, expr_id: HirExprId, force_whole: bool) {
        let key = self
            .place_key(expr_id)
            .or_else(|| chain_root(self.hir, expr_id).map(PlaceKey::whole));
        match key {
            Some(key) => self.record(key, expr_id, true, force_whole),
            None => self.walk_expr(expr_id, force_whole),
        }
    }

    /// Walk a call's (or `modifying` read's) operands: the ones it uses
    /// mutably are writes (`crate::mutating_use`), the rest are reads.
    fn walk_operands(&mut self, expr_id: HirExprId, operands: &[HirExprId], force_whole: bool) {
        let mutated = crate::mutating_use::mutating_operands(
            self.world, self.typed, self.hir, self.root, expr_id,
        );
        for &op in operands {
            if mutated.iter().any(|(m, _)| *m == op) {
                self.record_write(op, force_whole);
            } else {
                self.walk_expr(op, force_whole);
            }
        }
    }

    /// The capturable place an expression names, if any.
    fn place_key(&self, expr_id: HirExprId) -> Option<PlaceKey> {
        if self.crosses_observed(expr_id) {
            return None;
        }
        place_key_of(self.world, self.typed, self.hir, expr_id)
    }

    fn walk_expr(&mut self, expr_id: HirExprId, force_whole: bool) {
        // A place chain is captured as a unit — record it and stop (its only
        // child is the projection base, which is part of the place).
        if let Some(key) = self.place_key(expr_id) {
            self.record(key, expr_id, false, force_whole);
            return;
        }

        match &self.hir.exprs[expr_id] {
            HirExpr::Assign { target, value, .. } => {
                // A write to a place rooted at a capture needs by-ref capture.
                self.record_write(*target, force_whole);
                self.walk_expr(*value, force_whole);
            },
            HirExpr::Closure { body, .. } => {
                // Nested closure: its uses of our roots force whole-local.
                // Owning: a closure with its own type that holds its
                // captures by value (an `any` box's literal, a returned or
                // `some consuming` one), or a `consuming` tier.
                let owning = match self.typed.expr_types.get(&expr_id) {
                    Some(ResolvedTy::Closure { owned, .. }) => *owned,
                    Some(ResolvedTy::Function { kind, .. }) => *kind == FnTypeKind::Consuming,
                    _ => false,
                };
                let outer = self.in_owning;
                self.in_owning |= owning;
                self.walk_block(body, true);
                self.in_owning = outer;
            },
            HirExpr::Call { callee, args, .. } => {
                let ops: Vec<HirExprId> = std::iter::once(*callee)
                    .chain(args.iter().map(|a| a.value))
                    .collect();
                self.walk_operands(expr_id, &ops, force_whole);
            },
            HirExpr::MethodCall { receiver, args, .. }
            | HirExpr::ProtocolCall { receiver, args, .. } => {
                let ops: Vec<HirExprId> = std::iter::once(*receiver)
                    .chain(args.iter().map(|a| a.value))
                    .collect();
                self.walk_operands(expr_id, &ops, force_whole);
            },
            HirExpr::If {
                condition,
                then_body,
                else_body,
                ..
            } => {
                self.walk_expr(*condition, force_whole);
                self.walk_block(then_body, force_whole);
                if let Some(eb) = else_body {
                    self.walk_block(eb, force_whole);
                }
            },
            HirExpr::Loop { body, .. } | HirExpr::Block { body, .. } => {
                self.walk_block(body, force_whole);
            },
            HirExpr::Match {
                scrutinee, arms, ..
            } => {
                self.walk_expr(*scrutinee, force_whole);
                for arm in arms {
                    if let Some(guard) = arm.guard {
                        self.walk_expr(guard, force_whole);
                    }
                    self.walk_expr(arm.body, force_whole);
                }
            },
            HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
                for &e in elements {
                    self.walk_expr(e, force_whole);
                }
            },
            HirExpr::Dict { entries, .. } => {
                for entry in entries {
                    self.walk_expr(entry.key, force_whole);
                    self.walk_expr(entry.value, force_whole);
                }
            },
            HirExpr::Return { value: Some(v), .. } => self.walk_expr(*v, force_whole),
            HirExpr::ImplicitMember {
                args: Some(args), ..
            } => {
                let operands: Vec<HirExprId> = args.iter().map(|a| a.value).collect();
                self.walk_operands(expr_id, &operands, force_whole);
            },
            HirExpr::Sugar { inner, .. } => self.walk_expr(*inner, force_whole),
            // `&place` reads the place; `&mutating place` writes through it,
            // so a captured root needs a by-ref capture, like an assignment.
            HirExpr::Borrow {
                inner, mutating, ..
            } => match self.place_key(*inner) {
                Some(key) if *mutating => self.record(key, *inner, true, force_whole),
                _ => self.walk_expr(*inner, force_whole),
            },
            // A field/tuple access that is *not* a capturable stored-field
            // place (a getter, computed property, …) still uses its base — so
            // the base must be captured (e.g. `self.count` getter → capture
            // whole `self`).
            HirExpr::Field { base, .. } => self.walk_operands(expr_id, &[*base], force_whole),
            HirExpr::TupleIndex { base, .. } => self.walk_expr(*base, force_whole),
            // Leaves and place-chain heads already handled above.
            _ => {},
        }
    }
}

// ===== Bound-local collection =====

fn collect_bound_locals_block(
    hir: &kestrel_hir::body::HirBody,
    block: &HirBlock,
    out: &mut HashSet<LocalId>,
) {
    for &stmt_id in &block.stmts {
        match &hir.stmts[stmt_id] {
            HirStmt::Let { local, value, .. } => {
                out.insert(*local);
                if let Some(v) = value {
                    collect_bound_locals_expr(hir, *v, out);
                }
            },
            HirStmt::Expr { expr, .. } => collect_bound_locals_expr(hir, *expr, out),
            HirStmt::Deinit { .. } => {},
        }
    }
    if let Some(tail) = block.tail_expr {
        collect_bound_locals_expr(hir, tail, out);
    }
}

fn collect_bound_locals_expr(
    hir: &kestrel_hir::body::HirBody,
    expr_id: HirExprId,
    out: &mut HashSet<LocalId>,
) {
    match &hir.exprs[expr_id] {
        HirExpr::Closure { params, body, .. } => {
            for p in params {
                out.insert(p.local);
                if let Some(pat) = p.pattern {
                    collect_pat_bindings(hir, pat, out);
                }
            }
            collect_bound_locals_block(hir, body, out);
        },
        HirExpr::If {
            condition,
            then_body,
            else_body,
            ..
        } => {
            collect_bound_locals_expr(hir, *condition, out);
            collect_bound_locals_block(hir, then_body, out);
            if let Some(eb) = else_body {
                collect_bound_locals_block(hir, eb, out);
            }
        },
        HirExpr::Loop { body, .. } | HirExpr::Block { body, .. } => {
            collect_bound_locals_block(hir, body, out);
        },
        HirExpr::Match {
            scrutinee, arms, ..
        } => {
            collect_bound_locals_expr(hir, *scrutinee, out);
            for arm in arms {
                collect_pat_bindings(hir, arm.pattern, out);
                if let Some(guard) = arm.guard {
                    collect_bound_locals_expr(hir, guard, out);
                }
                collect_bound_locals_expr(hir, arm.body, out);
            }
        },
        HirExpr::Call { callee, args, .. } => {
            collect_bound_locals_expr(hir, *callee, out);
            for arg in args {
                collect_bound_locals_expr(hir, arg.value, out);
            }
        },
        HirExpr::MethodCall { receiver, args, .. }
        | HirExpr::ProtocolCall { receiver, args, .. } => {
            collect_bound_locals_expr(hir, *receiver, out);
            for arg in args {
                collect_bound_locals_expr(hir, arg.value, out);
            }
        },
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
            collect_bound_locals_expr(hir, *base, out);
        },
        HirExpr::Assign { target, value, .. } => {
            collect_bound_locals_expr(hir, *target, out);
            collect_bound_locals_expr(hir, *value, out);
        },
        HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
            for &e in elements {
                collect_bound_locals_expr(hir, e, out);
            }
        },
        HirExpr::Dict { entries, .. } => {
            for entry in entries {
                collect_bound_locals_expr(hir, entry.key, out);
                collect_bound_locals_expr(hir, entry.value, out);
            }
        },
        HirExpr::Return { value: Some(v), .. } => collect_bound_locals_expr(hir, *v, out),
        HirExpr::ImplicitMember {
            args: Some(args), ..
        } => {
            for arg in args {
                collect_bound_locals_expr(hir, arg.value, out);
            }
        },
        HirExpr::Sugar { inner, .. } | HirExpr::Borrow { inner, .. } => {
            collect_bound_locals_expr(hir, *inner, out)
        },
        _ => {},
    }
}

pub fn collect_pat_bindings(
    hir: &kestrel_hir::body::HirBody,
    pat_id: HirPatId,
    out: &mut HashSet<LocalId>,
) {
    match &hir.pats[pat_id] {
        HirPat::Binding { local, .. } => {
            out.insert(*local);
        },
        HirPat::At {
            binding,
            subpattern,
            ..
        } => {
            out.insert(*binding);
            collect_pat_bindings(hir, *subpattern, out);
        },
        HirPat::TypeTest { binding, sub, .. } => {
            out.extend(*binding);
            collect_pat_bindings(hir, *sub, out);
        },
        HirPat::Tuple { prefix, suffix, .. } => {
            for &p in prefix.iter().chain(suffix) {
                collect_pat_bindings(hir, p, out);
            }
        },
        HirPat::Array {
            prefix,
            rest,
            suffix,
            ..
        } => {
            for &p in prefix.iter().chain(suffix) {
                collect_pat_bindings(hir, p, out);
            }
            if let Some(Some(local)) = rest {
                out.insert(*local);
            }
        },
        HirPat::Variant { args, .. } | HirPat::ImplicitVariant { args, .. } => {
            for arg in args {
                collect_pat_bindings(hir, arg.pattern, out);
            }
        },
        HirPat::Struct { fields, .. } => {
            for field in fields {
                if let Some(p) = field.pattern {
                    collect_pat_bindings(hir, p, out);
                }
            }
        },
        HirPat::Or { alternatives, .. } => {
            for &p in alternatives {
                collect_pat_bindings(hir, p, out);
            }
        },
        HirPat::Wildcard { .. }
        | HirPat::Literal { .. }
        | HirPat::Range { .. }
        | HirPat::Error { .. } => {},
    }
}
