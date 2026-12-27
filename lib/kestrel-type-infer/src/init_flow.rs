//! Initialization flow: for every assignment, is it the place's first?
//!
//! One rule for every kind of place: **the first assignment to an empty place
//! fills it, any later one overwrites what is there.** The difference decides
//! whether the old value drops, whether a `let` field may be written, and,
//! for a field of reference type, whether the assignment sets where the
//! reference points (fill) or writes through it (overwrite).
//!
//! The places that can be empty are the fields of an initializer's `self`
//! (the whole `self` when it has none, as in an enum's init) and locals
//! declared without a value. This walk follows them through the body and is
//! the only place that decides; everything else reads its answers:
//! - `kestrel-analyze`: E004 (`definite_assignment`), E005 to E009
//!   (`initializer`), E208 and E215 (`assignment`), E205 (`access_mode`).
//! - `kestrel-mir-lower`: which store an assignment becomes.
//!
//! Moves are not tracked: a moved-out local still counts as filled here. The
//! move checker reports its reads, and MIR lowering tracks the slot itself.

use crate::collections::HashMap;
use std::sync::Arc;

use kestrel_ast_builder::{FieldClass, NodeKind, Valued};
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir::body::{HirBlock, HirBody, HirCallArg, HirExpr, HirExprId, HirStmt, HirStmtId};
use kestrel_hir::label_selects_loop;
use kestrel_hir::res::LocalId;
use kestrel_hir_lower::LowerBody;
use kestrel_name_res::ExtensionTargetEntity;

use crate::InferBody;
use crate::result::{ResolvedTy, TypedBody};

/// A place that can still be empty when it is assigned.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum InitPlace {
    /// A local declared without a value (`var x: T;`).
    Local(LocalId),
    /// A stored field of the initializer's `self`.
    Field(Entity),
    /// The initializer's `self` when it has no stored fields to follow one by
    /// one: an enum, or a protocol extension's `Self`.
    WholeSelf,
}

/// What an assignment does to its place.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AssignKind {
    /// The place is empty on every path here.
    Fill,
    /// The place holds a value on every path here.
    Overwrite,
    /// Some paths filled the place and some didn't.
    Depends,
}

/// Something that needs a place filled, reached while it may be empty.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum EmptyUse {
    /// `at` reads `place`, or a closure captures it to write it.
    Read { place: InitPlace, at: HirExprId },
    /// `at` uses `self` as a whole: reads it, or calls a member on it.
    SelfUse { empty: EmptySelf, at: HirExprId },
    /// `at` returns from the initializer.
    Return { empty: EmptySelf, at: HirExprId },
}

/// What an initializer's `self` may still be missing.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum EmptySelf {
    /// These stored fields, in declaration order.
    Fields(Vec<Entity>),
    /// Its value: an enum or a protocol extension's `Self` has no fields to
    /// fill, so `self` itself is assigned.
    Value,
}

/// The answers for one body. See the module docs.
#[derive(Clone, Debug, Default)]
pub struct InitFlowMap {
    /// Each `Assign` whose target is a tracked place, and each assignment of
    /// the whole `self` (`self = v`, `self.init(…)`).
    assigns: HashMap<HirExprId, AssignKind>,
    /// For an assignment of the whole `self`: what it does to each field.
    self_fields: HashMap<HirExprId, Vec<(Entity, AssignKind)>>,
    /// In evaluation order.
    pub empty_uses: Vec<EmptyUse>,
    /// What may be missing where control falls off the end of the initializer.
    pub empty_at_end: Option<EmptySelf>,
}

impl InitFlowMap {
    /// What the assignment `assign` does. A place that is never empty (a
    /// parameter, a field of anything but an initializer's `self`) is
    /// always overwritten.
    pub fn kind(&self, assign: HirExprId) -> AssignKind {
        self.assigns
            .get(&assign)
            .copied()
            .unwrap_or(AssignKind::Overwrite)
    }

    /// What assigning the whole `self` at `assign` does to each field.
    pub fn self_fields(&self, assign: HirExprId) -> &[(Entity, AssignKind)] {
        self.self_fields.get(&assign).map_or(&[], Vec::as_slice)
    }
}

/// Sorted by raw id so memoization is stable across runs.
impl std::hash::Hash for InitFlowMap {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        let mut assigns: Vec<_> = self.assigns.iter().collect();
        assigns.sort_by_key(|(id, _)| id.raw());
        for (id, kind) in assigns {
            (id, kind, self.self_fields(*id)).hash(state);
        }
        self.empty_uses.hash(state);
        self.empty_at_end.hash(state);
    }
}

