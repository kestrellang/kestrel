//! Pattern matching / match lowering (OSSA).
//!
//! Compiles match expressions to OSSA via kestrel-pattern-matching's
//! decision tree, then emits the tree as basic blocks with switch/branch
//! terminators. To navigate the scrutinee, OSSA emits SSA extraction
//! instructions (StructExtract, TupleExtract, EnumPayload, Discriminant)
//! to destructure values.

use kestrel_hecs::Entity;
use kestrel_hir::body::{HirExpr, HirExprId, HirMatchArm, LET_DESTRUCTURE_TEMP, MatchSource};
use kestrel_hir::res::LocalId;
use kestrel_mir::callee::Callee;
use kestrel_mir::terminator::{SwitchArm, SwitchCase};
use kestrel_mir::{
    FieldIdx, Immediate, IntBits, MirTy, Op, Ownership, ParamConvention, Signedness, TyId, ValueId,
    VariantIdx,
};
use kestrel_pattern_matching::constructor::{Constructor, IntDomain};
use kestrel_pattern_matching::decision_tree::{Binding, DecisionTree, PathElement};
use kestrel_type_infer::result::ResolvedTy;

use super::OssaBodyCtx;
use crate::ty::lower_resolved_ty;

/// One pattern binding being moved out of an aggregate: its access path
/// (relative to the value currently being destructured) and target local.
struct MoveItem {
    path: Vec<PathElement>,
    local_id: LocalId,
}

/// How an aggregate type is destructured for move-out.
enum AggKind {
    Enum,
    Struct,
    Tuple,
    Other,
}

impl OssaBodyCtx<'_, '_> {
    /// Lower a match expression.
    ///
    /// Mirrors `lower_if`'s deferred-merge reconciliation: each arm is lowered
    /// into its own block and its exit state captured (without jumping); after
    /// the whole decision tree is walked, the merge block is built from the
    /// intersection of values that stayed live on *every* reaching edge, and
    /// each edge drops the values it kept that are dead at the merge. This lets
    /// an arm consume (move out of) the scrutinee on some edges but not others.
    /// Lower a match scrutinee. A `match` takes ownership of its @owned
    /// scrutinee (each arm moves payloads out of it or drops it whole). For a
    /// *mono-dependent* scrutinee local — a conditionally-Copyable container
    /// gated on an unconstrained type param (e.g. `match self` where
    /// `self: Result[T,E]`) — the normal `lower_expr` path emits
    /// `emit_value_use` → a real `CopyValue` (pre-mono the type reports
    /// `Bitwise`) and keeps the original local tracked. Monomorphized with a
    /// non-Copyable arg, that copy becomes a bitwise alias and the surviving
    /// original double-frees when its arm/merge drop runs. Instead we **move**
    /// the local into the match (a fresh @owned result; the source is consumed).
    /// Sound because a mono-dependent value is never *guaranteed* Copyable, so
    /// it can't be used after the match — the frontend would have required a
    /// `Copyable` bound, which makes it no longer mono-dependent.
    ///
    /// Unconditionally non-Copyable scrutinees already move via
    /// `emit_copy_value`; genuinely-Copyable scrutinees keep the copy (they may
    /// be read after the match), so both route through `lower_expr` unchanged.
    /// Returns the scrutinee and whether it is an ADDRESS (place mode): a
    /// non-copyable ref result can't be copied out, so it is pinned as an
    /// address like a place-mode scrutinee and its view ends here.
    fn lower_match_scrutinee(
        &mut self,
        scrutinee_expr: HirExprId,
        has_guard: bool,
    ) -> (ValueId, bool) {
        let expr = self.hir.exprs[scrutinee_expr].clone();
        if let HirExpr::Local(hir_local, _) = &expr
            && !self.is_var_local(hir_local)
        {
            let val = self.map_local(*hir_local);
            let vdef = self.body.value(val);
            if vdef.ownership == Ownership::Owned && self.copy_behavior_is_mono_dependent(vdef.ty) {
                return (self.emit_move_value(val), false);
            }
        }
        let val = self.lower_expr(scrutinee_expr);
        // Stage-1 scrutinee decay: a match scrutinee is a VALUE context — a
        // ref-typed scrutinee (ret_borrow call result) is copied out and its
        // borrow ends here, BEFORE the decision tree's branch terminators
        // (a live ref at the first Branch would be a false E497). A named
        // binding scrutinee is not copied: its borrow threads through the
        // arms as a @guaranteed block param.
        if self.ref_results.contains(&val) {
            // A ref call result (`match xs(i)`, `xs(1) is A`, an `any P`
            // element) is pinned as an address so no view reaches the
            // branches, and the match reads it in place: only the payload
            // fields an arm binds are copied, never the whole value. Copying
            // it out first cloned the entire scrutinee (an `Instr` with a
            // `String` case ran its clone shim on every `match code(pc)`).
            //
            // Not with a guard: a guard is user code that runs between the
            // pin and later arms' reads, and can mutate the storage the
            // address points into (`.T(s) if grow(arr)` reallocating `arr`),
            // so such a match still copies the scrutinee out. A non-copyable
            // pointee has no copy to fall back on and is always pinned.
            let copyable = self.is_copy_type(self.body.value(val).ty);
            if !self.ref_binding_vals.contains_key(&val) && (!copyable || !has_guard) {
                return (self.pin_view_address(val), true);
            }
            // A named ref binding matches through the view itself, like a
            // borrowed parameter: arms copy only the payloads they bind.
            // Copying it out first cloned the whole referent, so
            // `let x = &xs(i); match x` cost more than `match xs(i)`. The
            // binding's borrow keeps the referent frozen across a guard.
            if self.ref_binding_vals.contains_key(&val) {
                return (val, false);
            }
            let owned = self.emit_copy_value(val);
            self.end_ref_if_single_use(val);
            return (owned, false);
        }
        (val, false)
    }

    /// End the single-use refs a decision-tree test loaded since `before`
    /// (the `&V` inside a lent `Optional[&V]` scrutinee). A test only reads
    /// through them and the subtrees re-project from the scrutinee, so they
    /// end before the branch instead of crossing it (E497).
    fn end_path_refs(&mut self, before: &[ValueId]) {
        let loaded: Vec<ValueId> = self
            .tracked_expr_refs()
            .into_iter()
            .filter(|v| !before.contains(v))
            .collect();
        for r in loaded.into_iter().rev() {
            self.emit_end_borrow(r);
        }
    }

    /// The raw address of `view`, rooted where the viewed storage lives;
    /// the view itself ends here unless a named binding owns it.
    fn pin_view_address(&mut self, view: ValueId) -> ValueId {
        let pointee = self.body.value(view).ty;
        let ptr_ty = self.ctx.module.ty_arena.pointer(pointee);
        let addr = self.emit_op1(Op::PtrTo(pointee), view, ptr_ty);
        // The address lives where the viewed storage lives: inherit its
        // provenance root (as `FieldAddr` does). Otherwise it self-roots
        // `Local` and a `&mutating` payload binder on a `mutating` receiver
        // (`match self { .Some(&mutating v) => .Some(v), … }`) fails E494
        // "borrows local" when returned.
        let view_root = self.body.value(view).root;
        self.stamp_root(addr, view_root);
        // The view's job is done — the address stays valid while the
        // underlying storage lives (var slot / pinned temp / borrowed
        // receiver). Named bindings keep their own lifecycle.
        if !self.ref_binding_vals.contains_key(&view) {
            let src = self.body.value(view).borrow_source;
            self.emit_end_borrow(view);
            // A sub-borrow of a ref call result (`xs(1) is A`) was that
            // ref's single use: end it too, or it reaches the decision
            // tree's first branch (E497), as a direct call's arg does.
            if let Some(src) = src
                && self.ref_results.contains(&src)
            {
                self.end_ref_if_single_use(src);
            }
        }
        addr
    }

    /// Place-mode scrutinee: evaluate the scrutinee as a PLACE and pin its
    /// raw address. The address is an OWNED pointer scalar, so it threads
    /// through the decision tree's block params with the existing machinery
    /// (no @guaranteed block args needed); each test/leaf materializes an
    /// intra-block view via `BeginBorrowAddr`. An rvalue scrutinee's owned
    /// temp stays scope-tracked — it IS the match-scoped pin, destroyed at
    /// the merge.
    fn lower_match_scrutinee_place(
        &mut self,
        scrutinee_expr: HirExprId,
        mutating: bool,
    ) -> ValueId {
        // A binding scrutinee read bypasses the Local arm's counter.
        if let HirExpr::Local(l, _) = &self.hir.exprs[scrutinee_expr]
            && !self.is_var_local(l)
        {
            let l = *l;
            self.note_binding_read(l, scrutinee_expr);
        }
        let convention = if mutating {
            ParamConvention::MutBorrow
        } else {
            ParamConvention::Borrow
        };
        let view = self
            .prepare_call_arg_for_expr(scrutinee_expr, convention)
            .value;
        self.pin_view_address(view)
    }

    /// Which arms of a match on a non-Copyable local move it, when the match
    /// has to leave the local in place on the other arms.
    ///
    /// The move checker charges an arm with the move only if it binds a
    /// non-Copyable part by value, so `if let .Err(e) = r { return }` leaves
    /// `r` usable. The match then tests `r` in place, and only the moving arms
    /// take it (`emit_success_leaf`). `None` keeps the whole-value move, which
    /// is the same thing when every arm moves or nothing reads the local
    /// again, and lets arms move Cloneable payloads instead of cloning them.
    /// So does a guard: it can write the local between the test and the take,
    /// and a binding whose type is only known after monomorphization, which
    /// may or may not move.
    ///
    /// A `var` slot this body doesn't own (a `mutating` parameter, a captured
    /// local) can't be moved out of at all, so there every match that moves
    /// nothing has to stay in place, even with a guard. A guard that writes
    /// the slot then changes what the arm reads, as it does for a Copyable
    /// scrutinee and for `&` binders.
    fn plan_late_take(
        &mut self,
        scrutinee_expr: HirExprId,
        arms: &[HirMatchArm],
    ) -> Option<(HirExprId, Vec<bool>)> {
        let HirExpr::Local(local, _) = self.hir.exprs[scrutinee_expr] else {
            return None;
        };
        let is_var = self.is_var_local(&local);
        let owned = if is_var {
            matches!(
                self.var_entry(local),
                Some(super::ScopeEntry::Var {
                    borrowed: false,
                    ..
                })
            )
        } else {
            let value = self.map_local(local);
            self.body.value(value).ownership == Ownership::Owned
        };
        let read_again = !self.is_single_use(local) || !self.loop_stack.is_empty();
        let ty = self.resolve_local_type(local);
        let lent = is_var && !owned;
        if !self.is_non_copyable(ty) || !(owned || lent) {
            return None;
        }
        if owned && (!read_again || arms.iter().any(|a| a.guard.is_some())) {
            return None;
        }
        let mut moves = Vec::with_capacity(arms.len());
        for arm in arms {
            let mut bound = Default::default();
            kestrel_type_infer::captures::collect_pat_bindings(&self.hir, arm.pattern, &mut bound);
            let mut arm_moves = false;
            for binding in bound {
                if self.local_is_ref(binding) {
                    continue;
                }
                let ty = self.resolve_local_type(binding);
                if self.is_non_copyable(ty) {
                    arm_moves = true;
                } else if self.copy_behavior_is_mono_dependent(ty) {
                    return None;
                }
            }
            moves.push(arm_moves);
        }
        if lent && moves.contains(&true) {
            return None;
        }
        (!moves.iter().all(|&m| m)).then_some((scrutinee_expr, moves))
    }

    pub fn lower_match(
        &mut self,
        expr_id: HirExprId,
        scrutinee_expr: HirExprId,
        arms: &[HirMatchArm],
        source: MatchSource,
    ) -> ValueId {
        let returns = std::mem::take(&mut self.return_tail);
        let saved_arms_return = std::mem::replace(&mut self.match_arms_return, returns);
        let value = self.lower_match_inner(expr_id, scrutinee_expr, arms, source);
        self.match_arms_return = saved_arms_return;
        value
    }

