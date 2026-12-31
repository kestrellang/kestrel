//! Check: a value is not consumed while a reference a call returned into it
//! is still going to be read (E498).
//!
//! `verify_ossa` catches a consume under an open borrow, and the analyzer's
//! move tracking catches one under a *named* reference or ref-carrying value.
//! Neither sees a reference bound by a pattern:
//!
//! ```text
//! if let some v = holder.firstItem { sink(holder); println(v) }
//! ```
//!
//! `firstItem` returns an owned `Optional[&T]`, so its borrow of `holder` ends
//! with the call, and `v` is read out of that temporary (#348). This check
//! follows such results: which slots each value may point into (`points_into`)
//! and whether it is read again after the consume (backward liveness).
//! Dropping or forwarding a reference is not a read, so a consume after the
//! last read stays legal.
//!
//! Only user-named owners are checked. Copyable owners don't get here: a
//! by-value use of one copies, and `last_use_move` keeps that copy.

use rustc_hash::{FxHashMap, FxHashSet};

use crate::body::OssaBody;
use crate::inst::{DestroyWhy, InstKind};
use crate::item::function::FunctionDef;
use crate::ty::MirTy;
use crate::value::{Ownership, RootProvenance};
use crate::verify::{AddrAliases, UserDiag, VerifyError};
use crate::{BlockId, MirModule, TyId, ValueId};

/// Values, with every address of a slot replaced by the slot's own id.
type ValueSet = FxHashSet<ValueId>;

pub fn check_ref_consumes(module: &MirModule) -> Vec<VerifyError> {
    let mut errors = Vec::new();
    let mut carries = FxHashMap::default();
    for func in module.functions.values() {
        let Some(body) = &func.body else { continue };
        if body.values.is_empty() || body.blocks.is_empty() {
            continue;
        }
        Check {
            module,
            func,
            body,
            aliases: AddrAliases::build_with(body, |_| None),
            params: owned_params(body),
            points_into: FxHashMap::default(),
        }
        .run(&mut carries, &mut errors);
    }
    errors
}

struct Check<'a> {
    module: &'a MirModule,
    func: &'a FunctionDef,
    body: &'a OssaBody,
    aliases: AddrAliases,
    /// Block param -> the owned function parameter it forwards.
    params: FxHashMap<ValueId, ValueId>,
    /// Value or slot -> the slots a reference it holds may point into.
    points_into: FxHashMap<ValueId, ValueSet>,
}

/// Owned function parameters are plain values, not slots: name every block
/// param that forwards one.
fn owned_params(body: &OssaBody) -> FxHashMap<ValueId, ValueId> {
    let mut origin: FxHashMap<ValueId, ValueId> = (0..body.param_count)
        .map(ValueId::new)
        .filter(|&p| body.value(p).ownership == Ownership::Owned)
        .map(|p| (p, p))
        .collect();
    let mut changed = !origin.is_empty();
    while changed {
        changed = false;
        for block in &body.blocks {
            for (target, args) in block.terminator.kind.successor_args() {
                for (arg, param) in args.iter().zip(&body.block(target).params) {
                    if let Some(&p) = origin.get(arg)
                        && !origin.contains_key(&param.value)
                    {
                        origin.insert(param.value, p);
                        changed = true;
                    }
                }
            }
        }
    }
    origin
}