/// Query: compute the [`InitFlowMap`] of a body.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct InitFlow {
    pub entity: Entity,
    pub root: Entity,
}

impl QueryFn for InitFlow {
    type Output = Arc<InitFlowMap>;

    fn describe(&self) -> String {
        format!("InitFlow(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Arc<InitFlowMap> {
        let (entity, root) = (self.entity, self.root);
        let Some(hir) = ctx.query(LowerBody { entity, root }) else {
            return Arc::default();
        };
        let mut places: Vec<InitPlace> = Vec::new();
        let mut state = State::default();
        let mut track = |place, filled: bool| {
            places.push(place);
            state.places.push(Occupancy {
                empty: !filled,
                filled,
            });
        };
        let self_local = init_self(ctx, entity, &hir);
        let mut fieldless_struct = false;
        if self_local.is_some() {
            let fields = self_fields(ctx, entity, root);
            fieldless_struct = fields.as_ref().is_some_and(Vec::is_empty);
            if fields.is_none() || fieldless_struct {
                track(InitPlace::WholeSelf, false);
            }
            for (field, filled) in fields.unwrap_or_default() {
                track(InitPlace::Field(field), filled);
            }
        }
        for (_, stmt) in hir.stmts.iter() {
            if let HirStmt::Let {
                local, value: None, ..
            } = stmt
            {
                track(InitPlace::Local(*local), false);
            }
        }
        // Most bodies declare nothing empty.
        if places.is_empty() {
            return Arc::default();
        }
        let Some(typed) = ctx.query(InferBody { entity, root }) else {
            return Arc::default();
        };

        let mut walk = Walk {
            ctx,
            hir: &hir,
            typed: &typed,
            self_local,
            fieldless_struct,
            outside_closure: vec![true; places.len()],
            places,
            in_closure: false,
            loops: Vec::new(),
            out: InitFlowMap::default(),
        };
        let end = walk.stmts(&hir.statements, hir.tail_expr, state);
        if end.reachable {
            walk.out.empty_at_end = walk.empty_self(&end);
        }
        Arc::new(walk.out)
    }
}

/// The `self` of an initializer body.
fn init_self(ctx: &QueryContext<'_>, entity: Entity, hir: &HirBody) -> Option<LocalId> {
    let is_init = ctx.get::<NodeKind>(entity) == Some(&NodeKind::Initializer);
    is_init.then(|| hir.params.first().copied()).flatten()
}

/// The stored fields of the struct `init` initializes, in declaration order,
/// each with whether it starts filled: one with a default value and a
/// `lazy var`'s cache get theirs before the body runs. `None` when it
/// initializes something other than a struct.
fn self_fields(ctx: &QueryContext<'_>, init: Entity, root: Entity) -> Option<Vec<(Entity, bool)>> {
    let owner = ctx.parent_of(init).and_then(|parent| {
        match ctx.get::<NodeKind>(parent) {
            Some(NodeKind::Extension) => ctx.query(ExtensionTargetEntity {
                extension: parent,
                root,
            }),
            _ => Some(parent),
        }
        .filter(|&owner| ctx.get::<NodeKind>(owner) == Some(&NodeKind::Struct))
    })?;
    let fields = ctx
        .children_of(owner)
        .iter()
        .filter_map(|&field| {
            let class = ctx.get::<FieldClass>(field)?;
            class.is_stored_instance().then(|| {
                (
                    field,
                    class.lazy_cache || ctx.get::<Valued>(field).is_some(),
                )
            })
        })
        .collect();
    Some(fields)
}

/// Which states some path leaves a place in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Occupancy {
    empty: bool,
    filled: bool,
}

impl Occupancy {
    const FILLED: Occupancy = Occupancy {
        empty: false,
        filled: true,
    };
    const EMPTY: Occupancy = Occupancy {
        empty: true,
        filled: false,
    };