    fn lower_match_inner(
        &mut self,
        expr_id: HirExprId,
        scrutinee_expr: HirExprId,
        arms: &[HirMatchArm],
        source: MatchSource,
    ) -> ValueId {
        // Irrefutable single-arm destructures (let/param) don't need branching.
        // Emit bindings directly so local_map entries survive past the match.
        if matches!(
            source,
            MatchSource::LetDestructure | MatchSource::ParamDestructure
        ) && arms.len() == 1
        {
            return self.lower_irrefutable_destructure(expr_id, scrutinee_expr, &arms[0]);
        }

        let result_ty = self.resolve_expr_type(expr_id);
        // A ref-binding scrutinee (`match r`) matches its POINTEE — the
        // decision tree's constructors come from the pointee type.
        let scrutinee_resolved_ty = match self.resolve_expr_resolved_ty(scrutinee_expr) {
            ResolvedTy::Ref { pointee, .. } => *pointee,
            other => other,
        };

        // Place mode (any `&` binder in the arms): the scrutinee is pinned
        // as an address; value mode keeps today's lowering byte-identical.
        let place_mode = self.hir.arms_borrow_mode(arms);
        // A match that moves only its bound parts (partial moves) keeps the
        // scrutinee in place too: bindings take their fields out of it.
        let part_moves = self
            .partial
            .matches
            .get(&expr_id)
            .cloned()
            .filter(|(root, _)| {
                matches!(
                    self.var_entry(*root),
                    Some(super::ScopeEntry::Var {
                        borrowed: false,
                        ..
                    })
                )
            });
        let place_mode = match (place_mode, &part_moves) {
            (None, Some(_)) => Some(false),
            (mode, _) => mode,
        };
        let late_take = match place_mode {
            None => self.plan_late_take(scrutinee_expr, arms),
            Some(_) => None,
        };
        let place_mode = place_mode.or(late_take.as_ref().map(|_| false));
        let saved_late_take = std::mem::replace(&mut self.active_late_take, late_take);
        let saved_match_moves = std::mem::replace(&mut self.active_match_moves, part_moves);
        let (scrutinee_val, place_mode) = match place_mode {
            Some(mutating) => (
                self.lower_match_scrutinee_place(scrutinee_expr, mutating),
                place_mode,
            ),
            None => match self
                .lower_match_scrutinee(scrutinee_expr, arms.iter().any(|a| a.guard.is_some()))
            {
                (val, true) => (val, Some(false)),
                (val, false) => (val, None),
            },
        };
        let scrutinee_ty = self.resolve_expr_type(scrutinee_expr);

        let saved_tracker = self.tracker.clone();
        self.tracker = super::LiveTracker::from_live(&self.all_live_tracked());
        let live_vals = self.tracker.values();
        let descs = self.tracker.descs();
        let n = live_vals.len();
        let result_ownership = self.ownership_for(result_ty);

        let tree = kestrel_pattern_matching::compile_decision_tree(
            &self.hir,
            &self.ctx.query,
            self.ctx.root,
            &scrutinee_resolved_ty,
            arms,
        );

        let snapshot = self.snapshot_scope();

        // Walk the tree, collecting each reaching arm's exit (block, result,
        // per-slot liveness) instead of jumping to a pre-built merge block.
        let mut exits: Vec<super::ArmExit> = Vec::new();
        self.emit_decision_tree_threaded(
            &tree,
            scrutinee_val,
            scrutinee_ty,
            place_mode.is_some(),
            arms,
            &mut exits,
        );

        // A slot is live at the merge only if it survived on every reaching edge.
        let mut merge_mask = vec![true; n];
        for exit in &exits {
            for (i, mask) in merge_mask.iter_mut().enumerate() {
                *mask &= exit.slots[i].1;
            }
        }
        let merge_idx: Vec<usize> = (0..n).filter(|&i| merge_mask[i]).collect();

        let mut merge_descs: Vec<(TyId, Ownership)> = vec![(result_ty, result_ownership)];
        merge_descs.extend(merge_idx.iter().map(|&i| descs[i]));
        let (merge_block, merge_param_vals) = self.new_block_with_params(&merge_descs);
        let result_param = merge_param_vals[0];
        let merge_live_params: Vec<ValueId> = merge_param_vals[1..].to_vec();

        // If `exits` is empty (every arm diverged / pure Failure) the merge block
        // has no predecessors — an unreachable join, same as `lower_if`.
        for exit in &exits {
            self.switch_to(exit.block);
            // Drop values this edge kept live but that are dead at the merge.
            for (i, &keep) in merge_mask.iter().enumerate() {
                if exit.slots[i].1 && !keep {
                    self.emit_destroy_value(exit.slots[i].0);
                }
            }
            let mut args = vec![exit.result];
            args.extend(merge_idx.iter().map(|&i| exit.slots[i].0));
            self.emit_jump(merge_block, args);
        }

        // Continue from the merge block.
        self.restore_scope(&snapshot);
        self.switch_to(merge_block);
        let merge_live_orig: Vec<ValueId> = merge_idx.iter().map(|&i| live_vals[i]).collect();
        self.rebind_scope_values(&merge_live_orig, &merge_live_params);
        // Values dead at the merge were dropped on every edge — stop tracking them.
        for i in 0..n {
            if !merge_mask[i] {
                self.consume(live_vals[i]);
            }
        }
        if result_ownership == Ownership::Owned {
            self.track_owned(result_param);
        }
        // Stage 2b: a ref-bearing result's escape taint must survive the
        // merge — join the per-edge result roots (mirror of `lower_if`).
        if self.ctx.module.escape_carry(result_ty).any() {
            let convs = self.current_param_convs();
            let mut joined: Option<kestrel_mir::value::RootProvenance> = None;
            for exit in &exits {
                let d = self.body.value(exit.result);
                if d.root != kestrel_mir::value::RootProvenance::Local(exit.result) {
                    let r = d.root;
                    joined = Some(match joined {
                        None => r,
                        Some(j) => j.join(r, &convs),
                    });
                }
            }
            if let Some(root) = joined {
                self.stamp_root(result_param, root);
            }
        }

        // Restore outer tracker, propagating survivors and dropping the dead.
        self.tracker = saved_tracker;
        self.tracker.rebind(&merge_live_orig, &merge_live_params);
        for i in 0..n {
            if !merge_mask[i] {
                self.tracker.remove(live_vals[i]);
            }
        }

        self.active_match_moves = saved_match_moves;
        self.active_late_take = saved_late_take;
        // Reconcile conditional moves of `var` slots across the match arms.
        let reaching: Vec<&super::ArmExit> = exits.iter().collect();
        self.fold_var_inits(&reaching);

        // Every arm diverged: the merge has no predecessors. Leave no open
        // block, or an enclosing `if`/loop would treat the dead merge as a
        // live exit (with every arm's moves applied) and thread or drop
        // values on a path that never runs.
        if exits.is_empty() {
            self.current_block = None;
        }

        result_param
    }

    /// Fast path for irrefutable single-arm destructures (`let (a, b) = expr`).
    ///
    /// No branching needed — emit bindings directly in the current block.
    /// This keeps local_map entries alive for code after the match.
    fn lower_irrefutable_destructure(
        &mut self,
        _expr_id: HirExprId,
        scrutinee_expr: HirExprId,
        arm: &HirMatchArm,
    ) -> ValueId {
        // A destructure that moves only some parts of an owned place
        // (`let (x, _) = t`) keeps the place and takes just those parts.
        let part_moves = self
            .partial
            .matches
            .get(&_expr_id)
            .cloned()
            .filter(|(root, _)| {
                matches!(
                    self.var_entry(*root),
                    Some(super::ScopeEntry::Var {
                        borrowed: false,
                        ..
                    })
                )
            });
        // `&` / `&mutating` binders (`let (&a, b) = pair`) borrow the
        // scrutinee place, so they bind in place like a partial move.
        let ref_mode = self.hir.arms_borrow_mode(std::slice::from_ref(arm));
        if part_moves.is_some() || ref_mode.is_some() {
            let mutating = ref_mode.unwrap_or(false);
            return self.lower_destructure_in_place(scrutinee_expr, arm, part_moves, mutating);
        }
        let scrutinee_val = self.lower_destructure_scrutinee(scrutinee_expr);
        let scrutinee_ty = self.resolve_expr_type(scrutinee_expr);
        let scrutinee_resolved_ty = self.resolve_expr_resolved_ty(scrutinee_expr);

        let tree = kestrel_pattern_matching::compile_decision_tree(
            &self.hir,
            &self.ctx.query,
            self.ctx.root,
            &scrutinee_resolved_ty,
            std::slice::from_ref(arm),
        );

        // Extract bindings from the decision tree's Success leaf.
        let bindings = Self::extract_irrefutable_bindings(&tree);
        self.emit_bindings(&bindings, scrutinee_val, scrutinee_ty);

        // Lower the arm body (typically `()` for let destructures).
        self.lower_expr(arm.body)
    }

    /// The scrutinee of an irrefutable destructure. The desugared
    /// `$let_tmp` of `let (a, b) = f()` is read only here, so it is MOVED:
    /// a copy would leave the temp holding a second reference until scope
    /// exit, and a copy-on-write binding (`a: Array`) would then fork its
    /// whole buffer on the first write.
    fn lower_destructure_scrutinee(&mut self, scrutinee_expr: HirExprId) -> ValueId {
        let is_temp = matches!(
            self.hir.exprs[scrutinee_expr],
            HirExpr::Local(local, _) if self.hir.locals[local].name == LET_DESTRUCTURE_TEMP
        );
        if !is_temp {
            return self.lower_expr(scrutinee_expr);
        }
        if let Some(v) = self.try_move_var_local(scrutinee_expr) {
            return v;
        }
        self.lower_expr_for_consuming(scrutinee_expr)
    }

    /// `lower_irrefutable_destructure` for a partial move or `&` binders:
    /// bind from the pinned scrutinee address; moving bindings take their
    /// fields out of the slot (`emit_bindings_place`), `&` binders borrow
    /// it (a mutable place when `mutating`), the rest copy as usual.
    fn lower_destructure_in_place(
        &mut self,
        scrutinee_expr: HirExprId,
        arm: &HirMatchArm,
        part_moves: Option<(LocalId, Vec<(LocalId, Vec<FieldIdx>)>)>,
        mutating: bool,
    ) -> ValueId {
        let addr = self.lower_match_scrutinee_place(scrutinee_expr, mutating);
        let scrutinee_ty = self.resolve_expr_type(scrutinee_expr);
        let scrutinee_resolved_ty = self.resolve_expr_resolved_ty(scrutinee_expr);
        let tree = kestrel_pattern_matching::compile_decision_tree(
            &self.hir,
            &self.ctx.query,
            self.ctx.root,
            &scrutinee_resolved_ty,
            std::slice::from_ref(arm),
        );
        let bindings = Self::extract_irrefutable_bindings(&tree);
        let saved = std::mem::replace(&mut self.active_match_moves, part_moves);
        self.emit_bindings_place(&bindings, addr, scrutinee_ty);
        self.active_match_moves = saved;
        self.lower_expr(arm.body)
    }

    /// Walk a decision tree to find the Success leaf's bindings.
    /// For irrefutable patterns the tree is a chain of single-case Switches
    /// ending in Success.
    fn extract_irrefutable_bindings(tree: &DecisionTree) -> Vec<Binding> {
        match tree {
            DecisionTree::Success { bindings, .. } => bindings.clone(),
            DecisionTree::Switch { cases, default, .. } => {
                if cases.len() == 1 {
                    Self::extract_irrefutable_bindings(&cases[0].1)
                } else if let Some(def) = default {
                    Self::extract_irrefutable_bindings(def)
                } else {
                    Vec::new()
                }
            },
            DecisionTree::Guard { success, .. } => Self::extract_irrefutable_bindings(success),
            DecisionTree::Failure => Vec::new(),
        }
    }