impl Check<'_> {
    fn run(mut self, carries: &mut FxHashMap<TyId, bool>, errors: &mut Vec<VerifyError>) {
        let owners = self.consumed_owners();
        if owners.is_empty() {
            return;
        }
        self.follow_refs(carries);
        if !self
            .points_into
            .values()
            .any(|slots| !slots.is_disjoint(&owners))
        {
            return;
        }
        let live_in = self.live_in();
        for (b, block) in self.body.blocks.iter().enumerate() {
            let mut live = self.live_out(b, &live_in);
            for (i, inst) in block.insts.iter().enumerate().rev() {
                if let Some(owner) = self.consumed_owner(&inst.kind) {
                    // Lowest id: the first one created, for a stable message.
                    let holder = live
                        .iter()
                        .filter(|v| self.points_into.get(v).is_some_and(|s| s.contains(&owner)))
                        .min_by_key(|v| v.index());
                    if let Some(&holder) = holder {
                        errors.push(self.error(b, i, owner, holder));
                    }
                }
                self.step_back(&inst.kind, &mut live);
            }
        }
    }

    fn slot(&self, v: ValueId) -> ValueId {
        self.aliases
            .resolve(v)
            .or_else(|| self.params.get(&v).copied())
            .unwrap_or(v)
    }

    fn name(&self, slot: ValueId) -> Option<&String> {
        self.body.value_names.get(&slot)
    }

    /// The named slot or parameter `kind` moves out of or `deinit`s.
    fn consumed_owner(&self, kind: &InstKind) -> Option<ValueId> {
        let owner = match kind {
            InstKind::Take { address, .. }
            | InstKind::DestroyAddr {
                address,
                why: DestroyWhy::User,
                ..
            } => self.slot(*address),
            InstKind::MoveValue { operand, .. } => *self.params.get(operand)?,
            _ => return None,
        };
        self.name(owner).map(|_| owner)
    }

    /// The local or owned parameter a call result borrows from.
    fn borrowed_from(&self, result: ValueId) -> Option<ValueId> {
        match self.body.value(result).root {
            // Self-rooted: it carries no reference.
            RootProvenance::Local(root) if root == result => None,
            RootProvenance::Local(root) => {
                (root.index() < self.body.values.len()).then(|| self.slot(root))
            },
            RootProvenance::Param(i) => self.params.get(&ValueId::new(i as usize)).copied(),
            _ => None,
        }
    }

    /// The type of what a slot holds, or of a plain value.
    fn stored_ty(&self, v: ValueId) -> TyId {
        let ty = self.body.value(v).ty;
        match self.module.ty_arena.get(ty) {
            MirTy::Pointer(pointee) if self.aliases.resolve(v).is_some() => *pointee,
            _ => ty,
        }
    }

    fn consumed_owners(&self) -> ValueSet {
        let insts = self.body.blocks.iter().flat_map(|b| &b.insts);
        insts
            .filter_map(|inst| self.consumed_owner(&inst.kind))
            .collect()
    }

    /// Fill `points_into`: seed it from calls that return a reference, then
    /// follow copies, projections, stores and block arguments to a fixpoint.
    fn follow_refs(&mut self, carries: &mut FxHashMap<TyId, bool>) {
        let (module, body) = (self.module, self.body);
        let is_borrow = |v: ValueId| body.value(v).ownership == Ownership::Guaranteed;
        let mut holds_ref_ty = |ty: TyId| {
            *carries
                .entry(ty)
                .or_insert_with(|| module.escape_carry(ty).any_ref)
        };
        let mut changed = true;
        while changed {
            changed = false;
            for block in &body.blocks {
                for inst in &block.insts {
                    match &inst.kind {
                        InstKind::Call {
                            result: Some(r), ..
                        } if is_borrow(*r) || holds_ref_ty(body.value(*r).ty) => {
                            let Some(root) = self.borrowed_from(*r) else {
                                continue;
                            };
                            // A result borrowed from a ref-carrying value (an
                            // iterator's `next()`) points where that one does,
                            // which may be nowhere we track.
                            let owners = match self.points_into.get(&root) {
                                Some(owners) => owners.clone(),
                                None if holds_ref_ty(self.stored_ty(root)) => continue,
                                None => FxHashSet::from_iter([root]),
                            };
                            changed |= self.add(*r, owners);
                        },
                        InstKind::Call { .. }
                        | InstKind::Op1 { .. }
                        | InstKind::Op2 { .. }
                        | InstKind::Op3 { .. } => {},
                        InstKind::StoreInit { address, value }
                        | InstKind::StoreAssign { address, value } => {
                            changed |= self.flow(*value, *address);
                        },
                        kind => {
                            for r in kind.results() {
                                if !is_borrow(r) && !holds_ref_ty(body.value(r).ty) {
                                    continue;
                                }
                                for op in kind.operands() {
                                    changed |= self.flow(op, r);
                                }
                            }
                        },
                    }
                }
                for (target, args) in block.terminator.kind.successor_args() {
                    for (&arg, param) in args.iter().zip(&body.block(target).params) {
                        changed |= self.flow(arg, param.value);
                    }
                }
            }
        }
    }

    fn flow(&mut self, from: ValueId, to: ValueId) -> bool {
        let (from, to) = (self.slot(from), self.slot(to));
        match self.points_into.get(&from) {
            Some(owners) if from != to => {
                let owners = owners.clone();
                self.add(to, owners)
            },
            _ => false,
        }
    }

    fn add(&mut self, v: ValueId, owners: ValueSet) -> bool {
        let known = self.points_into.entry(v).or_default();
        let before = known.len();
        known.extend(owners);
        known.len() > before
    }

    /// Ref-holding values read at or after the start of each block.
    fn live_in(&self) -> Vec<ValueSet> {
        let mut live_in = vec![ValueSet::default(); self.body.blocks.len()];
        let mut changed = true;
        while changed {
            changed = false;
            for (b, block) in self.body.blocks.iter().enumerate().rev() {
                let mut live = self.live_out(b, &live_in);
                for inst in block.insts.iter().rev() {
                    self.step_back(&inst.kind, &mut live);
                }
                // Sets only grow, so the size says whether one changed.
                if live.len() > live_in[b].len() {
                    live_in[b] = live;
                    changed = true;
                }
            }
        }
        live_in
    }

    fn live_out(&self, block: usize, live_in: &[ValueSet]) -> ValueSet {
        let term = &self.body.blocks[block].terminator.kind;
        let mut live = ValueSet::default();
        for succ in term.successors() {
            // A block defines its params: they are not live before it.
            let params = &self.body.block(succ).params;
            let live_at = live_in[succ.index()].iter();
            live.extend(live_at.filter(|v| !params.iter().any(|p| p.value == **v)));
        }
        // Forwarding a value is a read only if the target reads the param.
        for (target, args) in term.successor_args() {
            for (&arg, param) in args.iter().zip(&self.body.block(target).params) {
                if live_in[target.index()].contains(&self.slot(param.value)) {
                    live.insert(self.slot(arg));
                }
            }
        }
        if let crate::terminator::TerminatorKind::Return(v) = term {
            self.read(*v, &mut live);
        }
        live
    }

    fn step_back(&self, kind: &InstKind, live: &mut ValueSet) {
        match kind {
            InstKind::StoreInit { address, value } | InstKind::StoreAssign { address, value } => {
                if self.aliases.resolve(*address).is_some() {
                    live.remove(&self.slot(*address));
                }
                self.read(*value, live);
            },
            InstKind::EndBorrow { .. }
            | InstKind::EndMutBorrow { .. }
            | InstKind::DestroyValue { .. }
            | InstKind::DestroyAddr { .. } => {},
            _ => {
                for r in kind.results() {
                    live.remove(&r);
                }
                for op in kind.operands() {
                    self.read(op, live);
                }
            },
        }
    }

    fn read(&self, v: ValueId, live: &mut ValueSet) {
        let v = self.slot(v);
        if self.points_into.contains_key(&v) {
            live.insert(v);
        }
    }

    fn error(&self, block: usize, inst: usize, owner: ValueId, holder: ValueId) -> VerifyError {
        let name = self.name(owner).map_or("this value", String::as_str);
        let span = self.body.blocks[block].insts[inst].span.clone();
        VerifyError {
            block: BlockId::new(block),
            inst: Some(inst as u32),
            message: format!("cannot consume `{name}` while a reference into it is live"),
            span: span.or_else(|| self.body.value(owner).span.clone()),
            func_name: self.func.name.clone(),
            entity: self.func.entity,
            diag: Some(UserDiag {
                code: "E498",
                secondary: self
                    .body
                    .value(holder)
                    .span
                    .clone()
                    .map(|s| (s, "the reference is created here and is read later".into())),
                notes: vec![
                    "a reference reads its value's storage in place; consuming the value here \
                     would leave the reference dangling"
                        .into(),
                ],
            }),
        }
    }
}