    fn assign_kind(self) -> AssignKind {
        match (self.empty, self.filled) {
            (true, true) => AssignKind::Depends,
            (true, false) => AssignKind::Fill,
            (false, _) => AssignKind::Overwrite,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct State {
    /// Parallel to `Walk::places`.
    places: Vec<Occupancy>,
    /// Code after a `return`, a `break` or a call that never returns is still
    /// walked, so its assignments get an answer, but it reports nothing and
    /// adds nothing where paths join.
    reachable: bool,
}

impl Default for State {
    fn default() -> Self {
        State {
            places: Vec::new(),
            reachable: true,
        }
    }
}

impl State {
    fn join(mut self, other: State) -> State {
        if !self.reachable {
            return other;
        }
        if other.reachable {
            for (a, b) in self.places.iter_mut().zip(&other.places) {
                a.empty |= b.empty;
                a.filled |= b.filled;
            }
        }
        self
    }
}

/// An enclosing loop: the states that leave it and that start it over.
struct LoopFrame<'a> {
    label: Option<&'a str>,
    exits: Option<State>,
    repeats: Option<State>,
}

struct Walk<'a> {
    ctx: &'a QueryContext<'a>,
    hir: &'a HirBody,
    typed: &'a TypedBody,
    self_local: Option<LocalId>,
    /// `self` is a struct with no stored fields: assigning it fills it, but
    /// nothing is missing if the body never does.
    fieldless_struct: bool,
    places: Vec<InitPlace>,
    /// Parallel to `places`: declared outside the closure being walked. Such
    /// a place is captured, and a closure can't fill it: it may run later,
    /// more than once or never.
    outside_closure: Vec<bool>,
    in_closure: bool,
    loops: Vec<LoopFrame<'a>>,
    out: InitFlowMap,
}

impl<'a> Walk<'a> {
    fn place(&self, place: InitPlace) -> Option<usize> {
        self.places.iter().position(|p| *p == place)
    }

    fn is_self(&self, expr: HirExprId) -> bool {
        matches!(&self.hir.exprs[expr], HirExpr::Local(l, _) if Some(*l) == self.self_local)
    }

    /// The tracked place `expr` names, if it names one directly.
    fn named_place(&self, expr: HirExprId) -> Option<usize> {
        match &self.hir.exprs[expr] {
            HirExpr::Local(local, _) => self.place(InitPlace::Local(*local)),
            HirExpr::Field { base, .. } if self.is_self(*base) => {
                self.place(InitPlace::Field(*self.typed.resolutions.get(&expr)?))
            },
            HirExpr::Sugar { inner, .. } => self.named_place(*inner),
            _ => None,
        }
    }

    /// What some path leaves missing from `self`.
    fn empty_self(&self, state: &State) -> Option<EmptySelf> {
        let mut fields = Vec::new();
        for (place, _) in self
            .places
            .iter()
            .zip(&state.places)
            .filter(|(_, occ)| occ.empty)
        {
            match place {
                InitPlace::WholeSelf if self.fieldless_struct => {},
                InitPlace::WholeSelf => return Some(EmptySelf::Value),
                InitPlace::Field(field) => fields.push(*field),
                InitPlace::Local(_) => {},
            }
        }
        (!fields.is_empty()).then_some(EmptySelf::Fields(fields))
    }

    /// `at` uses `self` as a whole.
    fn use_self(&mut self, at: HirExprId, state: &State) {
        if state.reachable
            && let Some(empty) = self.empty_self(state)
        {
            self.out.empty_uses.push(EmptyUse::SelfUse { empty, at });
        }
    }

    fn block(&mut self, block: &'a HirBlock, state: State) -> State {
        self.stmts(&block.stmts, block.tail_expr, state)
    }

    fn stmts(&mut self, stmts: &[HirStmtId], tail: Option<HirExprId>, mut state: State) -> State {
        for &stmt in stmts {
            state = self.stmt(stmt, state);
        }
        match tail {
            Some(tail) => self.expr(tail, state),
            None => state,
        }
    }

    fn stmt(&mut self, id: HirStmtId, mut state: State) -> State {
        match &self.hir.stmts[id] {
            HirStmt::Let {
                value: Some(value), ..
            } => self.expr(*value, state),
            // Declaring it again (the next iteration) starts it over.
            HirStmt::Let {
                local, value: None, ..
            } => {
                if let Some(i) = self.place(InitPlace::Local(*local)) {
                    self.outside_closure[i] = false;
                    state.places[i] = Occupancy::EMPTY;
                }
                state
            },
            HirStmt::Expr { expr, .. } => self.expr(*expr, state),
            HirStmt::Deinit { .. } => state,
        }
    }

    fn exprs(&mut self, ids: impl IntoIterator<Item = HirExprId>, mut state: State) -> State {
        for id in ids {
            state = self.expr(id, state);
        }
        state
    }