    /// Recursively emit a decision tree, threading live @owned values
    /// through every branch/switch as block parameters. Each reaching arm's
    /// exit (block, result, per-slot liveness) is pushed to `exits` rather than
    /// jumped to a merge block — `lower_match` builds the merge afterward.
    /// `place` = place mode: `scrutinee` is the pinned ADDRESS of the
    /// scrutinee place (an owned pointer scalar that threads through block
    /// params); every read materializes an intra-block view via
    /// `BeginBorrowAddr`. Value mode (`false`) is byte-identical to the
    /// pre-place lowering.
    fn emit_decision_tree_threaded(
        &mut self,
        tree: &DecisionTree,
        scrutinee: ValueId,
        scrutinee_ty: TyId,
        place: bool,
        arms: &[HirMatchArm],
        exits: &mut Vec<super::ArmExit>,
    ) {
        match tree {
            DecisionTree::Switch {
                path,
                ty,
                cases,
                default,
            } => {
                // A switch with no constructor cases (or one case and no
                // default) is degenerate — it always falls through. Recurse
                // without extracting/testing, which also avoids copying a
                // non-Copyable value just to compute an unused discriminant.
                if cases.is_empty() {
                    if let Some(def_tree) = default {
                        self.emit_decision_tree_threaded(
                            def_tree,
                            scrutinee,
                            scrutinee_ty,
                            place,
                            arms,
                            exits,
                        );
                    } else {
                        self.emit_panic("match failure: empty switch");
                    }
                    return;
                }

                if cases.len() == 1 && default.is_none() {
                    self.emit_decision_tree_threaded(
                        &cases[0].1,
                        scrutinee,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );
                    return;
                }

                // Boolean branch
                if cases.len() == 2
                    && matches!(&cases[0].0, Constructor::True)
                    && matches!(&cases[1].0, Constructor::False)
                {
                    // Bool is Copyable — extract-copy is fine here. Place
                    // mode reads through an intra-block view of the pinned
                    // address; the owned copy joins the extra test values
                    // destroyed per successor.
                    let refs_before = self.tracked_expr_refs();
                    let test_val = if place {
                        let view = self.emit_begin_borrow_addr(scrutinee, scrutinee_ty);
                        let (proj, _) = self.apply_access_path(view, scrutinee_ty, path);
                        let owned = self.emit_copy_value(proj);
                        self.emit_end_borrow(view);
                        owned
                    } else {
                        let proj = self.apply_access_path(scrutinee, scrutinee_ty, path).0;
                        // Read through a lent payload: copy the Bool out
                        // before its ref ends.
                        if self.body.value(proj).ownership == Ownership::Guaranteed {
                            self.emit_copy_value(proj)
                        } else {
                            proj
                        }
                    };
                    self.end_path_refs(&refs_before);
                    let branch_snapshot = self.snapshot_scope();
                    let current_live: Vec<ValueId> =
                        self.all_live_tracked().iter().map(|&(v, _, _)| v).collect();
                    let local_descs: Vec<(TyId, Ownership)> = current_live
                        .iter()
                        .map(|&v| (self.body.value(v).ty, self.body.value(v).ownership))
                        .collect();

                    // The @owned test copy (and any earlier boolean-test copies
                    // accumulated through nested splits) are scope-owned but not
                    // match slots — they exist only for the branch condition. Like
                    // the general-switch discriminant and the string-chain test
                    // intermediates below, they must be destroyed in each successor;
                    // otherwise they reach the leaf live with no consumer and no
                    // merge edge, failing OSSA verify ("@owned value live at block
                    // exit but never consumed"). The scrutinee itself stays a slot,
                    // so the `tracker` filter never destroys it here.
                    let tracker_set: std::collections::HashSet<ValueId> =
                        self.tracker.values().into_iter().collect();
                    let extra_vals: Vec<ValueId> = current_live
                        .iter()
                        .filter(|v| !tracker_set.contains(v))
                        .copied()
                        .collect();

                    let (true_block, true_params) = self.new_block_with_params(&local_descs);
                    let (false_block, false_params) = self.new_block_with_params(&local_descs);
                    self.emit_branch(
                        test_val,
                        true_block,
                        current_live.clone(),
                        false_block,
                        current_live.clone(),
                    );

                    self.switch_to(true_block);
                    self.rebind_scope_values(&current_live, &true_params);
                    self.destroy_extra_test_values(&extra_vals, &current_live, &true_params);
                    let rebound = rebound_value(scrutinee, &current_live, &true_params);
                    self.emit_decision_tree_threaded(
                        &cases[0].1,
                        rebound,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );

                    self.restore_scope(&branch_snapshot);
                    self.switch_to(false_block);
                    self.rebind_scope_values(&current_live, &false_params);
                    self.destroy_extra_test_values(&extra_vals, &current_live, &false_params);
                    let rebound = rebound_value(scrutinee, &current_live, &false_params);
                    self.emit_decision_tree_threaded(
                        &cases[1].1,
                        rebound,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );
                    return;
                }

                // String literal chain: one `Matchable.matches` test per case.
                if cases
                    .iter()
                    .any(|(c, _)| matches!(c, Constructor::StringLiteral(_)))
                {
                    // Each test borrows the CURRENT scrutinee: the branch
                    // threads the scrutinee into its successors, so a value
                    // computed before the chain is stale after the first test,
                    // and an owned copy taken up front is never released on
                    // the failing edges (it leaked in place mode). Place mode
                    // reads through a fresh intra-block view of the pinned
                    // address instead of a borrow.
                    let test_mir_ty = lower_resolved_ty(self.ctx, ty);
                    let chain = TestChain {
                        cases,
                        default: default.as_deref(),
                        scrutinee,
                        scrutinee_ty,
                        place,
                        failure: "match failure: non-exhaustive string patterns",
                    };
                    self.emit_test_chain(chain, arms, exits, &mut |this, ctor, current| {
                        let Constructor::StringLiteral(lit) = ctor else {
                            return None;
                        };
                        if place {
                            let view = this.emit_begin_borrow_addr(current, scrutinee_ty);
                            let test_val = this.apply_access_path(view, scrutinee_ty, path).0;
                            let cmp = this.emit_string_match_test(test_val, test_mir_ty, lit);
                            this.emit_end_borrow(view);
                            return Some(cmp);
                        }
                        let borrow = (this.body.value(current).ownership != Ownership::Guaranteed)
                            .then(|| this.emit_begin_borrow(current));
                        let base = borrow.unwrap_or(current);
                        let test_val = this.apply_access_path(base, scrutinee_ty, path).0;
                        let cmp = this.emit_string_match_test(test_val, test_mir_ty, lit);
                        if let Some(b) = borrow {
                            this.emit_end_borrow(b);
                        }
                        Some(cmp)
                    });
                    return;
                }

                // `is T` chain: one table comparison per case (existentials
                // design §8b). The payload set is open, so there is always a
                // default.
                if cases
                    .iter()
                    .any(|(c, _)| matches!(c, Constructor::TypeTest(_)))
                {
                    let chain = TestChain {
                        cases,
                        default: default.as_deref(),
                        scrutinee,
                        scrutinee_ty,
                        place,
                        failure: "match failure: non-exhaustive type tests",
                    };
                    self.emit_test_chain(chain, arms, exits, &mut |this, ctor, current| {
                        let Constructor::TypeTest(target) = ctor else {
                            return None;
                        };
                        Some(this.emit_type_test_at(current, scrutinee_ty, place, path, target))
                    });
                    return;
                }

                // General switch — read the discriminant via a borrow so a
                // non-Copyable scrutinee/payload is never illegally copied just
                // to be inspected. The borrow is closed right after the read.
                // Place mode: the read goes through an intra-block view of
                // the pinned address.
                let refs_before = self.tracked_expr_refs();
                let (disc_operand, borrow_to_end) = if place {
                    let view = self.emit_begin_borrow_addr(scrutinee, scrutinee_ty);
                    let operand = if path.is_empty() {
                        view
                    } else {
                        self.apply_access_path(view, scrutinee_ty, path).0
                    };
                    (operand, Some(view))
                } else if path.is_empty() {
                    (scrutinee, None)
                } else if self.body.value(scrutinee).ownership == Ownership::Guaranteed {
                    (
                        self.apply_access_path(scrutinee, scrutinee_ty, path).0,
                        None,
                    )
                } else {
                    let borrow = self.emit_begin_borrow(scrutinee);
                    (
                        self.apply_access_path(borrow, scrutinee_ty, path).0,
                        Some(borrow),
                    )
                };
                // An array switch dispatches on element COUNT, not the
                // aggregate's (meaningless) discriminant. Compute the length
                // via the `ArrayMatchable.matchLength()` witness; the array
                // cases were mapped to int-literal/range cases against it
                // (`constructor_to_switch_case`).
                let is_array_switch = cases
                    .iter()
                    .any(|(c, _)| matches!(c, Constructor::Array { .. }));
                let disc_operand = if is_array_switch {
                    let array_ty = lower_resolved_ty(self.ctx, ty);
                    self.emit_array_match_length(disc_operand, array_ty)
                } else {
                    disc_operand
                };
                // An integer switch reads the value at its own width and
                // signedness (the enum-tag default is 32-bit, which truncated
                // `5000000000` to `705032704`).
                let domain = if is_array_switch {
                    None
                } else {
                    kestrel_pattern_matching::constructor::int_domain(
                        &self.ctx.query,
                        self.ctx.root,
                        ty,
                    )
                };
                let discriminant = match domain {
                    Some(d) => self.emit_int_discriminant(disc_operand, d.bits),
                    None => self.emit_discriminant(disc_operand),
                };
                self.end_path_refs(&refs_before);
                if let Some(borrow) = borrow_to_end {
                    self.emit_end_borrow(borrow);
                }

                // Snapshot and live set after discriminant so it's included
                let branch_snapshot = self.snapshot_scope();
                let switch_live: Vec<ValueId> =
                    self.all_live_tracked().iter().map(|&(v, _, _)| v).collect();
                let switch_descs: Vec<(TyId, Ownership)> = switch_live
                    .iter()
                    .map(|&v| (self.body.value(v).ty, self.body.value(v).ownership))
                    .collect();

                let mut switch_arms: Vec<SwitchArm> = Vec::with_capacity(cases.len());
                let mut case_blocks = Vec::with_capacity(cases.len());
                for (ctor, _) in cases.iter() {
                    let pattern = constructor_to_switch_case(self, ctor, domain);
                    let (block, params) = self.new_block_with_params(&switch_descs);
                    switch_arms.push(SwitchArm {
                        pattern,
                        target: block,
                        args: switch_live.clone(),
                    });
                    case_blocks.push((block, params));
                }
                let default_block = default.as_ref().map(|_| {
                    let (block, params) = self.new_block_with_params(&switch_descs);
                    switch_arms.push(SwitchArm {
                        pattern: SwitchCase::Wildcard,
                        target: block,
                        args: switch_live.clone(),
                    });
                    (block, params)
                });

                self.emit_switch(discriminant, switch_arms);

                // Identify values that are forwarded but not in the original tracker.
                // These (like the discriminant) must be destroyed in each arm since
                // they won't be forwarded to the merge block.
                let tracker_set: std::collections::HashSet<ValueId> =
                    self.tracker.values().into_iter().collect();
                let extra_vals: Vec<ValueId> = switch_live
                    .iter()
                    .filter(|v| !tracker_set.contains(v))
                    .copied()
                    .collect();

                for (i, ((_, subtree), (block_id, params))) in
                    cases.iter().zip(case_blocks.iter()).enumerate()
                {
                    if i > 0 {
                        self.restore_scope(&branch_snapshot);
                    }
                    self.switch_to(*block_id);
                    self.rebind_scope_values(&switch_live, params);
                    // Destroy values that aren't in the tracker (e.g., discriminant)
                    self.destroy_extra_test_values(&extra_vals, &switch_live, params);
                    let rebound = rebound_value(scrutinee, &switch_live, params);
                    self.emit_decision_tree_threaded(
                        subtree,
                        rebound,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );
                }

                if let (Some(def_tree), Some((def_block, def_params))) = (default, default_block) {
                    self.restore_scope(&branch_snapshot);
                    self.switch_to(def_block);
                    self.rebind_scope_values(&switch_live, &def_params);
                    self.destroy_extra_test_values(&extra_vals, &switch_live, &def_params);
                    let rebound = rebound_value(scrutinee, &switch_live, &def_params);
                    self.emit_decision_tree_threaded(
                        def_tree,
                        rebound,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );
                }
            },

            DecisionTree::Success {
                arm_index,
                bindings,
            } => {
                self.emit_success_leaf(
                    *arm_index,
                    bindings,
                    scrutinee,
                    scrutinee_ty,
                    place,
                    arms,
                    exits,
                );
            },

            DecisionTree::Guard {
                arm_index,
                bindings,
                failure,
                ..
            } => {
                // `success` is always a `Success { bindings: [] }` leaf (the
                // bindings are hoisted onto this Guard node), so we commit the
                // arm directly in the success branch using the guard's bindings.
                let guard_expr = arms.get(*arm_index).and_then(|a| a.guard);
                let Some(guard_expr) = guard_expr else {
                    // No guard expression — behave as a plain success leaf.
                    self.emit_success_leaf(
                        *arm_index,
                        bindings,
                        scrutinee,
                        scrutinee_ty,
                        place,
                        arms,
                        exits,
                    );
                    return;
                };

                // Bind non-consumingly (borrow views) so the guard can read the
                // pattern variables without consuming the scrutinee — a failing
                // guard must leave it intact for the remaining patterns.
                // Snapshot at the guard's entry depth (before `push_scope`) so the
                // failure branch can restore to exactly this depth. Restoring the
                // post-`push_scope` snapshot instead would leave the stack one
                // frame too shallow (the restore is a no-op once the success
                // branch has popped), which then drops a live outer frame and
                // leaks the match's threaded slots at the merge (issue #121).
                let entry_snapshot = self.snapshot_scope();
                self.push_scope();
                if place {
                    // Place mode: guard reads go through a scope-tracked view
                    // of the pinned address; `set_terminator` ends it before
                    // the branch (same contract as the owned-borrow path).
                    let view = self.emit_begin_borrow_addr(scrutinee, scrutinee_ty);
                    for binding in bindings {
                        let (proj, _) = self.apply_access_path(view, scrutinee_ty, &binding.path);
                        self.local_map
                            .insert(binding.local_id, super::LocalBinding::Ssa(proj));
                    }
                } else {
                    self.emit_bindings_for_guard(bindings, scrutinee, scrutinee_ty);
                }
                let guard_val = self.lower_expr(guard_expr);
                // A match guard is the one condition position that isn't a
                // `HirExpr::If`, so it needs the same coercion independently.
                // The synthesized scalar (when one is emitted) is picked up by
                // the `extra_vals` sweep below like every other guard temporary.
                let guard_val = self.coerce_condition_to_i1(guard_val, "guard");
                let guard_live: Vec<ValueId> =
                    self.all_live_tracked().iter().map(|&(v, _, _)| v).collect();
                let guard_descs: Vec<(TyId, Ownership)> = guard_live
                    .iter()
                    .map(|&v| (self.body.value(v).ty, self.body.value(v).ownership))
                    .collect();

                // The guard expression's @owned temporaries (boxed literals, the
                // boolean result, etc.) are scope-owned but not match slots: the
                // branch only *reads* the condition, and neither the arm body nor
                // the remaining patterns consume them. Like the switch
                // discriminant and boolean-split copies above, they must be
                // destroyed in each successor or they reach the leaf live with no
                // consumer (OSSA "@owned value live at block exit but never
                // consumed" — issue #121). The scrutinee stays a tracked slot, so
                // the filter never drops it.
                let tracker_set: std::collections::HashSet<ValueId> =
                    self.tracker.values().into_iter().collect();
                let extra_vals: Vec<ValueId> = guard_live
                    .iter()
                    .filter(|v| !tracker_set.contains(v))
                    .copied()
                    .collect();

                let (success_block, success_params) = self.new_block_with_params(&guard_descs);
                let (failure_block, failure_params) = self.new_block_with_params(&guard_descs);
                self.emit_branch(
                    guard_val,
                    success_block,
                    guard_live.clone(),
                    failure_block,
                    guard_live.clone(),
                );

                // Success: commit the arm — move-out bindings, body, capture exit.
                self.switch_to(success_block);
                self.rebind_scope_values(&guard_live, &success_params);
                self.destroy_extra_test_values(&extra_vals, &guard_live, &success_params);
                let rebound = rebound_value(scrutinee, &guard_live, &success_params);
                self.pop_scope();
                self.emit_success_leaf(
                    *arm_index,
                    bindings,
                    rebound,
                    scrutinee_ty,
                    place,
                    arms,
                    exits,
                );

                // Failure: scrutinee untouched — continue matching other patterns.
                // `restore_scope` to the entry snapshot pops the guard frame and
                // returns to the entry depth in one step (no trailing `pop_scope`,
                // which would over-pop and corrupt the merge's slot accounting).
                self.restore_scope(&entry_snapshot);
                self.switch_to(failure_block);
                self.rebind_scope_values(&guard_live, &failure_params);
                self.destroy_extra_test_values(&extra_vals, &guard_live, &failure_params);
                let rebound = rebound_value(scrutinee, &guard_live, &failure_params);
                self.emit_decision_tree_threaded(
                    failure,
                    rebound,
                    scrutinee_ty,
                    place,
                    arms,
                    exits,
                );
            },

            DecisionTree::Failure => {
                self.emit_panic("match failure: non-exhaustive patterns");
            },
        }
    }