    fn args(&mut self, args: &[HirCallArg], state: State) -> State {
        self.exprs(args.iter().map(|a| a.value), state)
    }

    /// Reading `at`, which names the tracked place `i`.
    fn read(&mut self, i: usize, at: HirExprId, state: &State) {
        if state.reachable && state.places[i].empty {
            let place = self.places[i];
            self.out.empty_uses.push(EmptyUse::Read { place, at });
        }
    }

    /// The assignment `assign` stores a value into the place(s) at `indices`.
    fn fill(&mut self, assign: HirExprId, indices: &[usize], state: &mut State) {
        let kinds: Vec<AssignKind> = indices
            .iter()
            .map(|&i| state.places[i].assign_kind())
            .collect();
        let all = |kind| kinds.iter().all(|k| *k == kind);
        let kind = match kinds.first() {
            Some(&first) if all(first) => first,
            _ => AssignKind::Depends,
        };
        self.out.assigns.insert(assign, kind);
        for &i in indices {
            state.places[i] = Occupancy::FILLED;
        }
    }

    /// `assign` gives the whole `self` a value.
    fn fill_self(&mut self, assign: HirExprId, state: &mut State) {
        let indices: Vec<usize> = (0..self.places.len())
            .filter(|&i| !matches!(self.places[i], InitPlace::Local(_)))
            .collect();
        let fields = indices
            .iter()
            .filter_map(|&i| match self.places[i] {
                InitPlace::Field(field) => Some((field, state.places[i].assign_kind())),
                _ => None,
            })
            .collect();
        self.out.self_fields.insert(assign, fields);
        self.fill(assign, &indices, state);
    }

    fn assign(&mut self, id: HirExprId, target: HirExprId, mut state: State) -> State {
        let Some(i) = self.named_place(target) else {
            if self.is_self(target) {
                self.fill_self(id, &mut state);
                return state;
            }
            // `a.b = v`, `a(i) = v`: `a` is read to reach the place.
            return self.expr(target, state);
        };
        if self.in_closure && self.outside_closure[i] {
            self.read(i, target, &state);
            return state;
        }
        self.fill(id, &[i], &mut state);
        state
    }

    fn expr(&mut self, id: HirExprId, mut state: State) -> State {
        if let Some(i) = self.named_place(id) {
            self.read(i, id, &state);
            return state;
        }
        let hir = self.hir;
        state = match &hir.exprs[id] {
            HirExpr::Assign { target, value, .. } => {
                let state = self.expr(*value, state);
                self.assign(id, *target, state)
            },

            HirExpr::MethodCall { receiver, args, .. } if self.is_self(*receiver) => {
                // An unresolved call is an error already; say no more about it.
                let delegates =
                    self.typed.resolutions.get(&id).is_none_or(|m| {
                        self.ctx.get::<NodeKind>(*m) == Some(&NodeKind::Initializer)
                    });
                if delegates {
                    // `self.init(…)` fills all of `self`.
                    state = self.args(args, state);
                    self.fill_self(id, &mut state);
                    state
                } else {
                    // `self.items(0)` calls what the field holds.
                    let field = self.typed.field_subscripts.get(&id);
                    match field.and_then(|&f| self.place(InitPlace::Field(f))) {
                        Some(i) => self.read(i, *receiver, &state),
                        None => self.use_self(id, &state),
                    }
                    self.args(args, state)
                }
            },
            HirExpr::MethodCall { receiver, args, .. }
            | HirExpr::ProtocolCall { receiver, args, .. } => {
                let state = self.expr(*receiver, state);
                self.args(args, state)
            },
            HirExpr::Call { callee, args, .. } => {
                let state = self.expr(*callee, state);
                self.args(args, state)
            },
            HirExpr::ImplicitMember { args, .. } => {
                self.args(args.as_deref().unwrap_or_default(), state)
            },

            HirExpr::Return { value, .. } => {
                let state = self.exprs(*value, state);
                if state.reachable
                    && !self.in_closure
                    && let Some(empty) = self.empty_self(&state)
                {
                    self.out.empty_uses.push(EmptyUse::Return { empty, at: id });
                }
                state
            },

            HirExpr::If {
                condition,
                then_body,
                else_body,
                ..
            } => {
                let state = self.expr(*condition, state);
                let then_state = self.block(then_body, state.clone());
                let else_state = match else_body {
                    Some(else_body) => self.block(else_body, state),
                    None => state,
                };
                then_state.join(else_state)
            },
            HirExpr::Match {
                scrutinee, arms, ..
            } => {
                let state = self.expr(*scrutinee, state);
                let mut joined: Option<State> = None;
                for arm in arms {
                    let arm_state = self.exprs(arm.guard, state.clone());
                    let arm_state = self.expr(arm.body, arm_state);
                    joined = Some(match joined {
                        Some(j) => j.join(arm_state),
                        None => arm_state,
                    });
                }
                joined.unwrap_or(state)
            },
            // The loop's own exits decide what follows it, so return past the
            // `!` check below: inference types some loops with a `break` `!`.
            HirExpr::Loop { label, body, .. } => return self.loop_(label.as_deref(), body, state),
            HirExpr::Break { label, .. } => {
                if let Some(frame) = self.target_loop(label.as_deref()) {
                    add_path(&mut frame.exits, &state);
                }
                state
            },
            HirExpr::Continue { label, .. } => {
                if let Some(frame) = self.target_loop(label.as_deref()) {
                    add_path(&mut frame.repeats, &state);
                }
                state
            },

            HirExpr::Closure { body, .. } => {
                self.closure(body, state.clone());
                state
            },
            HirExpr::Block { body, .. } => self.block(body, state),

            // An unresolved member is an error already; say no more about it.
            HirExpr::Field { base, .. }
                if self.is_self(*base) && !self.typed.resolutions.contains_key(&id) =>
            {
                state
            },
            // A computed property is a call on `self`.
            HirExpr::Local(..) if self.is_self(id) => {
                self.use_self(id, &state);
                state
            },
            HirExpr::Field { base: inner, .. }
            | HirExpr::TupleIndex { base: inner, .. }
            | HirExpr::Borrow { inner, .. }
            | HirExpr::TakePayload { expr: inner, .. }
            | HirExpr::Sugar { inner, .. } => self.expr(*inner, state),
            HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
                self.exprs(elements.iter().copied(), state)
            },
            HirExpr::Dict { entries, .. } => {
                self.exprs(entries.iter().flat_map(|e| [e.key, e.value]), state)
            },

            HirExpr::Local(..)
            | HirExpr::Literal { .. }
            | HirExpr::Def(..)
            | HirExpr::TypeRef { .. }
            | HirExpr::OverloadSet { .. }
            | HirExpr::Error { .. } => state,
        };
        // `return`, `break`, `continue` and any call to a `-> !` function.
        if matches!(self.typed.expr_types.get(&id), Some(ResolvedTy::Never)) {
            state.reachable = false;
        }
        state
    }

    /// Walk the body until the state that enters it stops growing: a later
    /// iteration starts with what an earlier one filled.
    fn loop_(&mut self, label: Option<&'a str>, body: &'a HirBlock, before: State) -> State {
        let mark = self.out.empty_uses.len();
        let mut entry = before;
        loop {
            self.loops.push(LoopFrame {
                label,
                exits: None,
                repeats: None,
            });
            let end = self.block(body, entry.clone());
            let frame = self.loops.pop().expect("pushed above");
            let mut next = entry.clone().join(end);
            if let Some(repeats) = frame.repeats {
                next = next.join(repeats);
            }
            if next == entry || !entry.reachable {
                return frame.exits.unwrap_or(State {
                    reachable: false,
                    ..entry
                });
            }
            self.out.empty_uses.truncate(mark);
            entry = next;
        }
    }

    /// The loop a `break` or `continue` with `label` targets.
    fn target_loop(&mut self, label: Option<&str>) -> Option<&mut LoopFrame<'a>> {
        self.loops
            .iter_mut()
            .rev()
            .find(|frame| label_selects_loop(label, frame.label))
    }

    /// A closure's body runs apart from the code around it: what it assigns
    /// fills nothing outside it, and its loops and returns are its own.
    fn closure(&mut self, body: &'a HirBlock, state: State) {
        let loops = std::mem::take(&mut self.loops);
        let outside = std::mem::replace(&mut self.outside_closure, vec![true; self.places.len()]);
        let in_closure = std::mem::replace(&mut self.in_closure, true);
        self.block(body, state);
        self.in_closure = in_closure;
        self.outside_closure = outside;
        self.loops = loops;
    }
}

/// Add one more path to a point several paths reach.
fn add_path(joined: &mut Option<State>, state: &State) {
    if state.reachable {
        let state = state.clone();
        *joined = Some(match joined.take() {
            Some(j) => j.join(state),
            None => state,
        });
    }
}