    /// Emit one matched arm: bind its pattern variables (move-out for
    /// non-Copyable @owned payloads), lower the body, and capture the arm's
    /// exit. Shared by the plain `Success` leaf and a guard's success branch.
    fn emit_success_leaf(
        &mut self,
        arm_index: usize,
        bindings: &[Binding],
        scrutinee: ValueId,
        scrutinee_ty: TyId,
        place: bool,
        arms: &[HirMatchArm],
        exits: &mut Vec<super::ArmExit>,
    ) {
        self.push_scope();
        let late_take = match &self.active_late_take {
            Some((expr, moves)) if moves[arm_index] => Some(*expr),
            _ => None,
        };
        if let Some(expr) = late_take {
            let taken = self.lower_expr(expr);
            self.emit_bindings(bindings, taken, scrutinee_ty);
        } else if place {
            self.emit_bindings_place(bindings, scrutinee, scrutinee_ty);
        } else {
            self.emit_bindings(bindings, scrutinee, scrutinee_ty);
        }
        if let Some(arm) = arms.get(arm_index) {
            // In a return-position match each arm body is a return position.
            // Saved across the body: a nested match inside it resets the flag.
            let returns = self.match_arms_return;
            let body_val = if returns {
                self.lower_expr_for_return(arm.body)
            } else {
                self.lower_expr(arm.body)
            };
            self.match_arms_return = returns;
            // Arm-value decay copies in `capture_arm_exit` diagnose at the
            // arm's value expression, not the enclosing statement.
            let arm_span = super::value_expr_span(&self.hir, arm.body);
            let prev_span = self.current_span.replace(arm_span);
            let exit = self.capture_arm_exit(body_val);
            self.current_span = prev_span;
            if let Some(exit) = exit {
                exits.push(exit);
            }
        }
        self.pop_scope();
    }

    /// Destroy the per-branch test intermediates (the switch discriminant, a
    /// boolean-split copy, or string-test temporaries) threaded into a
    /// successor block. These are scope-owned values that aren't match slots:
    /// they exist only to compute the branch condition and have no edge to the
    /// merge, so each successor must consume its rebound copy. Skipping this
    /// leaves them live at the leaf with no consumer, which OSSA verify rejects
    /// as "@owned value live at block exit but never consumed".
    ///
    /// `extra` lists the pre-rebind values to drop; `old`/`new` is the
    /// successor's block-param rebinding (as passed to `rebind_scope_values`).
    fn destroy_extra_test_values(&mut self, extra: &[ValueId], old: &[ValueId], new: &[ValueId]) {
        for &v in extra {
            if let Some(pos) = old.iter().position(|&o| o == v) {
                self.emit_destroy_value(new[pos]);
            }
        }
    }
}

/// Find the rebound version of `val` after a rebind from `old` to `new`.
/// If `val` appears in `old`, return the corresponding `new` entry;
/// otherwise return `val` unchanged.
fn rebound_value(val: ValueId, old: &[ValueId], new: &[ValueId]) -> ValueId {
    if let Some(pos) = old.iter().position(|&v| v == val) {
        new[pos]
    } else {
        val
    }
}

impl OssaBodyCtx<'_, '_> {
    /// Emit SSA bindings for a matched arm.
    ///
    /// Each binding's access path is applied to the scrutinee. When the
    /// scrutinee is @owned and any binding extracts a non-Copyable component
    /// (which can't be copied), the whole leaf is **moved out** of the
    /// scrutinee via consuming destructure (`emit_moveout`), consuming it.
    /// Otherwise the per-binding borrow-extract-copy path runs unchanged
    /// (Copyable matches and @guaranteed/borrowed scrutinees).
    fn emit_bindings(&mut self, bindings: &[Binding], scrutinee: ValueId, scrutinee_ty: TyId) {
        let owned = self.body.value(scrutinee).ownership == Ownership::Owned;
        let needs_moveout = owned
            && bindings
                .iter()
                .any(|b| self.path_requires_moveout(scrutinee_ty, &b.path));

        if needs_moveout {
            // Stage 2b: bindings whose path touches a ref slot extract
            // NON-destructively (the extraction loads the stored address;
            // through-ref navigation reads the pointee in place) — peel them
            // off before the consuming destructure so the moveout only
            // routes components that actually move.
            let (ref_bindings, move_bindings): (Vec<&Binding>, Vec<&Binding>) = bindings
                .iter()
                .partition(|b| self.path_touches_ref_slot(scrutinee_ty, &b.path));
            for b in ref_bindings {
                self.bind_path_copy(scrutinee, scrutinee_ty, &b.path, b.local_id);
            }
            let items: Vec<MoveItem> = move_bindings
                .iter()
                .map(|b| MoveItem {
                    path: b.path.clone(),
                    local_id: b.local_id,
                })
                .collect();
            self.emit_moveout(scrutinee, scrutinee_ty, items);
        } else {
            for binding in bindings {
                self.bind_path_copy(scrutinee, scrutinee_ty, &binding.path, binding.local_id);
            }
        }
    }

    /// Place-mode arm bindings: materialize a view of the pinned scrutinee
    /// address, then per binding either take the projection IN PLACE (`&v` —
    /// a real nested borrow, so it is scope-tracked: arm-internal control
    /// flow hits the binding E497 policy, and the borrow ends at arm scope
    /// exit) or force an owned copy (plain bindings own their value; a
    /// NotCopyable copy is the E503 backstop — use `&` for those). The view
    /// ends with the arm's scope.
    fn emit_bindings_place(
        &mut self,
        bindings: &[Binding],
        scrutinee_addr: ValueId,
        scrutinee_ty: TyId,
    ) {
        // Partial-move bindings first: take each bound field out of the
        // scrutinee's storage before any view of it is open.
        let moving = self.active_match_moves.clone();
        let mut moved_here = std::collections::HashSet::new();
        if let Some((root, moves)) = &moving {
            for binding in bindings.iter().filter(|b| b.by_ref.is_none()) {
                let Some((_, full)) = moves.iter().find(|(l, _)| *l == binding.local_id) else {
                    continue;
                };
                let Some(addr) = self.field_addr_path(scrutinee_addr, scrutinee_ty, &binding.path)
                else {
                    continue;
                };
                let ty = self.resolve_local_type(binding.local_id);
                let value = self.emit_take(addr, ty);
                self.record_var_path(*root, full, super::VarInit::DefUninit);
                self.bind_pattern_local(binding.local_id, value);
                moved_here.insert(binding.local_id);
            }
        }
        let bindings: Vec<Binding> = bindings
            .iter()
            .filter(|b| !moved_here.contains(&b.local_id))
            .cloned()
            .collect();
        let bindings = bindings.as_slice();
        let needs_mut = bindings.iter().any(|b| b.by_ref == Some(true));
        let view = if needs_mut {
            self.emit_begin_mut_borrow_addr(scrutinee_addr, scrutinee_ty)
        } else {
            self.emit_begin_borrow_addr(scrutinee_addr, scrutinee_ty)
        };
        for binding in bindings {
            let (proj, _) = self.apply_access_path(view, scrutinee_ty, &binding.path);
            match binding.by_ref {
                Some(_) => {
                    // On a ref SLOT, `proj` is already the loaded ref; the
                    // sub-borrow below aliases the same pointee (`&v` on a
                    // `&T` payload collapses — never a double ref).
                    let bound = self.emit_begin_borrow(proj);
                    self.ref_results.insert(bound);
                    self.ref_binding_vals.insert(bound, binding.local_id);
                    let uses = self.local_use_count(binding.local_id);
                    self.ref_binding_remaining.insert(binding.local_id, uses);
                    self.body.value_names.insert(bound, binding.name.clone());
                    self.local_map
                        .insert(binding.local_id, super::LocalBinding::Ssa(bound));
                },
                // Stage 2b ref slot: a plain binding of a `&T` payload binds
                // the REF (front-end types it `&T`; no decay).
                None if self.ref_results.contains(&proj) => {
                    self.register_ref_binding(proj, binding.local_id);
                },
                None => {
                    // Force the copy: place-mode plain bindings OWN their
                    // value (the direct-view binding is the legacy
                    // borrowed-scrutinee behavior).
                    let owned = self.emit_copy_value(proj);
                    self.bind_pattern_local(binding.local_id, owned);
                },
            }
        }
    }

    /// The address of the stored field/tuple element `path` names under the
    /// place at `base` (`None` through an enum downcast or array element).
    fn field_addr_path(
        &mut self,
        base: ValueId,
        base_ty: TyId,
        path: &[PathElement],
    ) -> Option<ValueId> {
        let mut addr = base;
        let mut ty = base_ty;
        for elem in path {
            // An array element is a `matchGet` call result, not a stored
            // field: there is no address to take it from.
            if self.is_array_matchable_ty(ty) {
                return None;
            }
            let idx = match elem {
                PathElement::Index(i) => FieldIdx::new(*i),
                PathElement::Field(name) => {
                    let entity = self.ty_entity(ty)?;
                    self.ctx.resolve_field_idx(entity, name)?
                },
                _ => return None,
            };
            let field_ty = match self.ctx.module.ty_arena.get(ty) {
                MirTy::Tuple(elems) => elems.get(idx.index()).copied()?,
                _ => self.struct_field_tys(ty).get(idx.index()).copied()?,
            };
            addr = self.emit_field_addr(addr, ty, idx);
            ty = field_ty;
        }
        Some(addr)
    }

    /// Borrow-extract-copy a single binding from `base` and insert it into the
    /// local map. @owned results are copied (so the binding owns its value);
    /// @guaranteed results are used directly.
    ///
    /// Note: Cloneable and NotCopyable types go through `emit_moveout` via
    /// `path_requires_moveout` when the scrutinee is @owned, so they never
    /// reach here as @owned extractions (the copy here is bitwise-safe).
    fn bind_path_copy(
        &mut self,
        base: ValueId,
        base_ty: TyId,
        path: &[PathElement],
        local_id: LocalId,
    ) {
        let refs_before = self.tracked_expr_refs();
        let (extracted, _) = self.apply_access_path(base, base_ty, path);
        // Stage 2b: a ref-slot extraction binds as a NAMED ref binding —
        // `.Some(r)` on `Optional[&T]` gives `r: &T` (no decay; reads
        // through `r` decay per-use like any binding).
        if self.ref_results.contains(&extracted) {
            self.register_ref_binding(extracted, local_id);
            return;
        }
        // A leaf read THROUGH a lent payload (`some .B(b)` on an
        // `Optional[&V]`) binds by value, like any plain binding: copy (or
        // implicitly clone) it out and end the refs the path loaded, so they
        // don't stay live into the arm and cross its branches (E497). A
        // `not Copyable` leaf can't be duplicated and keeps the borrow.
        let leaf_ty = self.body.value(extracted).ty;
        if self.body.value(extracted).ownership == Ownership::Guaranteed
            && !self.is_non_copyable(leaf_ty)
            && !self.copy_behavior_is_mono_dependent(leaf_ty)
            && self
                .tracked_expr_refs()
                .iter()
                .any(|v| !refs_before.contains(v))
        {
            let owned = self.emit_copy_value(extracted);
            self.end_path_refs(&refs_before);
            self.bind_pattern_local(local_id, owned);
            return;
        }
        // An @owned extraction off a path is already a fresh copy the
        // binding can own (`emit_enum_payload` / `emit_struct_extract` copy
        // out of an @owned operand); only the scrutinee itself (an empty
        // path) must be copied, since the match still owns it.
        let bound_val =
            if self.body.value(extracted).ownership == Ownership::Owned && extracted == base {
                self.emit_copy_value(extracted)
            } else {
                extracted
            };
        self.bind_pattern_local(local_id, bound_val);
    }

    /// Bind a pattern variable to an owned (or borrowed) value. A `var`
    /// binding of an owned value gets a frame slot, like a `var` statement
    /// (#107), so writes through it (`r.v = 1`, mutating calls) update the
    /// binding instead of consuming an immutable SSA value.
    fn bind_pattern_local(&mut self, local: kestrel_hir::LocalId, value: ValueId) {
        let is_var = self.hir.locals[local].is_mut;
        if !is_var || self.body.value(value).ownership != Ownership::Owned {
            self.local_map
                .insert(local, super::LocalBinding::Ssa(value));
            return;
        }
        let ty = self.body.value(value).ty;
        let addr = self.emit_uninit(ty);
        self.emit_store_init(addr, value);
        self.body
            .value_names
            .insert(addr, self.hir.locals[local].name.clone());
        self.local_map.insert(local, super::LocalBinding::Var(addr));
        let flag = self.maybe_alloc_var_flag(ty);
        self.track_var(addr, ty, Some(local), flag);
    }

    /// Bind pattern variables for a guard condition **without consuming** the
    /// scrutinee: borrow it once and navigate by @guaranteed views. A failing
    /// guard must leave the scrutinee intact for the remaining patterns, so we
    /// cannot move out here. The borrow is closed at the branch terminator.
    fn emit_bindings_for_guard(
        &mut self,
        bindings: &[Binding],
        scrutinee: ValueId,
        scrutinee_ty: TyId,
    ) {
        if bindings.is_empty() {
            return;
        }
        let base = if self.body.value(scrutinee).ownership == Ownership::Owned {
            self.emit_begin_borrow(scrutinee)
        } else {
            scrutinee
        };
        for binding in bindings {
            let (view, _) = self.apply_access_path(base, scrutinee_ty, &binding.path);
            self.local_map
                .insert(binding.local_id, super::LocalBinding::Ssa(view));
        }
    }

    /// An @owned scrutinee's component of type `ty` is moved out rather than
    /// borrow-extract-copied when copying it would be wrong or wasteful:
    /// NotCopyable (no clone shim, copy is illegal), Cloneable (the copy would
    /// redundantly clone an already-owned temporary — bug #180), or
    /// mono-dependent (pre-mono Bitwise but may resolve to move-only).
    ///
    /// `needs_drop` catches the Cloneable case for types whose clone is only
    /// derived structurally later (the clone-shim pass): pre-mono a plain
    /// `struct Box { var s: String }` still reports `Bitwise`, so without it
    /// `try` and `match f() { .Ok(b) => .. }` clone every struct payload (an
    /// AST node's whole subtree) and then drop the original.
    fn payload_moves_out(&self, ty: TyId) -> bool {
        !self.is_copy_type(ty)
            || self.copy_behavior_is_mono_dependent(ty)
            || kestrel_mir::ty_query::needs_drop(&self.ctx.module.ty_arena, &self.ctx.module, ty)
    }

    /// True if applying `path` to a value of `root_ty` extracts a component
    /// that an @owned scrutinee must **move out** (via `emit_moveout`) rather
    /// than borrow-extract-copy. That holds when a step's type either:
    ///   - is `not Copyable` (no clone shim — a copy would be illegal), or
    ///   - has mono-dependent copy behavior (a type param / associated
    ///     projection): pre-mono it defaults to `Bitwise`, but it can
    ///     monomorphize to a `not Copyable` type, where the copy path's
    ///     bitwise alias + whole-scrutinee drop becomes a double-free. Moving
    ///     out (consuming the scrutinee) is correct for every instantiation.
    ///
    /// Mirrors `apply_access_path`'s type resolution without emitting code.
    fn path_requires_moveout(&mut self, root_ty: TyId, path: &[PathElement]) -> bool {
        let mut current_ty = root_ty;
        let mut pending_downcast: Option<VariantIdx> = None;
        for elem in path {
            match elem {
                PathElement::Downcast(name) => {
                    let variant_idx = self
                        .ty_entity(current_ty)
                        .and_then(|e| self.ctx.resolve_variant_idx(e, name))
                        .unwrap_or(VariantIdx::new(0));
                    pending_downcast = Some(variant_idx);
                },
                PathElement::Field(name) => {
                    let field_ty = if let Some(variant_idx) = pending_downcast.take() {
                        self.resolve_enum_payload_field(current_ty, variant_idx, name)
                            .1
                    } else {
                        self.resolve_struct_field(current_ty, name).1
                    };
                    // A ref slot never moves out (the extraction is a load),
                    // and nothing BEHIND a ref can move (it's borrowed).
                    if matches!(self.ctx.module.ty_arena.get(field_ty), MirTy::Ref { .. }) {
                        return false;
                    }
                    if self.payload_moves_out(field_ty) {
                        return true;
                    }
                    current_ty = field_ty;
                },
                // An array element comes from `matchGet` (an owned call
                // result), not from destructuring the array's storage.
                PathElement::Index(_)
                    if pending_downcast.is_none() && self.is_array_matchable_ty(current_ty) =>
                {
                    return false;
                },
                PathElement::Index(i) => {
                    let field_ty = if let Some(variant_idx) = pending_downcast.take() {
                        self.resolve_enum_payload_field_by_index(
                            current_ty,
                            variant_idx,
                            FieldIdx::new(*i),
                        )
                    } else {
                        self.index_component_ty(current_ty, *i)
                    };
                    if matches!(self.ctx.module.ty_arena.get(field_ty), MirTy::Ref { .. }) {
                        return false;
                    }
                    if self.payload_moves_out(field_ty) {
                        return true;
                    }
                    current_ty = field_ty;
                },
                // Array suffix/rest patterns aren't aggregate destructures.
                // The payload is borrowed from the box in place: never moved.
                PathElement::Payload(_) => return false,
                PathElement::IndexFromEnd(_) | PathElement::RestSlice { .. } => return false,
            }
        }
        false
    }

    /// True if any step of `path` extracts through a `&T` slot. Such
    /// bindings extract non-destructively (the ref loads out; pointee
    /// components read in place) and must never route into a consuming
    /// moveout. Mirrors `path_requires_moveout`'s type walk.
    fn path_touches_ref_slot(&mut self, root_ty: TyId, path: &[PathElement]) -> bool {
        let mut current_ty = root_ty;
        let mut pending_downcast: Option<VariantIdx> = None;
        for elem in path {
            match elem {
                PathElement::Downcast(name) => {
                    let variant_idx = self
                        .ty_entity(current_ty)
                        .and_then(|e| self.ctx.resolve_variant_idx(e, name))
                        .unwrap_or(VariantIdx::new(0));
                    pending_downcast = Some(variant_idx);
                },
                PathElement::Field(name) => {
                    let field_ty = if let Some(variant_idx) = pending_downcast.take() {
                        self.resolve_enum_payload_field(current_ty, variant_idx, name)
                            .1
                    } else {
                        self.resolve_struct_field(current_ty, name).1
                    };
                    if matches!(self.ctx.module.ty_arena.get(field_ty), MirTy::Ref { .. }) {
                        return true;
                    }
                    current_ty = field_ty;
                },
                // An array element comes from `matchGet` (an owned call
                // result), not from destructuring the array's storage.
                PathElement::Index(_)
                    if pending_downcast.is_none() && self.is_array_matchable_ty(current_ty) =>
                {
                    return false;
                },
                PathElement::Index(i) => {
                    let field_ty = if let Some(variant_idx) = pending_downcast.take() {
                        self.resolve_enum_payload_field_by_index(
                            current_ty,
                            variant_idx,
                            FieldIdx::new(*i),
                        )
                    } else {
                        self.index_component_ty(current_ty, *i)
                    };
                    if matches!(self.ctx.module.ty_arena.get(field_ty), MirTy::Ref { .. }) {
                        return true;
                    }
                    current_ty = field_ty;
                },
                // The payload view is a borrow, like a ref slot.
                PathElement::Payload(_) => return true,
                PathElement::IndexFromEnd(_) | PathElement::RestSlice { .. } => return false,
            }
        }
        false
    }

    /// Recursively move bindings out of an @owned aggregate `value`, consuming
    /// it. Destructures `value` into its components (one consuming op per
    /// level), binds the components named by `items` (recursing for deeper
    /// paths), and drops every component with no binding. This is the
    /// move-out path for non-Copyable payloads.
    fn emit_moveout(&mut self, value: ValueId, value_ty: TyId, items: Vec<MoveItem>) {
        // A binding that ends here owns the whole (already @owned) value.
        if let Some(item) = items.iter().find(|it| it.path.is_empty()) {
            self.bind_pattern_local(item.local_id, value);
            return;
        }

        let (results, comp_tys, enum_variant): (Vec<ValueId>, Vec<TyId>, Option<VariantIdx>) =
            match self.aggregate_kind(value_ty) {
                AggKind::Enum => {
                    let variant_name = items.iter().find_map(|it| match it.path.first() {
                        Some(PathElement::Downcast(n)) => Some(n.clone()),
                        _ => None,
                    });
                    let Some(vname) = variant_name else {
                        // Unexpected shape — fall back to per-item copy.
                        for it in &items {
                            self.bind_path_copy(value, value_ty, &it.path, it.local_id);
                        }
                        return;
                    };
                    let variant_idx = self
                        .ty_entity(value_ty)
                        .and_then(|e| self.ctx.resolve_variant_idx(e, &vname))
                        .unwrap_or(VariantIdx::new(0));
                    let comp_tys = self.enum_variant_payload_tys(value_ty, variant_idx);
                    let results = self.emit_destructure_enum(value, variant_idx, &comp_tys);
                    (results, comp_tys, Some(variant_idx))
                },
                AggKind::Struct => {
                    let comp_tys = self.struct_field_tys(value_ty);
                    let results = self.emit_destructure_struct(value, &comp_tys);
                    (results, comp_tys, None)
                },
                AggKind::Tuple => {
                    let comp_tys = self.tuple_elem_tys(value_ty);
                    let results = self.emit_destructure_tuple(value, &comp_tys);
                    (results, comp_tys, None)
                },
                AggKind::Other => {
                    // Not a destructurable aggregate (e.g. array pattern) — fall
                    // back to per-item copy from the original value.
                    for it in &items {
                        self.bind_path_copy(value, value_ty, &it.path, it.local_id);
                    }
                    return;
                },
            };

        // Route each item to its component, stripping the consumed prefix.
        let mut by_comp: Vec<Vec<MoveItem>> = (0..results.len()).map(|_| Vec::new()).collect();
        for it in items {
            let (comp_idx, rest) = self.route_item(value_ty, enum_variant, &it.path);
            match comp_idx {
                Some(ci) if ci < by_comp.len() => by_comp[ci].push(MoveItem {
                    path: rest,
                    local_id: it.local_id,
                }),
                _ => {
                    // Shouldn't happen for a well-formed pattern; the component
                    // is dropped below since nothing routed into it.
                },
            }
        }

        for (ci, sub) in by_comp.into_iter().enumerate() {
            if sub.is_empty() {
                self.emit_destroy_value(results[ci]);
            } else {
                self.emit_moveout(results[ci], comp_tys[ci], sub);
            }
        }
    }

    /// Map an item's leading path element to a component index of the just-
    /// destructured `value_ty`, returning the remaining (stripped) path.
    fn route_item(
        &mut self,
        value_ty: TyId,
        enum_variant: Option<VariantIdx>,
        path: &[PathElement],
    ) -> (Option<usize>, Vec<PathElement>) {
        if let Some(variant_idx) = enum_variant {
            // Enum payload paths are `[Downcast(V), accessor, ...rest]`.
            if path.len() >= 2 && matches!(path[0], PathElement::Downcast(_)) {
                let comp = match &path[1] {
                    PathElement::Index(i) => Some(*i),
                    PathElement::Field(name) => Some(
                        self.resolve_enum_payload_field(value_ty, variant_idx, name)
                            .0
                            .index(),
                    ),
                    _ => None,
                };
                return (comp, path[2..].to_vec());
            }
            return (None, path.to_vec());
        }
        // Struct/tuple paths are `[accessor, ...rest]`.
        if let Some(first) = path.first() {
            let comp = match first {
                PathElement::Index(i) => Some(*i),
                PathElement::Field(name) => {
                    Some(self.resolve_struct_field(value_ty, name).0.index())
                },
                _ => None,
            };
            return (comp, path[1..].to_vec());
        }
        (None, path.to_vec())
    }

    /// Classify an aggregate type for destructuring.
    fn aggregate_kind(&self, ty: TyId) -> AggKind {
        match self.ctx.module.ty_arena.get(ty) {
            MirTy::Named { entity, .. } => {
                let e = *entity;
                if self.ctx.module.enums.contains_key(&e) {
                    AggKind::Enum
                } else if self.ctx.module.structs.contains_key(&e) {
                    AggKind::Struct
                } else {
                    AggKind::Other
                }
            },
            MirTy::Tuple(_) => AggKind::Tuple,
            _ => AggKind::Other,
        }
    }

    /// All payload field types of an enum variant, with generic substitution.
    pub(crate) fn enum_variant_payload_tys(
        &mut self,
        enum_ty: TyId,
        variant_idx: VariantIdx,
    ) -> Vec<TyId> {
        let (entity, type_args) = match self.ctx.module.ty_arena.get(enum_ty) {
            MirTy::Named {
                entity, type_args, ..
            } => (Some(*entity), type_args.clone()),
            _ => (None, vec![]),
        };
        let Some(entity) = entity else {
            return vec![];
        };
        // Collect raw field tys + type-param entities, releasing the edef borrow
        // before substituting (which needs &mut ty_arena).
        let (raw_tys, tp_entities): (Vec<TyId>, Vec<Entity>) = match self
            .ctx
            .module
            .enums
            .get(&entity)
            .and_then(|edef| edef.cases.get(variant_idx.index()).map(|c| (c, edef)))
        {
            // Logical: a boxed `indirect` case answers its declared fields.
            Some((_, edef)) => (
                edef.logical_fields(variant_idx.index())
                    .iter()
                    .map(|f| f.ty)
                    .collect(),
                edef.type_params.iter().map(|tp| tp.entity).collect(),
            ),
            None => (vec![], vec![]),
        };
        self.substitute_all(raw_tys, &tp_entities, &type_args)
    }

    /// All field types of a struct, with generic substitution.
    pub(crate) fn struct_field_tys(&mut self, struct_ty: TyId) -> Vec<TyId> {
        let (entity, type_args) = match self.ctx.module.ty_arena.get(struct_ty) {
            MirTy::Named {
                entity, type_args, ..
            } => (Some(*entity), type_args.clone()),
            _ => (None, vec![]),
        };
        let Some(entity) = entity else {
            return vec![];
        };
        let (raw_tys, tp_entities): (Vec<TyId>, Vec<Entity>) =
            match self.ctx.module.structs.get(&entity) {
                Some(sdef) => (
                    sdef.fields.iter().map(|f| f.ty).collect(),
                    sdef.type_params.iter().map(|tp| tp.entity).collect(),
                ),
                None => (vec![], vec![]),
            };
        self.substitute_all(raw_tys, &tp_entities, &type_args)
    }

    /// All element types of a tuple type.
    pub(crate) fn tuple_elem_tys(&self, tuple_ty: TyId) -> Vec<TyId> {
        match self.ctx.module.ty_arena.get(tuple_ty) {
            MirTy::Tuple(elements) => elements.clone(),
            _ => vec![],
        }
    }

    /// Substitute generic type params into a batch of field/element types.
    fn substitute_all(
        &mut self,
        raw_tys: Vec<TyId>,
        tp_entities: &[Entity],
        type_args: &[TyId],
    ) -> Vec<TyId> {
        if type_args.is_empty() || tp_entities.is_empty() {
            return raw_tys;
        }
        let mut subst = kestrel_mir::SubstMap::new();
        for (&tp, &arg) in tp_entities.iter().zip(type_args.iter()) {
            subst.type_params.insert(tp, arg);
        }
        raw_tys
            .iter()
            .map(|&t| kestrel_mir::substitute(&mut self.ctx.module.ty_arena, t, &subst))
            .collect()
    }

    /// Resolve the `ResolvedTy` for an HIR expression.
    ///
    /// Used to get the scrutinee type needed by
    /// `kestrel_pattern_matching::compile_decision_tree`.
    fn resolve_expr_resolved_ty(&self, expr_id: HirExprId) -> ResolvedTy {
        if let Some(typed) = self.typed.as_ref()
            && let Some(resolved) = typed.expr_types.get(&expr_id)
        {
            return resolved.clone();
        }
        ResolvedTy::Error
    }

    /// Apply an access path to a value, emitting SSA extraction instructions.
    /// All extractions use borrow-extract-copy: the operand stays alive for
    /// the tracker and further extractions.
    fn apply_access_path(
        &mut self,
        value: ValueId,
        value_ty: TyId,
        path: &[PathElement],
    ) -> (ValueId, TyId) {
        let mut current = value;
        let mut current_ty = value_ty;
        let mut pending_downcast: Option<(String, VariantIdx)> = None;

        for elem in path {
            match elem {
                PathElement::Field(name) => {
                    if let Some((_, variant_idx)) = pending_downcast.take() {
                        let (field_idx, field_ty) =
                            self.resolve_enum_payload_field(current_ty, variant_idx, name);
                        current = self.emit_enum_payload(current, variant_idx, field_idx, field_ty);
                        // A ref slot's extraction result is POINTEE-typed
                        // (the loaded ref is a view of the pointee), so the
                        // path continues navigating the pointee in place.
                        current_ty = self.ctx.module.ty_arena.peel_ref(field_ty);
                    } else {
                        let (field_idx, field_ty) = self.resolve_struct_field(current_ty, name);
                        current = self.emit_struct_extract(current, field_idx, field_ty);
                        current_ty = self.ctx.module.ty_arena.peel_ref(field_ty);
                    }
                },
                PathElement::Index(i) => {
                    if let Some((_, variant_idx)) = pending_downcast.take() {
                        let field_idx = FieldIdx::new(*i);
                        let field_ty = self.resolve_enum_payload_field_by_index(
                            current_ty,
                            variant_idx,
                            field_idx,
                        );
                        current = self.emit_enum_payload(current, variant_idx, field_idx, field_ty);
                        current_ty = self.ctx.module.ty_arena.peel_ref(field_ty);
                    } else if self.is_array_matchable_ty(current_ty) {
                        // Array prefix element: runtime `matchGet(i)`, not an
                        // aggregate field-extract (an array is a heap buffer,
                        // not a flat aggregate). The length switch already
                        // proved `i < matchLength()`.
                        let elem_ty = self.array_element_ty(current_ty);
                        let raw = self.emit_literal(Immediate::i64(*i as i128));
                        current = self.emit_array_match_get(current, current_ty, raw);
                        current_ty = self.ctx.module.ty_arena.peel_ref(elem_ty);
                    } else if matches!(self.aggregate_kind(current_ty), AggKind::Struct) {
                        // A struct pattern's fields are positional in the
                        // decision tree (`Constructor::Struct` children).
                        let field_ty = self.index_component_ty(current_ty, *i);
                        current = self.emit_struct_extract(current, FieldIdx::new(*i), field_ty);
                        current_ty = self.ctx.module.ty_arena.peel_ref(field_ty);
                    } else {
                        let elem_ty = self.resolve_tuple_element(current_ty, *i);
                        current = self.emit_tuple_extract(current, *i as u32, elem_ty);
                        current_ty = self.ctx.module.ty_arena.peel_ref(elem_ty);
                    }
                },
                PathElement::Downcast(variant_name) => {
                    let entity = self.ty_entity(current_ty);
                    let variant_idx = entity
                        .and_then(|e| self.ctx.resolve_variant_idx(e, variant_name))
                        .unwrap_or(VariantIdx::new(0));
                    pending_downcast = Some((variant_name.clone(), variant_idx));
                },
                // Array suffix element accessed from the end (`[.., z]`):
                // `matchGet(matchLength() - offset)`.
                PathElement::IndexFromEnd(offset) => {
                    let elem_ty = self.array_element_ty(current_ty);
                    let raw = self.emit_array_index_from_end(current, current_ty, *offset);
                    current = self.emit_array_match_get(current, current_ty, raw);
                    current_ty = self.ctx.module.ty_arena.peel_ref(elem_ty);
                },
                // `is T`: the box's payload, viewed in place as a `T`.
                PathElement::Payload(target) => {
                    let target = lower_resolved_ty(self.ctx, target);
                    current = self.emit_payload_view(current, current_ty, target);
                    current_ty = target;
                },
                // `..rest` binding: `matchSlice(prefix, matchLength() - suffix)`.
                PathElement::RestSlice {
                    prefix_len,
                    suffix_len,
                } => {
                    current =
                        self.emit_array_match_slice(current, current_ty, *prefix_len, *suffix_len);
                    current_ty = self.body.value(current).ty;
                },
            }
        }
        (current, current_ty)
    }

    /// A sequential test chain (string literals, `is T`): per case, `test`
    /// computes a Bool from the (rebound) scrutinee; a hit runs the case's
    /// subtree, a miss falls through to the next case, and the last miss runs
    /// the default. Test intermediates are destroyed on the hit edge.
    fn emit_test_chain(
        &mut self,
        chain: TestChain<'_>,
        arms: &[HirMatchArm],
        exits: &mut Vec<super::ArmExit>,
        test: &mut dyn FnMut(&mut Self, &Constructor, ValueId) -> Option<ValueId>,
    ) {
        let TestChain {
            cases,
            default,
            scrutinee,
            scrutinee_ty,
            place,
            failure,
        } = chain;
        let mut current_scrutinee = scrutinee;
        for (ctor, subtree) in cases.iter() {
            // Each test starts from the previous miss block, whose live values
            // were rebound to its params: snapshot and read them afresh, so the
            // miss edge forwards (and the hit edge keeps) the current values.
            let chain_snapshot = self.snapshot_scope();
            let chain_live: Vec<ValueId> =
                self.all_live_tracked().iter().map(|&(v, _, _)| v).collect();
            let chain_descs: Vec<(TyId, Ownership)> = chain_live
                .iter()
                .map(|&v| (self.body.value(v).ty, self.body.value(v).ownership))
                .collect();
            let refs_before = self.tracked_expr_refs();
            let Some(cmp) = test(self, ctor, current_scrutinee) else {
                continue;
            };
            self.end_path_refs(&refs_before);
            // Use the chain-level live set (not the inflated post-test set)
            // so test intermediates are destroyed in each arm rather than
            // forwarded and accumulated.
            let test_live: Vec<ValueId> =
                self.all_live_tracked().iter().map(|&(v, _, _)| v).collect();
            let test_descs: Vec<(TyId, Ownership)> = test_live
                .iter()
                .map(|&v| (self.body.value(v).ty, self.body.value(v).ownership))
                .collect();
            let (hit_block, hit_params) = self.new_block_with_params(&test_descs);
            let (miss_block, miss_params) = self.new_block_with_params(&chain_descs);
            self.emit_branch(
                cmp,
                hit_block,
                test_live.clone(),
                miss_block,
                chain_live.clone(),
            );

            self.switch_to(hit_block);
            self.rebind_scope_values(&test_live, &hit_params);
            // Destroy test intermediates — they're only needed for the branch
            // condition, not the arm body.
            let chain_set: std::collections::HashSet<ValueId> =
                chain_live.iter().copied().collect();
            for (old, new) in test_live.iter().zip(hit_params.iter()) {
                if !chain_set.contains(old) {
                    self.emit_destroy_value(*new);
                }
            }
            let rebound = rebound_value(current_scrutinee, &test_live, &hit_params);
            self.emit_decision_tree_threaded(subtree, rebound, scrutinee_ty, place, arms, exits);

            self.restore_scope(&chain_snapshot);
            self.switch_to(miss_block);
            self.rebind_scope_values(&chain_live, &miss_params);
            current_scrutinee = rebound_value(current_scrutinee, &chain_live, &miss_params);
        }
        match default {
            Some(def_tree) => self.emit_decision_tree_threaded(
                def_tree,
                current_scrutinee,
                scrutinee_ty,
                place,
                arms,
                exits,
            ),
            None => self.emit_panic(failure),
        }
    }

    /// Bool: is the payload of the existential box at `path` a `target`?
    /// Reads through an intra-block view in place mode.
    fn emit_type_test_at(
        &mut self,
        scrutinee: ValueId,
        scrutinee_ty: TyId,
        place: bool,
        path: &[PathElement],
        target: &ResolvedTy,
    ) -> ValueId {
        if !place {
            let (boxed, box_ty) = self.apply_access_path(scrutinee, scrutinee_ty, path);
            return self.emit_payload_is(boxed, box_ty, target);
        }
        let view = self.emit_begin_borrow_addr(scrutinee, scrutinee_ty);
        let (boxed, box_ty) = self.apply_access_path(view, scrutinee_ty, path);
        let hit = self.emit_payload_is(boxed, box_ty, target);
        self.emit_end_borrow(view);
        hit
    }

    /// Emit a `Matchable.matches(other:)` call for string matching.
    ///
    /// Materializes the string literal, then calls the Matchable protocol
    /// witness to compare. Returns a bool-typed ValueId.
    fn emit_string_match_test(
        &mut self,
        scrutinee: ValueId,
        string_ty: TyId,
        literal: &str,
    ) -> ValueId {
        // Materialize the string literal
        let lit_val = match self.emit_string_literal_value(literal, string_ty) {
            Some(value) => value,
            None => self.emit_literal(Immediate::string(literal.to_string())),
        };

        // Call the tagged `Matchable.matches(other:)` requirement via witness
        // dispatch; its key comes from the requirement, not a spelled-out name.
        let requirement = self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::MatchableMatches,
            root: self.ctx.root,
        });
        let Some((proto, method_key)) = requirement.and_then(|r| {
            let proto = self.ctx.is_protocol_method(r)?;
            Some((proto, self.ctx.witness_method_key(r)))
        }) else {
            return self.emit_literal(Immediate::bool(false));
        };
        self.ctx.register_name(proto);

        let bool_ty = self.ctx.module.ty_arena.bool();
        let callee = Callee::Witness {
            protocol: proto,
            method: method_key,
            self_type: string_ty,
            method_type_args: vec![],
        };

        let scrutinee_arg = self.prepare_call_arg(scrutinee, ParamConvention::Borrow);
        let lit_arg = self.prepare_call_arg(lit_val, ParamConvention::Borrow);
        self.emit_call_returning(callee, vec![scrutinee_arg, lit_arg], bool_ty)
    }

    // ================================================================
    // ArrayMatchable — array-pattern length test and element access
    // ================================================================

    /// Resolve the `ArrayMatchable` protocol entity (registering its name),
    /// or `None` if the stdlib doesn't define it.
    fn array_matchable_protocol(&mut self) -> Option<Entity> {
        let proto = self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::ArrayMatchable,
            root: self.ctx.root,
        })?;
        self.ctx.register_name(proto);
        Some(proto)
    }

    /// Emit a call to an `ArrayMatchable` builtin method on `array` (passed
    /// by borrow), with `extra_args` (already correctly typed) following
    /// `self`. The method key is derived from the builtin method entity so it
    /// matches the witness table exactly. `result_ty` is the method's concrete
    /// return type at this call site (the caller substitutes the element type).
    fn emit_array_matchable_call(
        &mut self,
        proto: Entity,
        method_builtin: kestrel_hir::Builtin,
        array: ValueId,
        array_ty: TyId,
        extra_args: Vec<ValueId>,
        result_ty: TyId,
    ) -> ValueId {
        let method = self
            .ctx
            .query
            .query(kestrel_name_res::ResolveBuiltin {
                builtin: method_builtin,
                root: self.ctx.root,
            })
            .map(|e| self.ctx.witness_method_key(e))
            // The protocol resolved (the caller found `ArrayMatchable`), so a
            // missing method tag is a broken stdlib — never guess a name.
            .unwrap_or_else(|| {
                panic!("ICE: `ArrayMatchable` requirement {method_builtin:?} is not tagged")
            });
        let callee = Callee::Witness {
            protocol: proto,
            method,
            self_type: array_ty,
            method_type_args: vec![],
        };
        let mut call_args = vec![self.prepare_call_arg(array, ParamConvention::Borrow)];
        for arg in extra_args {
            call_args.push(self.prepare_call_arg(arg, ParamConvention::Borrow));
        }
        self.emit_call_returning(callee, call_args, result_ty)
    }

    /// Emit `array.matchLength()` — the element count as a stdlib `Int64`.
    /// Used as the discriminant of an array-pattern switch.
    pub fn emit_array_match_length(&mut self, array: ValueId, array_ty: TyId) -> ValueId {
        let Some(proto) = self.array_matchable_protocol() else {
            // No ArrayMatchable in the stdlib — degenerate to zero so the
            // match stays well-formed (only reachable if stdlib is broken).
            return self.emit_literal(Immediate::i64(0));
        };
        let result_ty = self
            .ctx
            .query
            .query(kestrel_name_res::ResolveBuiltin {
                builtin: kestrel_hir::Builtin::ArrayMatchableMatchLength,
                root: self.ctx.root,
            })
            .map(|e| crate::ty::resolve_callable_return_type(self.ctx, e))
            .unwrap_or_else(|| self.ctx.module.ty_arena.i64());
        self.emit_array_matchable_call(
            proto,
            kestrel_hir::Builtin::ArrayMatchableMatchLength,
            array,
            array_ty,
            vec![],
            result_ty,
        )
    }

    /// Is `ty` an `ArrayMatchable` conformer? Element navigation of these goes
    /// through `matchGet`/`matchSlice` (runtime, length-checked) rather than
    /// the aggregate field-extract used for tuples and enum payloads. Driven by
    /// the conformance, so `Array`/`ArraySlice` and any custom conformer are
    /// treated uniformly.
    fn is_array_matchable_ty(&mut self, ty: TyId) -> bool {
        let MirTy::Named { entity, .. } = self.ctx.module.ty_arena.get(ty) else {
            return false;
        };
        let entity = *entity;
        let Some(proto) = self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::ArrayMatchable,
            root: self.ctx.root,
        }) else {
            return false;
        };
        self.ctx
            .query
            .query(kestrel_name_res::conformances::ConformingProtocols {
                entity,
                root: self.ctx.root,
            })
            .contains(&proto)
    }

    /// Element type of an `ArrayMatchable` conformer — its `Element` associated
    /// type, resolved from the conformance and substituted with the
    /// conformer's type args. For a generic conformer (`Array[Int64]`) the
    /// binding `type Element = T` substitutes `T → Int64`; for a non-generic
    /// one (`Trio` with `type Element = Int64`) the binding is concrete.
    fn array_element_ty(&mut self, array_ty: TyId) -> TyId {
        self.array_assoc_ty(array_ty, kestrel_hir::Builtin::ArrayMatchableElement)
    }

    /// An `ArrayMatchable` associated type (`Element` or `Rest`) of the
    /// conformer `array_ty`, substituted with its type args.
    fn array_assoc_ty(&mut self, array_ty: TyId, assoc: kestrel_hir::Builtin) -> TyId {
        let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(array_ty).clone()
        else {
            return array_ty;
        };
        let Some((binding, owner)) = self.resolve_array_assoc_binding(entity, assoc) else {
            // Binding lookup failed (broken stdlib / missing protocol) — fall
            // back to the first type arg so generic conformers still work.
            return type_args.first().copied().unwrap_or(array_ty);
        };
        if type_args.is_empty() {
            return binding;
        }
        // Substitute the conformer's type args into the binding. The binding's
        // `T` may resolve to EITHER the target type's own param (the common
        // case, `type Element = T` in `extend Bag[T]` reads as the struct's
        // param) OR the extension's binder — both align positionally with the
        // scrutinee's type args, so map both entities' params to `type_args`.
        let mut subst = kestrel_mir::SubstMap::new();
        for params_owner in [entity, owner] {
            if let Some(tp) = self
                .ctx
                .world
                .get::<kestrel_ast_builder::TypeParams>(params_owner)
            {
                for (&param, &arg) in tp.0.iter().zip(type_args.iter()) {
                    subst.type_params.insert(param, arg);
                }
            }
        }
        kestrel_mir::substitute(&mut self.ctx.module.ty_arena, binding, &subst)
    }

    /// Find the `type <assoc> = ...` binding (`Element` or `Rest`) for an `ArrayMatchable` conformer,
    /// returning the (unsubstituted) binding type and the entity that OWNS it
    /// (the type body, or the conforming extension) — the owner provides the
    /// type params for substitution.
    fn resolve_array_assoc_binding(
        &mut self,
        type_entity: Entity,
        assoc: kestrel_hir::Builtin,
    ) -> Option<(TyId, Entity)> {
        let assoc = self.array_matchable_assoc(assoc)?;
        let (alias, owner) = self
            .ctx
            .query
            .query(kestrel_name_res::AssociatedTypeBinding {
                type_entity,
                assoc,
                conformance_source: None,
                root: self.ctx.root,
            })?;
        let ty = crate::ty::resolve_type_annotation(self.ctx, alias);
        Some((ty, owner))
    }

    /// An `ArrayMatchable` associated-type requirement, by its `@builtin` tag
    /// (`ArrayMatchableElement` / `ArrayMatchableRest`).
    fn array_matchable_assoc(&mut self, assoc: kestrel_hir::Builtin) -> Option<Entity> {
        self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: assoc,
            root: self.ctx.root,
        })
    }

    /// The stdlib `Int64` type — the index/length type of `ArrayMatchable`,
    /// taken from `matchLength`'s concrete return type.
    fn array_match_int64_ty(&mut self) -> TyId {
        self.ctx
            .query
            .query(kestrel_name_res::ResolveBuiltin {
                builtin: kestrel_hir::Builtin::ArrayMatchableMatchLength,
                root: self.ctx.root,
            })
            .map(|e| crate::ty::resolve_callable_return_type(self.ctx, e))
            .unwrap_or_else(|| self.ctx.module.ty_arena.i64())
    }

    /// Wrap a raw `lang.i64` value into a stdlib `Int64` via its integer-literal
    /// init (the `matchGet`/`matchSlice` bounds are `Int64`-typed).
    fn emit_int64_wrap(&mut self, raw: ValueId, int64_ty: TyId) -> ValueId {
        self.emit_integer_literal_value(raw, int64_ty)
            .unwrap_or(raw)
    }

    /// Emit `array.matchGet(index)` where `raw_index` is a raw `lang.i64`.
    /// The compiler guarantees `0 <= index < matchLength()`, so the conformer
    /// skips bounds checks. Returns the (owned) element.
    fn emit_array_match_get(
        &mut self,
        array: ValueId,
        array_ty: TyId,
        raw_index: ValueId,
    ) -> ValueId {
        let Some(proto) = self.array_matchable_protocol() else {
            return raw_index;
        };
        let int64_ty = self.array_match_int64_ty();
        let index = self.emit_int64_wrap(raw_index, int64_ty);
        let elem_ty = self.array_element_ty(array_ty);
        self.emit_array_matchable_call(
            proto,
            kestrel_hir::Builtin::ArrayMatchableMatchGet,
            array,
            array_ty,
            vec![index],
            elem_ty,
        )
    }

    /// Raw `lang.i64` index of a suffix element `offset` positions from the
    /// end: `matchLength() - offset` (offset is 1-based, 1 = last).
    fn emit_array_index_from_end(
        &mut self,
        array: ValueId,
        array_ty: TyId,
        offset: usize,
    ) -> ValueId {
        let int64_ty = self.array_match_int64_ty();
        let len = self.emit_array_match_length(array, array_ty);
        let (raw_field, raw_ty) = self.resolve_struct_field(int64_ty, "raw");
        let raw_len = self.emit_struct_extract(len, raw_field, raw_ty);
        let off_lit = self.emit_literal(Immediate::i64(offset as i128));
        self.emit_op2(
            Op::Sub(IntBits::I64, Signedness::Signed),
            raw_len,
            off_lit,
            raw_ty,
        )
    }

    /// Emit `array.matchSlice(prefix, matchLength() - suffix)` — the rest
    /// slice bound by `..rest`. Returns the conformer's `Rest` type. The compiler
    /// guarantees `0 <= from <= to <= matchLength()`.
    fn emit_array_match_slice(
        &mut self,
        array: ValueId,
        array_ty: TyId,
        prefix_len: usize,
        suffix_len: usize,
    ) -> ValueId {
        let Some(proto) = self.array_matchable_protocol() else {
            return array;
        };
        let int64_ty = self.array_match_int64_ty();
        let from_raw = self.emit_literal(Immediate::i64(prefix_len as i128));
        let from = self.emit_int64_wrap(from_raw, int64_ty);
        // `to = matchLength() - suffix_len` (the slice ends before the fixed
        // suffix elements; `suffix_len == 0` gives the whole tail).
        let to_raw = self.emit_array_index_from_end(array, array_ty, suffix_len);
        let to = self.emit_int64_wrap(to_raw, int64_ty);
        let result_ty = self.array_assoc_ty(array_ty, kestrel_hir::Builtin::ArrayMatchableRest);
        self.emit_array_matchable_call(
            proto,
            kestrel_hir::Builtin::ArrayMatchableMatchSlice,
            array,
            array_ty,
            vec![from, to],
            result_ty,
        )
    }

    /// Emit an `EnumPayload` instruction to extract a field from an enum
    /// variant's payload.
    pub fn emit_enum_payload(
        &mut self,
        operand: ValueId,
        variant: VariantIdx,
        field: FieldIdx,
        result_ty: TyId,
    ) -> ValueId {
        if let Some(case) = self.indirect_case(self.body.value(operand).ty, variant) {
            return self.emit_indirect_payload(operand, variant, field, result_ty, &case);
        }
        // Stage 2b ref slot: extraction LOADS the stored address — the
        // result IS the ref (@guaranteed pointee, rooted at the aggregate's
        // root, borrowing nothing: the loaded pointer doesn't depend on the
        // aggregate staying alive). Never copy through the slot — that
        // would duplicate the POINTEE.
        if let MirTy::Ref { pointee, .. } = self.ctx.module.ty_arena.get(result_ty) {
            let pointee = *pointee;
            return self.extract_ref_slot(operand, pointee, |s, result, view| {
                s.push_inst(kestrel_mir::inst::InstKind::EnumPayload {
                    result,
                    operand: view,
                    variant,
                    field,
                });
            });
        }
        if self.body.value(operand).ownership == Ownership::Guaranteed {
            let result = self.alloc_guaranteed(result_ty, operand);
            self.push_inst(kestrel_mir::inst::InstKind::EnumPayload {
                result,
                operand,
                variant,
                field,
            });
            result
        } else {
            // Borrow → extract (@guaranteed) → copy (@owned). Operand stays alive.
            let borrow = self.emit_begin_borrow(operand);
            let field_ref = self.alloc_guaranteed(result_ty, borrow);
            self.push_inst(kestrel_mir::inst::InstKind::EnumPayload {
                result: field_ref,
                operand: borrow,
                variant,
                field,
            });
            let result = self.emit_copy_value(field_ref);
            self.emit_end_borrow(borrow);
            result
        }
    }

    /// `emit_enum_payload` for a boxed `indirect` case: view the box, read
    /// the payload in place through it, then pick the declared `field`. An
    /// @owned operand gets a copy, as for an inline payload.
    fn emit_indirect_payload(
        &mut self,
        operand: ValueId,
        variant: VariantIdx,
        field: FieldIdx,
        result_ty: TyId,
        case: &super::indirect::IndirectCase,
    ) -> ValueId {
        let owned = self.body.value(operand).ownership != Ownership::Guaranteed;
        let base = if owned {
            self.emit_begin_borrow(operand)
        } else {
            operand
        };
        let box_view = self.alloc_guaranteed(case.box_ty, base);
        self.push_inst(kestrel_mir::inst::InstKind::EnumPayload {
            result: box_view,
            operand: base,
            variant,
            field: FieldIdx::new(0),
        });
        let payload = self.emit_indirect_view(box_view, case);
        let view = if case.is_tuple {
            self.emit_tuple_extract(payload, field.index() as u32, result_ty)
        } else {
            payload
        };
        if !owned {
            return view;
        }
        let result = self.emit_copy_value(view);
        self.emit_end_borrow(payload);
        self.emit_end_borrow(base);
        result
    }

    // ================================================================
    // Type resolution helpers for access paths
    // ================================================================

    /// Get the Named entity from a MIR type.
    fn ty_entity(&self, ty: TyId) -> Option<Entity> {
        match self.ctx.module.ty_arena.get(ty) {
            MirTy::Named { entity, .. } => Some(*entity),
            _ => None,
        }
    }

    /// Resolve a struct field name to its index and type.
    ///
    /// Looks up the struct definition and finds the field by name.
    /// Applies type substitution if the struct is generic and the
    /// current type has concrete type arguments.
    fn resolve_struct_field(&mut self, struct_ty: TyId, field_name: &str) -> (FieldIdx, TyId) {
        let (entity, type_args) = match self.ctx.module.ty_arena.get(struct_ty) {
            MirTy::Named {
                entity, type_args, ..
            } => (Some(*entity), type_args.clone()),
            _ => (None, vec![]),
        };

        if let Some(entity) = entity
            && let Some(sdef) = self.ctx.module.structs.get(&entity)
            && let Some(idx) = sdef.fields.iter().position(|f| f.name == field_name)
        {
            let mut field_ty = sdef.fields[idx].ty;

            // Substitute generic type params if needed
            if !type_args.is_empty() {
                let mut subst = kestrel_mir::SubstMap::new();
                for (tp, &arg) in sdef.type_params.iter().zip(type_args.iter()) {
                    subst.type_params.insert(tp.entity, arg);
                }
                field_ty = kestrel_mir::substitute(&mut self.ctx.module.ty_arena, field_ty, &subst);
            }

            return (FieldIdx::new(idx), field_ty);
        }

        // Fallback: unresolved field — use index 0 and the error type.
        // This can happen with generic types before monomorphization.
        (FieldIdx::new(0), self.ctx.module.ty_arena.error())
    }

    /// Resolve a tuple element index to its type.
    /// The type of positional component `index` of a tuple or struct (a
    /// struct pattern's decision-tree children are positional).
    fn index_component_ty(&mut self, ty: TyId, index: usize) -> TyId {
        if matches!(self.aggregate_kind(ty), AggKind::Struct) {
            return self.struct_field_tys(ty).get(index).copied().unwrap_or(ty);
        }
        self.resolve_tuple_element(ty, index)
    }

    fn resolve_tuple_element(&self, tuple_ty: TyId, index: usize) -> TyId {
        match self.ctx.module.ty_arena.get(tuple_ty) {
            MirTy::Tuple(elements) => elements.get(index).copied().unwrap_or(tuple_ty),
            _ => tuple_ty,
        }
    }

    /// Resolve an enum variant payload field to its LOGICAL index and type
    /// (a boxed `indirect` case answers its declared fields).
    ///
    /// Finds the enum definition, looks up the variant by index, and
    /// resolves the field within that variant's payload. Applies type
    /// substitution for generic enums.
    fn resolve_enum_payload_field(
        &mut self,
        enum_ty: TyId,
        variant_idx: VariantIdx,
        field_name: &str,
    ) -> (FieldIdx, TyId) {
        let (entity, type_args) = match self.ctx.module.ty_arena.get(enum_ty) {
            MirTy::Named {
                entity, type_args, ..
            } => (Some(*entity), type_args.clone()),
            _ => (None, vec![]),
        };

        if let Some(entity) = entity
            && let Some(edef) = self.ctx.module.enums.get(&entity)
            && let Some(idx) = edef
                .logical_fields(variant_idx.index())
                .iter()
                .position(|f| f.name == field_name)
        {
            let mut field_ty = edef.logical_fields(variant_idx.index())[idx].ty;

            // Substitute generic type params if needed
            if !type_args.is_empty() {
                let mut subst = kestrel_mir::SubstMap::new();
                for (tp, &arg) in edef.type_params.iter().zip(type_args.iter()) {
                    subst.type_params.insert(tp.entity, arg);
                }
                field_ty = kestrel_mir::substitute(&mut self.ctx.module.ty_arena, field_ty, &subst);
            }

            return (FieldIdx::new(idx), field_ty);
        }

        // Fallback: unresolved payload field
        (FieldIdx::new(0), self.ctx.module.ty_arena.error())
    }

    /// Like `resolve_enum_payload_field` but by positional index.
    fn resolve_enum_payload_field_by_index(
        &mut self,
        enum_ty: TyId,
        variant_idx: VariantIdx,
        field_idx: FieldIdx,
    ) -> TyId {
        let (entity, type_args) = match self.ctx.module.ty_arena.get(enum_ty) {
            MirTy::Named {
                entity, type_args, ..
            } => (Some(*entity), type_args.clone()),
            _ => (None, vec![]),
        };

        if let Some(entity) = entity
            && let Some(edef) = self.ctx.module.enums.get(&entity)
            && let Some(field) = edef
                .logical_fields(variant_idx.index())
                .get(field_idx.index())
        {
            let mut field_ty = field.ty;
            if !type_args.is_empty() {
                let mut subst = kestrel_mir::SubstMap::new();
                for (tp, &arg) in edef.type_params.iter().zip(type_args.iter()) {
                    subst.type_params.insert(tp.entity, arg);
                }
                field_ty = kestrel_mir::substitute(&mut self.ctx.module.ty_arena, field_ty, &subst);
            }
            return field_ty;
        }

        self.ctx.module.ty_arena.error()
    }
}

/// Map a decision-tree Constructor to an OSSA SwitchCase.
/// `domain` is the switched integer type's width and signedness (`None` for
/// a non-integer switch): bounds become its raw bits, compared accordingly.
fn constructor_to_switch_case(
    bctx: &mut OssaBodyCtx,
    ctor: &Constructor,
    domain: Option<IntDomain>,
) -> SwitchCase {
    let signed = domain.is_none_or(|d| d.signed);
    match ctor {
        Constructor::True => SwitchCase::Bool(true),
        Constructor::False => SwitchCase::Bool(false),
        Constructor::Variant { entity, .. } => {
            bctx.ctx.register_name(*entity);
            let case_name = bctx
                .ctx
                .world
                .get::<kestrel_ast_builder::Name>(*entity)
                .map(|n| n.0.clone())
                .unwrap_or_else(|| panic!("ICE: enum case {:?} has no Name", entity));
            let enum_entity = bctx
                .ctx
                .world
                .parent_of(*entity)
                .unwrap_or_else(|| panic!("ICE: enum case {:?} has no parent", entity));
            let idx = bctx
                .ctx
                .resolve_variant_idx(enum_entity, &case_name)
                .unwrap_or_else(|| {
                    panic!(
                        "ICE: variant '{}' not found in enum {:?}",
                        case_name, enum_entity
                    )
                });
            SwitchCase::Variant(idx)
        },
        // Values are within the type's domain (E121 rejects the rest), so
        // the `as i64` keeps exactly the type's raw bits.
        Constructor::IntLiteral(v) => SwitchCase::IntLiteral(*v as i64),
        // Keep open ends as `None` — they must be left untested rather than
        // filled with a sentinel that truncates under the switch discriminant
        // width (#186).
        Constructor::IntRange { start, end } => SwitchCase::IntRange {
            start: start.map(|v| v as i64),
            end: end.map(|v| v as i64),
            signed,
        },
        Constructor::CharLiteral(c) => SwitchCase::CharLiteral(*c as u32),
        Constructor::CharRange { start, end } => SwitchCase::CharRange {
            start: start.map(|c| c as u32),
            end: end.map(|c| c as u32),
        },
        // An array pattern dispatches on `matchLength()` (the switch
        // discriminant is the length, see `array_length_discriminant`). A
        // fixed-length pattern (`[a, b]`) needs an EXACT length; a
        // rest-bearing one (`[a, ..]`) matches any length `>= prefix+suffix`.
        // Source-ordered arms + the codegen's first-match chain make an exact
        // case correctly shadow an overlapping `>=` case (e.g. `[a]` before
        // `[a, ..]`).
        Constructor::Array {
            prefix_len,
            suffix_len,
            has_rest,
        } => {
            let min = (prefix_len + suffix_len) as i64;
            if *has_rest {
                SwitchCase::IntRange {
                    start: Some(min),
                    end: None,
                    signed: true,
                }
            } else {
                SwitchCase::IntLiteral(min)
            }
        },
        Constructor::Wildcard
        | Constructor::Tuple { .. }
        | Constructor::Struct { .. }
        | Constructor::Unit
        | Constructor::NonExhaustive
        | Constructor::Missing
        | Constructor::StringLiteral(_)
        | Constructor::TypeTest(_) => SwitchCase::Wildcard,
    }
}

/// The shared shape of a sequential test chain (`emit_test_chain`).
struct TestChain<'a> {
    cases: &'a [(Constructor, DecisionTree)],
    default: Option<&'a DecisionTree>,
    scrutinee: ValueId,
    scrutinee_ty: TyId,
    place: bool,
    /// Panic message when no case matches and there is no default.
    failure: &'static str,
}
