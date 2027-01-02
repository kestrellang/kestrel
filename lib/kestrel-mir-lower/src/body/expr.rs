//! Expression lowering — HirExpr dispatch → ValueId.
//!
//! Every arm returns a `ValueId`. Key OSSA properties:
//! - No `Operand` / `Place` / `Rvalue` — everything is a `ValueId`.
//! - `emit_literal` instead of `lower_literal` (returns `ValueId` directly).
//! - `emit_struct_extract` / `emit_tuple_extract` instead of place projections.
//! - Calls use `Callee` + `Vec<CallArg>` instead of `Vec<(Operand, ArgMode)>`.
//!
//! Sub-modules handle the heavy lifting:
//! - `call` — call/method/protocol dispatch
//! - `control` — if/loop/break/continue/match
//! - `literal` — array/dict/string literal lowering
//! - `closure` — closure capture and thunk generation

use kestrel_ast_builder::{Callable, NodeKind, Settable};
use kestrel_hecs::Entity;
use kestrel_hir::body::{HirCallArg, HirExpr, HirExprId};
use kestrel_mir::TyId;
use kestrel_mir::callee::Callee;
use kestrel_mir::inst::CallArg;
use kestrel_mir::item::witness::WitnessMethodKey;
use kestrel_mir::op::Op;
use kestrel_mir::{FieldIdx, Immediate, MirTy, ParamConvention, ValueId};

use super::place::{Access, FieldViews, Place, PlaceRepr};
use super::{OssaBodyCtx, expr_span};
use crate::ty::lower_resolved_ty;
use kestrel_type_infer::result::IndirectionPeel;

impl OssaBodyCtx<'_, '_> {
    /// Lower an HIR expression to a ValueId, applying promotion if needed.
    pub fn lower_expr(&mut self, expr_id: HirExprId) -> ValueId {
        let value = self.lower_expr_no_promote(expr_id);
        let value = self.apply_optional_ref_decay(expr_id, value);
        let value = self.apply_kind_coercion(expr_id, value);
        self.apply_promotion(expr_id, value)
    }

    /// Is the promotion at `expr_id` a `DecaysFrom.decaying(from:)`
    /// conversion (a view converted to its owned type)?
    fn is_decays_from(&self, method: Entity) -> bool {
        self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: kestrel_hir::Builtin::DecaysFromMethod,
            root: self.ctx.root,
        }) == Some(method)
    }

    /// Lower `expr_id` while `held` values, lowered earlier, stay in use
    /// after it. An expression that branches (`if`, `match`, `try`) threads
    /// every scope-tracked value through block params and renames it in the
    /// scope, so a `ValueId` kept in a Rust local across it names the
    /// pre-branch value, which the branch consumed. Each held value is
    /// renamed to what its scope entry holds afterwards; entries keep their
    /// positions across a branch, so the lookup is positional.
    /// (`s.b(0) = if c { … } else { 0 }`: the index `0` is lowered before
    /// the right-hand side and passed to the setter after it.)
    pub(super) fn lower_expr_holding(
        &mut self,
        expr_id: HirExprId,
        held: &mut [ValueId],
    ) -> ValueId {
        let owned_at = |stack: &[super::ScopeFrame], v: ValueId| {
            stack.iter().enumerate().find_map(|(si, scope)| {
                scope
                    .entries
                    .iter()
                    .position(|e| matches!(e, super::ScopeEntry::Owned(x) if *x == v))
                    .map(|ei| (si, ei))
            })
        };
        let positions: Vec<_> = held
            .iter()
            .map(|&v| owned_at(&self.scope_stack, v))
            .collect();
        let value = self.lower_expr(expr_id);
        for (v, pos) in held.iter_mut().zip(positions) {
            let Some((si, ei)) = pos else { continue };
            if let Some(super::ScopeEntry::Owned(current)) =
                self.scope_stack.get(si).and_then(|s| s.entries.get(ei))
            {
                *v = *current;
            }
        }
        value
    }

    /// Lower an expression in return/tail position. A bare `var` local there is
    /// a guaranteed last use, so MOVE it (`load [take]`) rather than the
    /// clone-then-scope-drop `lower_expr` would emit for a Copyable var read.
    ///
    /// The clone+drop pair is wasteful in general, but actively wrong inside a
    /// `.clone()` method: the `CopyValue→clone` expansion is suppressed there
    /// (expanding a copy of `T` would recurse `T.clone → copy T → T.clone`), so
    /// the returned COW value stays a bitwise alias with no refcount bump while
    /// the scope-exit drop still releases — e.g. `Deque.clone`'s `return d`
    /// netted zero on the shared `RcBox`, so dropping the "clone" over-released
    /// the storage. Moving the local balances the books (no copy, no drop).
    pub fn lower_expr_for_return(&mut self, expr_id: HirExprId) -> ValueId {
        if let Some(v) = self.try_move_var_local(expr_id) {
            return v;
        }
        // The arms of an `if`/`match`/block in return position are return
        // positions too (`if c { o } else { … }` moves `o`). The flag is
        // one-shot: the construct takes it on entry, and it is cleared here
        // in case the expression lowered through some other path.
        self.return_tail = matches!(
            self.hir.exprs[expr_id],
            HirExpr::If { .. } | HirExpr::Match { .. } | HirExpr::Block { .. }
        ) && !self.has_representation_change(expr_id);
        let value = self.lower_expr(expr_id);
        self.return_tail = false;
        // A field moved out of an owned local (`self.inner` in a consuming
        // method, `p.a` of a let) is a planned partial move: `lower_expr`
        // takes it out of the slot (see `partial_move.rs`).
        value
    }

    /// Move a bare owned `var` local out of its slot (`load [take]`) when the
    /// caller knows this read is its last use. `None` when `expr_id` isn't
    /// such a local, so the caller falls back to `lower_expr`'s copy.
    pub(super) fn try_move_var_local(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        if self.has_representation_change(expr_id) {
            return None;
        }
        let HirExpr::Local(hir_local, _) = self.hir.exprs[expr_id] else {
            return None;
        };
        if !self.is_var_local(&hir_local) {
            return None;
        }
        let ty = self.resolve_local_type(hir_local);
        let addr = self.map_local(hir_local);
        // Only a *true owned* `var` local may be moved: its binding value is
        // the @owned StackAlloc address it solely owns. A MutBorrow param
        // (`mutating self`/args) is also bound as `Var`, but its binding
        // value is @guaranteed — it aliases the caller's storage, so moving
        // out of it (`return self` in a mutating method) would strand the
        // caller. Leave those to the cloning path.
        if !self.owns_var_slot(hir_local, addr)
            || self.ownership_for(ty) != kestrel_mir::value::Ownership::Owned
            || self.var_init(hir_local) == Some(super::VarInit::DefUninit)
            || !self.var_movable_here(hir_local)
        {
            return None;
        }
        let v = self.emit_take(addr, ty);
        self.record_var_whole(hir_local, super::VarInit::DefUninit);
        // Apply any recorded value promotion (e.g. `T` → `Result[T,E]`
        // / `Optional[T]` Ok/Some-wrapping at a throws/Optional return).
        // The non-var path delegates to `lower_expr`, which promotes;
        // this fast path must do the same or a bare `var result` tail
        // returns the unwrapped scalar where a `Result` is expected,
        // mis-codegening into a pointer deref (segfault).
        Some(self.apply_promotion(expr_id, v))
    }

    /// Apply a recorded `FromValue.from(value)` promotion if type-infer
    /// stored one for this expression.
    fn apply_promotion(&mut self, expr_id: HirExprId, value: ValueId) -> ValueId {
        let Some(typed) = self.typed.as_ref() else {
            return value;
        };
        // An existential conversion at this check leaf. An existential
        // target isn't `FromValue`, but an Optional of one is: the value is
        // converted to the payload first, then promoted (`(any P)? = w`).
        let conversion = typed.existential_conversions.get(&expr_id).cloned();
        let promotion = typed.promotions.get(&expr_id).cloned();
        let value = match conversion {
            Some(conv) => self.apply_existential_conversion(&conv, value),
            None => value,
        };
        let Some(promotion) = promotion else {
            return value;
        };
        // The `FromValue.from` requirement, dispatched through the target's
        // `FromValue[Source]` witness (protocol arg first) — mono picks the
        // conformance, never a by-name `from` search.
        let requirement = promotion.method;
        let target_ty = lower_resolved_ty(self.ctx, &promotion.target);
        let Some(protocol) = self.ctx.world.parent_of(requirement) else {
            return value;
        };
        self.ctx.register_name(protocol);
        let decays = self.is_decays_from(requirement);
        // A `DecaysFrom` source is an unsized view, held by reference: the
        // protocol arg is the view type, not the ref.
        let source_ty = self.body.value(value).ty;
        let source_ty = if decays {
            self.ctx.module.ty_arena.peel_ref(source_ty)
        } else {
            source_ty
        };
        kestrel_debug::ktrace!(
            "decays-from",
            "promotion at {expr_id:?}: decays={decays} source {:?} target {:?}",
            self.ctx.module.ty_arena.get(source_ty),
            self.ctx.module.ty_arena.get(target_ty)
        );
        let callee = Callee::Witness {
            protocol,
            method: self.ctx.witness_method_key(requirement),
            self_type: target_ty,
            method_type_args: vec![source_ty],
        };
        // `FromValue.from(value: T)` takes its argument **by value** — its body
        // moves `value` into `.Ok(value)` / `.Some(value)`. Passing a borrow
        // strands the payload: an @owned aggregate would be wrapped from a
        // borrow and then dropped by the caller, yielding an empty/dangling
        // result (a heap `Array`/`String` var tail promoted at a `throws`/
        // optional return). Scalars masked it via a bitwise register copy.
        // Consume the value so ownership transfers into the wrapped enum.
        // `DecaysFrom.decaying(from: &View)` borrows the view it copies.
        let convention = if decays {
            ParamConvention::Borrow
        } else {
            ParamConvention::Consuming
        };
        let arg = self.prepare_call_arg(value, convention);
        self.emit_call_returning(callee, vec![arg], target_ty)
    }

    /// Copy a decaying `Optional[&T]` value out (`optional_ref_decays`).
    fn apply_optional_ref_decay(&mut self, expr_id: HirExprId, value: ValueId) -> ValueId {
        if !self.decays_optional_ref(expr_id) {
            return value;
        }
        let lent = self.resolve_expr_type(expr_id);
        let decayed = self.decayed_optional_ty(lent);
        self.emit_optional_ref_decay(value, decayed)
    }

    /// Does this expression's value change at its use — a representation
    /// change (below) or a `FromValue` promotion (`v` passed where `T?` is
    /// expected)? The place-oriented argument/borrow fast paths must defer to
    /// `lower_expr` for these, or they hand the callee the unwrapped source
    /// (a `String` local borrowed as a `String?` param read as `.None`).
    pub(crate) fn has_value_conversion(&self, expr_id: HirExprId) -> bool {
        self.has_representation_change(expr_id)
            || self
                .typed
                .as_ref()
                .is_some_and(|typed| typed.promotions.contains_key(&expr_id))
    }

    /// The conversions besides promotion: an optional-ref decay, a cross-kind
    /// closure coercion, or an existential conversion. Move paths that apply
    /// the promotion themselves after moving (`try_move_var_local`, return
    /// tails) check only these.
    pub(crate) fn has_representation_change(&self, expr_id: HirExprId) -> bool {
        self.decays_optional_ref(expr_id)
            || self.has_kind_coercion(expr_id)
            || self
                .typed
                .as_ref()
                .is_some_and(|typed| typed.existential_conversions.contains_key(&expr_id))
    }

    pub(crate) fn has_kind_coercion(&self, expr_id: HirExprId) -> bool {
        self.typed
            .as_ref()
            .is_some_and(|typed| typed.kind_coercions.contains_key(&expr_id))
    }

    /// Replay the solver's accepted cross-kind conversion at the single value
    /// boundary shared by every ordinary expression context.
    fn apply_kind_coercion(&mut self, expr_id: HirExprId, value: ValueId) -> ValueId {
        let Some((from, to)) = self
            .typed
            .as_ref()
            .and_then(|typed| typed.kind_coercions.get(&expr_id))
            .copied()
        else {
            return value;
        };
        let from = crate::ty::to_mir_fn_kind(from);
        let to = crate::ty::to_mir_fn_kind(to);
        let (actual, params, ret) = match self.ctx.module.ty_arena.get(self.body.value(value).ty) {
            MirTy::FuncThick { kind, params, ret } => (*kind, params.clone(), *ret),
            _ => return value,
        };

        // Bare function values adopt their destination kind during inference,
        // so `lower_def` has already emitted the correctly widened ApplyPartial.
        if actual == to {
            return value;
        }
        debug_assert_eq!(
            actual, from,
            "recorded closure-kind source drifted before MIR"
        );

        // A view relabel reads its operand, which stays the backing owner.
        let result_ty = self.ctx.intern(MirTy::FuncThick {
            kind: to,
            params,
            ret,
        });
        let result = self.alloc_value(result_ty, kestrel_mir::value::Ownership::Owned);
        let root = self.body.value(value).root;
        self.stamp_root(result, root);
        self.push_inst(kestrel_mir::inst::InstKind::CoerceFnKind {
            result,
            operand: value,
            from,
            to,
        });
        self.track_owned(result);
        result
    }

    fn lower_expr_no_promote(&mut self, expr_id: HirExprId) -> ValueId {
        let expr = self.hir.exprs[expr_id].clone();
        let span = expr_span(&self.hir, expr_id);
        let prev_span = self.current_span.replace(span);
        let result = self.lower_expr_inner(expr_id, &expr);
        self.current_span = prev_span;
        result
    }

    fn lower_expr_inner(&mut self, expr_id: HirExprId, expr: &HirExpr) -> ValueId {
        // A planned partial move (`let x = p.a`, `take(p.a)`): take the field
        // out of the slot instead of borrowing it.
        if self.partial.exprs.contains(&expr_id)
            && let Some(v) = self.lower_partial_move(expr_id)
        {
            return v;
        }
        match expr {
            HirExpr::Literal { value, .. } => self.lower_literal(expr_id, value),

            // Normally intercepted by the let-statement path (the only legal
            // position); kept routable for error-recovery shapes.
            HirExpr::Borrow {
                inner, mutating, ..
            } => self.lower_borrow_init(*inner, *mutating),

            HirExpr::TakePayload { expr, .. } => self.lower_take_payload(expr_id, *expr),

            HirExpr::Local(hir_local, _) => {
                if self.is_var_local(hir_local) {
                    let raw_addr = self.map_local(*hir_local);
                    let ty = self.resolve_local_type(*hir_local);
                    let ownership = self.ownership_for(ty);
                    // Whole-slot read of a `mutating self` (@guaranteed inout
                    // pointer): normalize to `Pointer[T]` so Take/Load operate on
                    // the address, not load-through it. Identity for a normal
                    // @owned var slot. (Reads through `ownership != Owned` below
                    // pass the *type* ownership, not the addr's, so a @guaranteed
                    // self with a non-Owned ty would still want the address —
                    // hence the normalization happens on `addr` for both arms.)
                    let addr = self.whole_slot_addr(raw_addr);
                    if ownership != kestrel_mir::value::Ownership::Owned {
                        return self.emit_load(addr, ty);
                    }
                    // A non-Copyable var read that reaches this value-producing
                    // (consuming) path can't be copied — move it out (Swift
                    // `load [take]`) and mark the slot uninitialized. Borrowing
                    // uses never reach here (they route through
                    // lower_expr_for_borrow / prepare_call_arg_for_expr). Copyable
                    // vars still snapshot via copy_addr.
                    //
                    // Mono-dependent copy types (a conditionally-Copyable
                    // container over a bare type param — `Optional[T]`/`Result`,
                    // self in their `take`/`replace` bodies) are ALSO moved here:
                    // pre-mono their copy behavior is unknown, and a `copy_value`
                    // (clone) is unsound when the param resolves non-Copyable (it
                    // bitwise-aliases storage the subsequent `self = .None`
                    // StoreAssign then drops — `Optional.take()` returned freed
                    // bits). Moving + init-tracking is correct for the reassign
                    // shape; mirrors the same guard in pattern.rs. (#141 cluster.)
                    //
                    // ...but ONLY when this is the local's only read. Taking is
                    // valid for a LAST use; the mono-dependent arm can't tell
                    // which read is last, so it used to take on every one and a
                    // second read hit a vacated slot (`generic_local_read_twice`,
                    // and — before 3662a94e — stdlib `Slice.first(where:)`).
                    // `is_single_use` is the conservative approximation of "last
                    // use": one textual read in the whole HIR arena, so branches
                    // and loops can't make it repeat. A multi-read local copies
                    // instead, which is what the language says a Copyable-by-
                    // default `T` does. If such a `T` is instantiated with a
                    // non-Copyable argument that copy degrades to an alias — but
                    // that already violates invariant 1 and is what
                    // `KESTREL_DEBUG=instantiation` reports. The #141
                    // take/replace shapes read `self` exactly once, so they keep
                    // taking.
                    if self.is_non_copyable(ty)
                        || (self.copy_behavior_is_mono_dependent(ty)
                            && self.is_single_use(*hir_local)
                            && self.owns_var_slot(*hir_local, raw_addr))
                    {
                        debug_assert!(
                            self.var_init(*hir_local) != Some(super::VarInit::DefUninit),
                            "consuming read of an already-moved var — frontend should reject use-after-move (func {:?} {:?}, local {:?})",
                            self.ctx
                                .module
                                .functions
                                .get(&self.func_entity)
                                .map(|f| f.name.clone()),
                            self.func_entity,
                            hir_local
                        );
                        let v = self.emit_take(addr, ty);
                        self.record_var_whole(*hir_local, super::VarInit::DefUninit);
                        v
                    } else {
                        self.emit_copy_addr(addr, ty)
                    }
                } else {
                    let val = self.map_local(*hir_local);
                    // Ref bindings: count the read (drives the terminator
                    // policy — remaining uses at a merge = binding E497).
                    self.note_binding_read(*hir_local, expr_id);
                    self.emit_value_use(val)
                }
            },

            HirExpr::Tuple { elements, .. } => {
                let ty = self.resolve_expr_type(expr_id);
                let slot_tys = self.tuple_elem_tys(ty);
                let elems: Vec<ValueId> = elements
                    .iter()
                    .enumerate()
                    .map(|(i, &e)| {
                        let v = self.lower_expr(e);
                        // Stage 1.5: a ref element decays to an owned copy
                        // (the tuple owns its elements) — EXCEPT a stage-2b
                        // ref SLOT, which takes the ref itself
                        // (`emit_tuple`'s packaging owns the bookkeeping).
                        if self.slot_is_ref(&slot_tys, i) {
                            v
                        } else {
                            self.decay_if_ref(v)
                        }
                    })
                    .collect();
                self.emit_tuple(ty, elems)
            },

            HirExpr::Field { base, name, .. } => {
                // A captured projected place (e.g. `self.cap`) reads through
                // the env instead of projecting from a non-captured receiver.
                if let Some(v) = self.lower_captured_place_read(expr_id) {
                    return v;
                }
                self.lower_field_access(expr_id, *base, name.as_str_or_empty())
            },

            HirExpr::TupleIndex { base, index, .. } => {
                if let Some(v) = self.lower_captured_place_read(expr_id) {
                    return v;
                }
                if let Some(v) = self.read_stored_projection(expr_id) {
                    return v;
                }
                let base_val = self.lower_expr_for_borrow(*base);
                // Stage 2b ref slot: extract with the SLOT type (the expr
                // type is the peeled pointee) so the ref arm loads the
                // stored address instead of reading pointer bits as the
                // pointee.
                let base_ty = self.resolve_expr_type(*base);
                let slot_tys = self.tuple_elem_tys(base_ty);
                let extract_ty = if self.slot_is_ref(&slot_tys, *index as usize) {
                    slot_tys[*index as usize]
                } else {
                    self.resolve_expr_type(expr_id)
                };
                let result = self.emit_tuple_extract(base_val, *index, extract_ty);
                // Single-use ref: element copy-out ends the ref (see the
                // stored-field twin in lower_field). Named bindings stay live.
                if self.ref_results.contains(&base_val)
                    && !self.ref_binding_vals.contains_key(&base_val)
                    && self.body.value(result).ownership == kestrel_mir::value::Ownership::Owned
                {
                    self.end_ref(base_val);
                }
                result
            },

            HirExpr::Def(entity, _type_args, _) => self.lower_def(expr_id, *entity),

            // A type in expression position only ever stands as a static
            // call's receiver; like `Def` of a type parameter or alias it has
            // no runtime value (G17 S5).
            HirExpr::TypeRef { .. } => self.emit_literal(Immediate::unit()),

            HirExpr::OverloadSet { candidates, .. } => {
                if let Some(&resolved) = self
                    .typed
                    .as_ref()
                    .and_then(|t| t.resolutions.get(&expr_id))
                {
                    self.ctx.register_name(resolved);
                    let type_args = self.resolve_type_args(expr_id);
                    self.emit_literal(Immediate::function_ref(resolved, type_args, None))
                } else if let Some(&first) = candidates.first() {
                    self.ctx.register_name(first);
                    self.emit_literal(Immediate::function_ref(first, vec![], None))
                } else {
                    self.emit_lowering_gap(
                        expr_id,
                        "could not resolve this overloaded reference to a single function",
                    )
                }
            },

            HirExpr::ImplicitMember { name, args, .. } => {
                self.lower_implicit_member(expr_id, name.as_str_or_empty(), args.as_deref())
            },

            // === Calls — delegate to call module (stubbed until Phase D) ===
            HirExpr::Call { callee, args, .. } => self.lower_call_expr(expr_id, *callee, args),
            HirExpr::MethodCall {
                receiver,
                method,
                type_args: hir_type_args,
                args,
                ..
            } => self.lower_method_call_expr(
                expr_id,
                *receiver,
                method.as_str_or_empty(),
                hir_type_args.as_deref(),
                args,
            ),
            HirExpr::ProtocolCall {
                receiver,
                protocol,
                method,
                requirement,
                type_args: hir_type_args,
                args,
                ..
            } => {
                // `-128` is a negative literal, not `negate(128)`: the
                // magnitude alone may not fit (`Int8`), and a trapping
                // `negate` would then reject `Int8.minValue`. E121 already
                // range-checks it as the negated value.
                if let Some(lit) = self.negated_int_literal(*receiver, method.as_str_or_empty()) {
                    return self.lower_literal(expr_id, &lit);
                }
                // A `?.` bind calls the requirement inference settled on.
                let requirement = self.chain_requirement(expr_id).or(*requirement);
                self.lower_protocol_call_expr(
                    expr_id,
                    *receiver,
                    *protocol,
                    requirement,
                    method.as_str_or_empty(),
                    hir_type_args.as_deref(),
                    args,
                )
            },

            // === Control flow — delegate to control module (stubbed until Phase C) ===
            HirExpr::If {
                condition,
                then_body,
                else_body,
                ..
            } => self.lower_if(expr_id, *condition, then_body, else_body.as_ref()),

            HirExpr::Loop { body, label, .. } => self.lower_loop(body, label.as_deref()),
            HirExpr::Break { label, .. } => self.lower_break(label.as_deref()),
            HirExpr::Continue { label, .. } => self.lower_continue(label.as_deref()),

            HirExpr::Return { value, .. } => {
                // Classify before lowering `value` (which consumes it): in a
                // failable init, a failure `return` (`return null`/`throw`/`try`)
                // must drop already-initialized `self` fields, whereas an early
                // success `return` (`.Some`/`.Ok`) must not. `init_self_slots`
                // is now populated for plain inits too (for reassignment drops),
                // so this MUST gate on `is_failable_init`: a plain init's
                // `return ()` is not a failure and must not partial-drop.
                let is_failure_return = self.is_failable_init()
                    && !self.init_self_slots.is_empty()
                    && self.is_init_failure_return(value);
                let ret_val = if let Some(v) = value {
                    if self.ret_borrow {
                        // ret_borrow returns a place — borrow path keeps the
                        // provenance root (see the tail-expr twin in mod.rs).
                        self.lower_expr_for_ref_return(*v)
                    } else {
                        self.lower_expr_for_return(*v)
                    }
                } else {
                    self.emit_literal(Immediate::unit())
                };
                // The value itself diverged (`return return x`, `return
                // panic()`): its own exit already terminated the block.
                if self.is_terminated() {
                    return ret_val;
                }
                let ret_val = self.prepare_return_value(ret_val);
                let ret_val = if is_failure_return {
                    self.emit_init_partial_drops(ret_val)
                } else {
                    ret_val
                };
                self.drain_deferred_borrows();
                self.destroy_scopes_to_depth(0, &[ret_val]);
                // A guarded destroy in the exit renames threaded values.
                let ret_val = self.resolve_value(ret_val);
                self.emit_ret(ret_val);
                self.emit_literal(Immediate::unit())
            },

            HirExpr::Assign { target, value, .. } => self.lower_assign(expr_id, *target, *value),

            HirExpr::Match {
                scrutinee,
                arms,
                source,
                ..
            } => self.lower_match(expr_id, *scrutinee, arms, *source),

            // === Literals — delegate to literal module (stubbed until Phase E) ===
            HirExpr::Array { elements, .. } => self.lower_array_literal(expr_id, elements),
            HirExpr::Dict { entries, .. } => self.lower_dict_literal(expr_id, entries),

            // === Closure — delegate to closure module (stubbed until Phase E) ===
            HirExpr::Closure { params, body, .. } => self.lower_closure_expr(expr_id, params, body),

            HirExpr::Block {
                body,
                own_scope: true,
                ..
            } => self.lower_scoped_block(body),
            HirExpr::Block { body, .. } => self.lower_hir_block(body),

            HirExpr::Sugar { inner, .. } => self.lower_expr(*inner),

            HirExpr::Error { .. } => self.emit_literal(Immediate::error()),
        }
    }

    // ================================================================
    // Field access
    // ================================================================

    /// The `Indirection`-peel chain recorded for `expr_id` (the side table),
    /// or `None` when this member access did not peel. The `Vec` is the
    /// outer→inner chain for nested wrappers.
    pub(crate) fn indirection_peels_of(&self, expr_id: HirExprId) -> Option<Vec<IndirectionPeel>> {
        self.typed
            .as_ref()
            .and_then(|t| t.indirection_peels.get(&expr_id))
            .filter(|v| !v.is_empty())
            .cloned()
    }

    /// The `Indirection`-peel chain for call ARGUMENT `expr_id` bound to a
    /// view param (`takes(xs)` with `takes(xs: &Slice[T])`), or `None`.
    pub(crate) fn arg_indirection_peels_of(
        &self,
        expr_id: HirExprId,
    ) -> Option<Vec<IndirectionPeel>> {
        self.typed
            .as_ref()
            .and_then(|t| t.arg_indirection_peels.get(&expr_id))
            .filter(|v| !v.is_empty())
            .cloned()
    }

    /// Lower call argument `expr_id` for a param of convention `conv`: the
    /// pointee view when the argument peels through `Indirection`, else the
    /// argument itself.
    pub(crate) fn prepare_bound_call_arg(
        &mut self,
        expr_id: HirExprId,
        conv: ParamConvention,
    ) -> CallArg {
        let Some(peels) = self.arg_indirection_peels_of(expr_id) else {
            return self.prepare_call_arg_for_expr(expr_id, conv);
        };
        let mutating = conv == ParamConvention::MutBorrow;
        let base_ty = self.resolve_expr_type(expr_id);
        let base = self.prepare_call_arg_for_expr(expr_id, conv);
        let base_value = base.value;
        let view = self.apply_indirection_chain(base, base_ty, &peels, mutating);
        if !mutating {
            self.peeled_arg_views
                .insert(view, (base_value, base_ty, peels));
        }
        CallArg {
            value: view,
            convention: conv,
        }
    }

    /// Replay an `Indirection` peel: emit the `value` place's `ref` /
    /// `mutating ref` witness call(s) on member-access base `base`, returning
    /// the final `&Target` / `&mutating Target` pointee view. `mutating` selects the
    /// write accessor; each level's result is the next level's receiver
    /// (nested `RcBox[Pointer[T]]`). The returned view is then projected
    /// (field) or passed as a receiver (method) by the caller.
    pub(crate) fn lower_indirection_chain(
        &mut self,
        base: HirExprId,
        peels: &[IndirectionPeel],
        mutating: bool,
    ) -> ValueId {
        let conv = if mutating {
            ParamConvention::MutBorrow
        } else {
            ParamConvention::Borrow
        };
        // Level 0 receiver is the wrapper expression.
        let recv_ty = self.resolve_expr_type(base);
        let recv_arg = self.prepare_call_arg_for_expr(base, conv);
        self.apply_indirection_chain(recv_arg, recv_ty, peels, mutating)
    }

    /// The accessor calls of an `Indirection` peel on an already-lowered
    /// wrapper receiver `recv_arg` of type `recv_ty`: each level's result
    /// is the next level's receiver; returns the last pointee view.
    pub(crate) fn apply_indirection_chain(
        &mut self,
        mut recv_arg: CallArg,
        mut recv_ty: TyId,
        peels: &[IndirectionPeel],
        mutating: bool,
    ) -> ValueId {
        let conv = if mutating {
            ParamConvention::MutBorrow
        } else {
            ParamConvention::Borrow
        };
        let mut last: Option<ValueId> = None;
        for peel in peels {
            // `mut_method` is guaranteed Some at a write site (D2 rejects the
            // read-only case before lowering); fall back to read for safety.
            let method = if mutating {
                peel.mut_method.unwrap_or(peel.read_method)
            } else {
                peel.read_method
            };
            self.ctx.register_name(method);
            // Pass the POINTEE type as the result type, NOT `&Target`: the
            // callee's `CallableRefReturn` (`value.ref -> &Target`) drives
            // `emit_call_inner` to register the result @guaranteed as the
            // pointee VIEW (holding the address) — exactly like `arr.at(i)`.
            // Passing `&Target` would register an @owned pointer whose
            // StructExtract reads the pointer's bytes as the pointee (segfault).
            let target_ty = lower_resolved_ty(self.ctx, &peel.target);
            let callee = self.place_accessor_callee(method, recv_ty, vec![]);
            let ref_val = self.emit_call_returning(callee, vec![recv_arg], target_ty);
            recv_ty = target_ty;
            recv_arg = CallArg {
                value: ref_val,
                convention: conv,
            };
            last = Some(ref_val);
        }
        last.expect("indirection peel chain has at least one level")
    }

    /// Store `value` into `field_name` of an `Indirection` pointee reached by a
    /// write peel: get the `&mutating Target` view via `value`'s `mutating
    /// ref`, take the field's address through it, and `StoreAssign` (drops
    /// the old value).
    /// `rhs` is lowered first (pinned evaluation order).
    fn lower_indirection_field_store(
        &mut self,
        target: HirExprId,
        base: HirExprId,
        peels: &[IndirectionPeel],
        field_name: &str,
        value: HirExprId,
    ) -> ValueId {
        let rhs = self.lower_expr(value);
        let view = self.lower_indirection_chain(base, peels, true);
        let pointee_ty = self.body.value(view).ty;
        // A property requirement written through an existential has no field
        // to store into: call the payload's setter through the table.
        if let Some(property) = self.protocol_property_requirement(target)
            && matches!(
                self.ctx.module.ty_arena.get(pointee_ty),
                MirTy::RawExistential { .. }
            )
            && self
                .emit_dynamic_setter_call(property, pointee_ty, view, rhs)
                .is_some()
        {
            return self.emit_literal(Immediate::unit());
        }
        let field_idx = match self.ctx.module.ty_arena.get(pointee_ty) {
            MirTy::Named { entity, .. } => self.ctx.resolve_field_idx(*entity, field_name),
            _ => None,
        }
        .unwrap_or_else(|| {
            debug_assert!(
                false,
                "ICE: peeled write field '{field_name}' not on pointee"
            );
            FieldIdx::new(0)
        });
        // PtrTo on the @guaranteed mutable view yields the pointee's address;
        // FieldAddr projects the field; StoreAssign drops the old field value.
        let ptr_ty = self.ctx.module.ty_arena.pointer(pointee_ty);
        let pointee_addr = self.emit_op1(Op::PtrTo(pointee_ty), view, ptr_ty);
        let field_addr = self.emit_field_addr(pointee_addr, pointee_ty, field_idx);
        self.emit_store_assign(field_addr, rhs);
        self.end_ref_if_single_use(view);
        self.emit_literal(Immediate::unit())
    }

    /// The receiver argument of member `member_expr` on `receiver`, and the
    /// type its callee's type args come from. When the member was reached
    /// through an `Indirection` peel (`v(1)`, `b(0) = 9` where only the
    /// target declares the subscript), that is the pointee view and type.
    pub(crate) fn member_receiver_arg(
        &mut self,
        member_expr: HirExprId,
        receiver: HirExprId,
        conv: ParamConvention,
    ) -> (CallArg, TyId) {
        let Some(peels) = self.indirection_peels_of(member_expr) else {
            let ty = self.resolve_expr_type(receiver);
            return (self.prepare_call_arg_for_expr(receiver, conv), ty);
        };
        let ty = lower_resolved_ty(self.ctx, &peels.last().unwrap().target);
        let view =
            self.lower_indirection_chain(receiver, &peels, conv == ParamConvention::MutBorrow);
        (
            CallArg {
                value: view,
                convention: conv,
            },
            ty,
        )
    }

    /// The read accessor of the concrete computed property `expr_id`
    /// resolves to, if it is one (its `ref` provider when it has one).
    fn peeled_property_getter(&self, expr_id: HirExprId) -> Option<kestrel_hecs::Entity> {
        let resolved = self.typed.as_ref()?.resolutions.get(&expr_id).copied()?;
        self.ctx.world.get::<Callable>(resolved)?;
        if self.ctx.world.has::<kestrel_ast_builder::Static>(resolved) {
            return None;
        }
        Some(
            self.read_place_provider(resolved, expr_id)
                .unwrap_or(resolved),
        )
    }

    /// The protocol property requirement `expr_id` resolves to (a field
    /// declared in a protocol), if any.
    fn protocol_property_requirement(&self, expr_id: HirExprId) -> Option<kestrel_hecs::Entity> {
        let resolved = self.typed.as_ref()?.resolutions.get(&expr_id).copied()?;
        if self.ctx.world.get::<Callable>(resolved).is_some()
            || self.ctx.world.get::<NodeKind>(resolved) != Some(&NodeKind::Field)
        {
            return None;
        }
        let parent = self.ctx.world.parent_of(resolved)?;
        matches!(
            self.ctx.world.get::<NodeKind>(parent),
            Some(NodeKind::Protocol)
        )
        .then_some(resolved)
    }

    pub(crate) fn lower_field_access(
        &mut self,
        expr_id: HirExprId,
        base: HirExprId,
        field_name: &str,
    ) -> ValueId {
        // Indirection read peel: `wrapper.field` where the wrapper has no
        // `field` → resolve it on the pointee, reached via `value`'s `ref`.
        if let Some(peels) = self.indirection_peels_of(expr_id) {
            let view = self.lower_indirection_chain(base, &peels, false);
            let result_ty = self.resolve_expr_type(expr_id);
            let pointee_ty = lower_resolved_ty(self.ctx, &peels.last().unwrap().target);
            // A property requirement read through an existential has no
            // field to extract: the payload's type is only known at run
            // time, so call its getter through the function table.
            if let Some(requirement) = self.protocol_property_requirement(expr_id)
                && matches!(
                    self.ctx.module.ty_arena.get(pointee_ty),
                    MirTy::RawExistential { .. }
                )
            {
                let arg = CallArg {
                    value: view,
                    convention: ParamConvention::Borrow,
                };
                if let Some(result) =
                    self.emit_dynamic_call(requirement, pointee_ty, vec![arg], result_ty)
                {
                    return result;
                }
            }
            // A computed property on the pointee (`xs.first` on an `Array`
            // peeled to `Slice`) calls its getter with the view as receiver.
            if let Some(getter) = self.peeled_property_getter(expr_id) {
                self.ctx.register_name(getter);
                let method_type_args = self.resolve_type_args(expr_id);
                let convention = self.ctx.read_receiver_convention(getter);
                let arg = CallArg {
                    value: view,
                    convention,
                };
                let callee = self.place_accessor_callee(getter, pointee_ty, method_type_args);
                return self.emit_call_returning(callee, vec![arg], result_ty);
            }
            let field_idx = match self.ctx.module.ty_arena.get(pointee_ty) {
                MirTy::Named { entity, .. } => self.ctx.resolve_field_idx(*entity, field_name),
                _ => None,
            }
            .unwrap_or_else(|| {
                debug_assert!(false, "ICE: peeled field '{field_name}' not on pointee");
                FieldIdx::new(0)
            });
            return self.emit_struct_extract(view, field_idx, result_ty);
        }

        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id))
            .copied();

        let is_callable = resolved.is_some_and(|e| self.ctx.world.get::<Callable>(e).is_some());
        let is_static = resolved.is_some_and(|e| {
            self.ctx
                .world
                .get::<kestrel_ast_builder::Static>(e)
                .is_some()
        });
        let is_protocol_property = !is_callable
            && resolved.is_some_and(|e| {
                matches!(self.ctx.world.get::<NodeKind>(e), Some(NodeKind::Field))
                    && self.ctx.world.parent_of(e).is_some_and(|p| {
                        matches!(self.ctx.world.get::<NodeKind>(p), Some(NodeKind::Protocol))
                    })
            });

        // Protocol property → witness dispatch
        if is_protocol_property {
            let property_entity = resolved.unwrap();
            let protocol = self.ctx.world.parent_of(property_entity).unwrap();
            self.ctx.register_name(protocol);
            let result_ty = self.resolve_expr_type(expr_id);
            let method_type_args = self.resolve_type_args(expr_id);
            if is_static {
                let self_type = self.type_from_type_ref(base);
                let callee = Callee::Witness {
                    protocol,
                    method: self.ctx.witness_method_key(property_entity),
                    self_type,
                    method_type_args,
                };
                return self.emit_call_returning(callee, vec![], result_ty);
            } else {
                let receiver_ty = self.resolve_expr_type(base);
                let callee = Callee::Witness {
                    protocol,
                    method: self.ctx.witness_method_key(property_entity),
                    self_type: receiver_ty,
                    method_type_args,
                };
                // Borrow the receiver place — a var-local base must not be copied.
                let arg = self.prepare_call_arg_for_expr(base, ParamConvention::Borrow);
                return self.emit_call_returning(callee, vec![arg], result_ty);
            }
        }

        // Unapplied static METHOD as a value (`let f = T.zero`, G26): a
        // function value, not a call. A protocol requirement named through a
        // type param / projection dispatches through the witness of the
        // receiver type, so mono binds it to the conformer's implementation.
        let is_method = resolved
            .is_some_and(|e| self.ctx.world.get::<NodeKind>(e) == Some(&NodeKind::Function));
        let value_ty = self.resolve_expr_type(expr_id);
        if is_method
            && is_static
            && matches!(
                self.ctx.module.ty_arena.get(value_ty),
                MirTy::FuncThick { .. } | MirTy::FuncThin { .. }
            )
        {
            let method = resolved.unwrap();
            self.ctx.register_name(method);
            if !self.check_function_value_params(method, value_ty) {
                return self.emit_literal(Immediate::error());
            }
            let self_type = self.type_from_type_ref(base);
            let method_type_args = self.resolve_type_args(expr_id);
            let callee = match self.ctx.is_protocol_method(method) {
                Some(protocol) => {
                    self.ctx.register_name(protocol);
                    let target = Callee::Witness {
                        protocol,
                        method: self.ctx.witness_method_key(method),
                        self_type,
                        method_type_args,
                    };
                    self.witness_value_closure(target, value_ty)
                },
                None => {
                    let type_args = self.prepend_receiver_type_args(self_type, method_type_args);
                    Callee::direct_with_args(method, type_args, None)
                },
            };
            return self.emit_apply_partial(callee, vec![], value_ty);
        }

        // Computed property → getter call
        if is_callable {
            // Stage 1.5 read-provider routing: a computed property with a
            // `ref { … }` accessor serves READS through the accessor child
            // (the parent may be bodyless for pure-ref members). The result
            // registers @guaranteed + ref_results via the child's
            // CallableRefReturn — nothing else changes.
            let getter_entity = self
                .read_place_provider(resolved.unwrap(), expr_id)
                .unwrap_or_else(|| resolved.unwrap());
            self.ctx.register_name(getter_entity);
            let result_ty = self.resolve_expr_type(expr_id);

            if is_static {
                let self_type = self.type_from_type_ref(base);
                let callee = self.place_accessor_callee(getter_entity, self_type, vec![]);
                return self.emit_call_returning(callee, vec![], result_ty);
            }

            let receiver_ty = self.resolve_expr_type(base);
            let method_type_args = self.resolve_type_args(expr_id);
            // Borrow the receiver place — a var-local base must not be copied
            // (e.g. `buf.capacity` on a non-Copyable `var buf`). A
            // `modifying` read provider takes the receiver mutably.
            let convention = self.ctx.read_receiver_convention(getter_entity);
            let arg = self.prepare_call_arg_for_expr(base, convention);
            let callee = self.place_accessor_callee(getter_entity, receiver_ty, method_type_args);
            return self.emit_call_returning(callee, vec![arg], result_ty);
        }

        // Static stored field → global ref + load
        if is_static {
            return self.lower_static_field(resolved.unwrap(), expr_id);
        }

        // Stored field, read in place. A var-rooted one is a snapshot (`let v
        // = self.x; self.x = self.x + 1` must see the old value).
        if let Some(v) = self.read_stored_projection(expr_id) {
            return v;
        }

        let base_ty = self.resolve_expr_type(base);
        let result_ty = self.resolve_expr_type(expr_id);

        let struct_entity = match self.ctx.module.ty_arena.get(base_ty) {
            MirTy::Named { entity, .. } => Some(*entity),
            _ => None,
        };

        let field_idx = struct_entity
            .and_then(|se| self.ctx.resolve_field_idx(se, field_name))
            .unwrap_or_else(|| {
                debug_assert!(
                    false,
                    "ICE: stored field '{}' not found on struct {:?}",
                    field_name, struct_entity
                );
                FieldIdx::new(0)
            });

        // Ref-slot field: the loaded ref, registered for per-use decay
        // (reading the slot as pointee bits was the corruption class).
        if let Some(Place {
            repr: PlaceRepr::View(v),
            ..
        }) = self.lower_place(expr_id, FieldViews::Forbid, Access::Read)
        {
            return v;
        }
        let base_val = self.lower_expr_for_borrow(base);
        self.emit_struct_extract(base_val, field_idx, result_ty)
    }

    // ================================================================
    // Def (entity reference)
    // ================================================================

    fn lower_def(&mut self, expr_id: HirExprId, entity: kestrel_hecs::Entity) -> ValueId {
        self.ctx.register_name(entity);
        let kind = self.ctx.world.get::<NodeKind>(entity).cloned();
        match kind {
            Some(NodeKind::Function | NodeKind::Initializer) => {
                let inferred_ty = self.resolve_expr_type(expr_id);
                // Named where an `@extern(.C) (…) -> …` is expected: the C
                // address of an `@export(.C)` / `@extern(.C)` function. Any
                // other function is E647, reported by the analyzer.
                if matches!(
                    self.ctx.module.ty_arena.get(inferred_ty),
                    MirTy::FuncC { .. }
                ) {
                    let type_args = self.resolve_type_args(expr_id);
                    return self.emit_literal(Immediate::new(
                        kestrel_mir::ImmediateKind::CFunctionRef {
                            func: entity,
                            type_args,
                            self_type: None,
                            ty: inferred_ty,
                        },
                    ));
                }
                // If the expression is used as a thick function value (closure),
                // wrap it in ApplyPartial with no captures.
                if matches!(
                    self.ctx.module.ty_arena.get(inferred_ty),
                    MirTy::FuncThick { .. }
                ) {
                    if !self.check_function_value_params(entity, inferred_ty) {
                        return self.emit_literal(Immediate::error());
                    }
                    // Carry the entity's type args so monomorphization can resolve
                    // the partial application to the correct instance (same as the
                    // `function_ref` path below).
                    let type_args = self.resolve_type_args(expr_id);
                    // `Self.make` in a protocol extension collapses to a bare
                    // `Def(requirement)`: dispatch it through `Self`'s witness.
                    let callee = match self.ctx.is_protocol_method(entity) {
                        Some(protocol) => {
                            self.ctx.register_name(protocol);
                            let target = Callee::Witness {
                                protocol,
                                method: self.ctx.witness_method_key(entity),
                                self_type: crate::ty::build_self_type(self.ctx, protocol),
                                method_type_args: type_args,
                            };
                            self.witness_value_closure(target, inferred_ty)
                        },
                        None => Callee::direct_with_args(entity, type_args, None),
                    };
                    return self.emit_apply_partial(callee, vec![], inferred_ty);
                }
                let type_args = self.resolve_type_args(expr_id);
                self.emit_literal(Immediate::function_ref(entity, type_args, None))
            },
            Some(NodeKind::EnumCase) => {
                let ty = self.resolve_expr_type(expr_id);
                let case_name = self
                    .ctx
                    .world
                    .get::<kestrel_ast_builder::Name>(entity)
                    .map(|n| n.0.clone())
                    .unwrap_or_else(|| panic!("ICE: enum case {:?} has no Name", entity));
                let enum_entity = self
                    .ctx
                    .world
                    .parent_of(entity)
                    .unwrap_or_else(|| panic!("ICE: enum case {:?} has no parent", entity));
                let variant_idx = self
                    .ctx
                    .resolve_variant_idx(enum_entity, &case_name)
                    .unwrap_or_else(|| {
                        panic!(
                            "ICE: variant '{}' not found in enum {:?}",
                            case_name, enum_entity
                        )
                    });
                self.emit_enum_variant(ty, variant_idx, vec![])
            },
            Some(NodeKind::Field) => {
                // A protocol property requirement referenced as a bare Def:
                // `Self.prop` inside a protocol-extension default body collapses
                // to `Def(requirement)` (the receiver is implicit). Dispatch the
                // getter through the witness with the protocol's `Self` (mono
                // substitutes it to the conformer) — treating it as a computed
                // getter (direct call to the bodyless requirement) or a stored
                // global (a GlobalRef to the requirement, which is not a real
                // static — "global entity not found in statics") is wrong (#146
                // computed-static-property facet).
                if let Some(protocol) = self.ctx.world.parent_of(entity)
                    && self.ctx.world.get::<NodeKind>(protocol) == Some(&NodeKind::Protocol)
                {
                    self.ctx.register_name(protocol);
                    let self_type = crate::ty::build_self_type(self.ctx, protocol);
                    let result_ty = self.resolve_expr_type(expr_id);
                    let method_type_args = self.resolve_type_args(expr_id);
                    let callee = Callee::Witness {
                        protocol,
                        method: self.ctx.witness_method_key(entity),
                        self_type,
                        method_type_args,
                    };
                    return self.emit_call_returning(callee, vec![], result_ty);
                }
                if self.ctx.world.get::<Callable>(entity).is_some() {
                    // Computed property getter call (no receiver)
                    let result_ty = self.resolve_expr_type(expr_id);
                    let callee = Callee::direct_with_args(entity, vec![], None);
                    self.emit_call_returning(callee, vec![], result_ty)
                } else {
                    // Static stored field → global ref + clone. Clone (not raw
                    // load) so the global keeps ownership; otherwise the @owned
                    // result's drop frees a COW global's storage (use-after-free).
                    let ty = self.resolve_expr_type(expr_id);
                    let addr = self.emit_global_ref(entity, ty);
                    self.emit_copy_addr(addr, ty)
                }
            },
            Some(NodeKind::TypeParameter | NodeKind::TypeAlias) => {
                self.emit_literal(Immediate::unit())
            },
            _ => self.emit_lowering_gap(expr_id, "cannot lower this reference to a value"),
        }
    }

    // ================================================================
    // Implicit member (.None, .Some(x), .fromResidual(x))
    // ================================================================

    /// Read a stored static field: a copy of the global.
    fn lower_static_field(&mut self, field: Entity, expr_id: HirExprId) -> ValueId {
        self.ctx.register_name(field);
        let ty = self.resolve_expr_type(expr_id);
        let addr = self.emit_global_ref(field, ty);
        // Clone (not raw load): the global retains ownership. A bitwise
        // load would yield an @owned value that, when dropped after use,
        // decrements a COW global's refcount it never bumped → frees the
        // global's storage out from under it (use-after-free).
        self.emit_copy_addr(addr, ty)
    }

    fn lower_implicit_member(
        &mut self,
        expr_id: HirExprId,
        name: &str,
        args: Option<&[HirCallArg]>,
    ) -> ValueId {
        let result_ty = self.resolve_expr_type(expr_id);

        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id))
            .copied();
        let is_enum_case =
            resolved.is_none_or(|e| self.ctx.world.get::<NodeKind>(e) == Some(&NodeKind::EnumCase));

        if is_enum_case {
            // Enum case with optional payload
            let enum_entity = match self.ctx.module.ty_arena.get(result_ty) {
                MirTy::Named { entity, .. } => *entity,
                other => panic!(
                    "ICE: enum case '{}' result type is not Named: {:?}",
                    name, other
                ),
            };
            let variant_idx = self
                .ctx
                .resolve_variant_idx(enum_entity, name)
                .unwrap_or_else(|| {
                    panic!(
                        "ICE: variant '{}' not found in enum {:?}",
                        name, enum_entity
                    )
                });

            self.emit_enum_construct(result_ty, variant_idx, args.unwrap_or_default())
        } else {
            // Static method call (e.g., .fromResidual)
            // Determine callee + conventions BEFORE lowering args so that
            // consuming params (e.g. `fromResidual(consuming residual:)`) receive
            // @owned values instead of borrows — a borrow causes the call to clone
            // then drop the original, giving a double-deinit for non-Copyable payloads.
            let resolved_entity = resolved.unwrap();
            self.ctx.register_name(resolved_entity);

            // An init requirement (`.init(interpolation:)`, the accumulator's
            // `.init(literalCapacity:…)`) builds `Self` in place: the init
            // calling convention, dispatched through the witness table.
            if self.ctx.world.get::<NodeKind>(resolved_entity) == Some(&NodeKind::Initializer) {
                let type_args = self.resolve_type_args(expr_id);
                return self.emit_init_call(
                    resolved_entity,
                    type_args,
                    args.unwrap_or(&[]),
                    result_ty,
                );
            }

            // `.zero`, a stored static.
            let world = self.ctx.world;
            if world.get::<NodeKind>(resolved_entity) == Some(&NodeKind::Field)
                && world.get::<Callable>(resolved_entity).is_none()
                && self.ctx.is_protocol_method(resolved_entity).is_none()
            {
                return self.lower_static_field(resolved_entity, expr_id);
            }

            let method_type_args = self.resolve_type_args(expr_id);
            let (callee, conventions) =
                if let Some(protocol) = self.ctx.is_protocol_method(resolved_entity) {
                    self.ctx.register_name(protocol);
                    let key = self.ctx.witness_method_key(resolved_entity);
                    let convs = self.collect_witness_conventions(protocol, &key);
                    let c = Callee::Witness {
                        protocol,
                        method: key,
                        self_type: result_ty,
                        method_type_args: method_type_args.clone(),
                    };
                    (c, convs)
                } else {
                    // Static methods on generic types need the parent's type args
                    let type_args =
                        self.prepend_receiver_type_args(result_ty, method_type_args.clone());
                    let self_type = if !type_args.is_empty() {
                        Some(result_ty)
                    } else {
                        None
                    };
                    let convs = self.collect_conventions(resolved_entity);
                    let c = Callee::direct_with_args(resolved_entity, type_args, self_type);
                    (c, convs)
                };

            // Lowered like any static call's: each argument by its parameter's
            // convention, and skipped parameters filled with their defaults.
            let wb_mark = self.pending_writebacks.len();
            let subst = self.callee_subst(resolved_entity, &callee);
            let call_args = self.lower_call_args_bound(
                args.unwrap_or(&[]),
                resolved_entity,
                &conventions,
                0,
                &method_type_args,
                &subst,
            );
            let result = self.emit_call_for_expr(expr_id, callee, call_args, result_ty);
            self.drain_writebacks(wb_mark);
            result
        }
    }

    // ================================================================
    // Assign
    // ================================================================

    /// Does assigning to `local` rebind it — a `var` holding a shared ref?
    fn rebinds_shared_ref(&self, local: super::HirLocalId) -> bool {
        self.hir.locals[local].is_mut
            && self.typed.as_ref().is_some_and(|t| {
                matches!(
                    t.local_types.get(&local),
                    Some(kestrel_type_infer::result::ResolvedTy::Ref {
                        mutating: false,
                        ..
                    })
                )
            })
    }

    /// `a = s.trimmedStart()` on a shared-ref `var`: end the old borrow and
    /// bind the local to the new ref. The binding keeps its remaining read
    /// budget, less the assignment target's own occurrence.
    fn rebind_ref_local(&mut self, local: super::HirLocalId, value: HirExprId) -> ValueId {
        // A rebind inside a branch or loop would have to carry the new ref
        // across the merge, which v1 can't (E497): only the binding's own
        // scope may rebind it.
        let rhs = self.lower_expr(value);
        if !self.in_ref_binding_scope(local) {
            self.emit_rebind_across_merge_error(local, value);
            self.end_ref_if_single_use(rhs);
            return self.emit_literal(Immediate::unit());
        }
        let remaining = self
            .ref_binding_remaining
            .get(&local)
            .copied()
            .unwrap_or(0)
            .saturating_sub(1);
        if let Some(old) = self.local_map.get(&local).map(|b| b.value()) {
            self.ref_binding_vals.remove(&old);
            if self.is_borrow_tracked(old) {
                self.end_ref(old);
            }
        }
        self.register_ref_binding(rhs, local);
        self.ref_binding_remaining.insert(local, remaining);
        self.emit_literal(Immediate::unit())
    }

    fn lower_assign(&mut self, expr_id: HirExprId, target: HirExprId, value: HirExprId) -> ValueId {
        // Indirection write peel: `wrapper.field = v` where the wrapper has no
        // `field` → store through the pointee, reached via `value`'s
        // `mutating ref`.
        if let HirExpr::Field { base, name, .. } = &self.hir.exprs[target]
            && let Some(peels) = self.indirection_peels_of(target)
        {
            let base = *base;
            let field_name = name.as_str_or_empty().to_string();
            return self.lower_indirection_field_store(target, base, &peels, &field_name, value);
        }

        // Setter dispatch: computed properties, subscripts, field-subscripts
        let wb_mark = self.pending_writebacks.len();
        if let Some(result) = self.try_lower_setter_assign(target, value) {
            // The assignment is a complete effect: writebacks fabricated for
            // its target (dotted chained subscripts, #129) must land now — a
            // tail-position assignment never reaches the statement-boundary
            // drain, which would silently drop the write.
            self.drain_writebacks(wb_mark);
            return result;
        }

        if let HirExpr::Local(local, _) = self.hir.exprs[target]
            && self.rebinds_shared_ref(local)
        {
            return self.rebind_ref_local(local, value);
        }

        if let Some((field_addr, ref_ty)) = self.empty_init_ref_field(expr_id, target) {
            return self.fill_init_ref_field(field_addr, ref_ty, value);
        }

        // Simple stored assignment
        let rhs = self.lower_expr(value);

        // Store through a `&mutating T` place (`arr.mutableAt(index: i) = v`,
        // `cell.mutatingValue = v`): the target lowers to a @guaranteed ref
        // result; PtrTo on a @guaranteed value yields the place's address
        // (both backends), and StoreAssign drops the old pointee. The store
        // is the ref's single use, so its borrow ends here.
        if self.assign_target_is_mut_ref(target) {
            let ref_val = self.lower_expr(target);
            let pointee = self.body.value(ref_val).ty;
            let ptr_ty = self.ctx.module.ty_arena.pointer(pointee);
            let addr = self.emit_op1(Op::PtrTo(pointee), ref_val, ptr_ty);
            self.emit_store_assign(addr, rhs);
            // A named `&mutating` binding stays live for later uses; an
            // expression ref's store-through was its single use.
            self.end_ref_if_single_use(ref_val);
            return self.emit_literal(Immediate::unit());
        }

        if self.store_into_partially_moved(target, rhs) {
            return self.emit_literal(Immediate::unit());
        }
        // A closure body writing a field it captured by address (`{ p.b = 3 }`).
        if let Some(super::PlaceCapture::Addr(addr)) = self.captured_place_value(target) {
            self.emit_store_assign(addr, rhs);
            return self.emit_literal(Immediate::unit());
        }

        let target_expr = self.hir.exprs[target].clone();
        match target_expr {
            HirExpr::Local(hir_local, _) => {
                if self.is_var_local(&hir_local) {
                    // `rhs` is lowered above (rhs-first) so `x = f(x)` is correct.
                    // Never assigned yet, whatever the slot's flag must assume.
                    let state = match self.init_flow.kind(expr_id) {
                        super::AssignKind::Fill if self.var_init(hir_local).is_some() => {
                            Some(super::VarInit::DefUninit)
                        },
                        _ => self.var_init(hir_local),
                    };
                    match state {
                        // Moved-out on all paths: slot is empty, just StoreInit.
                        // `whole_slot_addr` normalizes a @guaranteed inout-self
                        // address to `Pointer[T]` (identity for a normal var slot);
                        // this is the `self = n` after `let old = self` (Optional
                        // .take/replace) path — StoreInit, no drop of the moved-out
                        // slot (#141).
                        Some(super::VarInit::DefUninit) => {
                            let raw = self.local_map[&hir_local].value();
                            let addr = self.whole_slot_addr(raw);
                            self.emit_store_init(addr, rhs);
                            self.record_var_whole(hir_local, super::VarInit::DefInit);
                        },
                        // Moved on some paths only: flag-guarded drop of the old
                        // value, then StoreInit. `emit_store_assign` would
                        // unconditionally drop the (possibly moved-out) slot.
                        Some(super::VarInit::MaybeUninit) => {
                            let raw = self.local_map[&hir_local].value();
                            let addr = self.whole_slot_addr(raw);
                            // A slot that never needs a drop has no flag.
                            // Thread `addr` through the guarded-destroy merge so a
                            // var-slot address rebound at the merge stays valid
                            // (the @guaranteed inout PtrTo result is stable, but
                            // threading it is harmless: it's just forwarded).
                            let (rhs, addr) = match self.var_flag(hir_local) {
                                Some(flag) => {
                                    let ty = self.resolve_local_type(hir_local);
                                    let held =
                                        self.emit_guarded_destroy(flag, addr, ty, &[rhs, addr]);
                                    (held[0], held[1])
                                },
                                None => (rhs, addr),
                            };
                            self.emit_store_init(addr, rhs);
                            self.record_var_whole(hir_local, super::VarInit::DefInit);
                        },
                        // `self = v` in an init body: `self` may be empty, or
                        // filled in part.
                        None if self.is_init_self(hir_local) => {
                            let rhs = self.empty_init_self(expr_id, &[rhs])[0];
                            let raw = self.local_map[&hir_local].value();
                            let addr = self.whole_slot_addr(raw);
                            self.emit_store_init(addr, rhs);
                            self.mark_init_self(true);
                        },
                        // Definitely initialized: StoreAssign drops the old value.
                        // A MutBorrow param (`mutating self`) is bound as
                        // LocalBinding::Var but its value has type `T` @guaranteed
                        // (the inout pointer to the caller's storage), NOT
                        // `Pointer[T]` @owned like a regular var slot. The expand
                        // pass's StoreAssign drop-prefix check expects `Pointer[T]`
                        // and silently skips the drop for a raw `T`-typed address,
                        // leaking the old value. `whole_slot_addr` materialises the
                        // canonical `Pointer[T]` (identity for an @owned var slot),
                        // so the drop fires for both `self = newVal` in a mutating
                        // method and plain `var x = v; x = w`.
                        _ => {
                            let raw = self.local_map[&hir_local].value();
                            let addr = self.whole_slot_addr(raw);
                            self.emit_store_assign(addr, rhs);
                        },
                    }
                } else {
                    let old_val = self.local_map.get(&hir_local).map(|b| b.value());
                    if let Some(old) = old_val {
                        let ownership = self.body.value(old).ownership;
                        if ownership == kestrel_mir::value::Ownership::Owned {
                            self.emit_destroy_value(old);
                        }
                        self.tracker.rebind(&[old], &[rhs]);
                    }
                    self.local_map
                        .insert(hir_local, super::LocalBinding::Ssa(rhs));
                }
            },
            HirExpr::Field {
                ref base, ref name, ..
            } => {
                let base = *base;
                let field_name = name.as_str_or_empty().to_string();
                let base_ty = self.resolve_expr_type(base);

                let struct_entity = match self.ctx.module.ty_arena.get(base_ty) {
                    kestrel_mir::MirTy::Named { entity, .. } => Some(*entity),
                    _ => None,
                };
                let field_idx = struct_entity
                    .and_then(|e| self.ctx.resolve_field_idx(e, &field_name))
                    .unwrap_or_else(|| {
                        debug_assert!(
                            false,
                            "ICE: stored field '{}' not found on struct {:?}",
                            field_name, struct_entity
                        );
                        kestrel_mir::FieldIdx::new(0)
                    });

                if let Some(base_addr) = self.field_addr_chain(base, Access::Write) {
                    let field_addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    let is_init_self = self.body_context.init_self_addr() == Some(base_addr);
                    if is_init_self {
                        let kind = self.init_flow.kind(expr_id);
                        self.store_init_self_field(kind, field_idx, field_addr, rhs);
                    } else {
                        self.emit_store_assign(field_addr, rhs);
                    }
                } else if self.try_lower_field_assign_through_setter(base, base_ty, field_idx, rhs)
                {
                    // `o.proxy.field = v` through a get/set computed property:
                    // handled by a get→modify→set rewrite (#139).
                } else if let Some(base_addr) = self.writeback_place_addr(base) {
                    // `arr(0).i.x = v`: the same rewrite through stored fields.
                    let addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    self.emit_store_assign(addr, rhs);
                } else {
                    let base_val = self.lower_expr(base);
                    let base_addr = self.emit_begin_mut_borrow(base_val);
                    let addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    self.emit_store_init(addr, rhs);
                    self.emit_end_mut_borrow(base_addr);
                }
            },
            HirExpr::TupleIndex { base, index, .. } => {
                // Tuple-element store (`t.0 = v`, `t.0.1 = v`, `t.0 += v`):
                // the structural twin of the stored-field arm. Tuples are
                // never `self`, so there is no init-self / store_init case.
                // Without this arm the target fell into `_ => {}` below and
                // the RHS was computed then silently dropped (#198, #143).
                let base_ty = self.resolve_expr_type(base);
                let field_idx = kestrel_mir::FieldIdx::new(index as usize);
                if let Some(base_addr) = self.field_addr_chain(base, Access::Write) {
                    let elem_addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    self.emit_store_assign(elem_addr, rhs);
                } else if let Some(base_addr) = self.writeback_place_addr(base) {
                    // `arr(0).0 = v`: get→modify→set through the accessor.
                    let addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    self.emit_store_assign(addr, rhs);
                } else {
                    let base_val = self.lower_expr(base);
                    let base_addr = self.emit_begin_mut_borrow(base_val);
                    let addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    self.emit_store_assign(addr, rhs);
                    self.emit_end_mut_borrow(base_addr);
                }
            },
            HirExpr::Def(entity, _, _) => {
                // Static/global stored field: `static var` members and
                // module-level globals (see `is_stored_global_def` — the
                // timing-independent criterion that also fixes assignment to a
                // forward-referenced global, #140).
                if self.is_stored_global_def(entity) {
                    self.ctx.register_name(entity);
                    let ty = self.resolve_expr_type(target);
                    let addr = self.emit_global_ref(entity, ty);
                    self.emit_store_assign(addr, rhs);
                }
            },
            _ => {},
        }
        self.emit_literal(Immediate::unit())
    }

    /// The slot address and type of the reference field that `assign`, a
    /// `self.r = v` in an init body, sets for the first time. Any later
    /// assignment to it writes through it instead (and one that may be
    /// either is E215).
    fn empty_init_ref_field(
        &mut self,
        assign: HirExprId,
        target: HirExprId,
    ) -> Option<(ValueId, TyId)> {
        let HirExpr::Field { base, .. } = self.hir.exprs[target] else {
            return None;
        };
        let HirExpr::Local(local, _) = self.hir.exprs[base] else {
            return None;
        };
        if !self.is_init_self(local) || self.init_flow.kind(assign) != super::AssignKind::Fill {
            return None;
        }
        let field = *self.typed.as_ref()?.resolutions.get(&target)?;
        let idx = self.ctx.field_idx_of(field)?;
        let self_addr = self.body_context.init_self_addr()?;
        let self_ty = self.body.value(self_addr).ty;
        let slot_tys = self.struct_field_tys(self_ty);
        if !self.slot_is_ref(&slot_tys, idx.index()) {
            return None;
        }
        let field_addr = self.emit_field_addr(self_addr, self_ty, idx);
        Some((field_addr, slot_tys[idx.index()]))
    }

    /// Does this assignment target lower to a `&mutating T` place — a call,
    /// method call, or computed getter whose resolved callee is ref-returning
    /// with `mutating: true`? (Shared `&T` targets never reach lowering; the
    /// assignment analyzer rejects them with E208.)
    fn assign_target_is_mut_ref(&self, target: HirExprId) -> bool {
        let callee_entity = match &self.hir.exprs[target] {
            // Named `&mutating` binding: `r = v` is store-through (the
            // ratified item-2 semantics — there is no rebind spelling).
            HirExpr::Local(local, _) => {
                return self
                    .typed
                    .as_ref()
                    .and_then(|t| t.local_types.get(local))
                    .is_some_and(|ty| {
                        matches!(
                            ty,
                            kestrel_type_infer::result::ResolvedTy::Ref { mutating: true, .. }
                        )
                    });
            },
            HirExpr::Field { .. } | HirExpr::MethodCall { .. } => self
                .typed
                .as_ref()
                .and_then(|t| t.resolutions.get(&target))
                .copied(),
            HirExpr::Call { callee, .. } => match &self.hir.exprs[*callee] {
                HirExpr::Def(entity, _, _) => Some(*entity),
                _ => self
                    .typed
                    .as_ref()
                    .and_then(|t| t.resolutions.get(callee))
                    .copied(),
            },
            _ => None,
        };
        let Some(entity) = callee_entity else {
            return false;
        };
        self.ctx
            .query
            .query(kestrel_hir_lower::CallableRefReturn {
                entity,
                root: self.ctx.root,
            })
            .is_some_and(|r| r.mutating)
    }

    // ----------------------------------------------------------------
    // Setter dispatch
    // ----------------------------------------------------------------

    /// The callee of a call to a place accessor (a getter, or a `ref` /
    /// `mutating ref` child): witness dispatch when it is a protocol
    /// requirement's (`T: P` reading `x.value`), else a direct call with
    /// `self_ty`'s type args prepended.
    pub(crate) fn place_accessor_callee(
        &mut self,
        accessor: kestrel_hecs::Entity,
        self_ty: TyId,
        method_type_args: Vec<TyId>,
    ) -> Callee {
        if let Some(protocol) = self.ctx.is_protocol_method(accessor) {
            self.ctx.register_name(protocol);
            return Callee::Witness {
                protocol,
                method: self.ctx.witness_method_key(accessor),
                self_type: self_ty,
                method_type_args,
            };
        }
        let type_args = self.prepend_receiver_type_args(self_ty, method_type_args);
        Callee::direct_with_args(accessor, type_args, None)
    }

    /// Call a `mutating ref` accessor and store `rhs` through the returned
    /// place — PtrTo + StoreAssign + EndBorrow, the shipped `&mutating`-call
    /// assign shape (`lower_assign`). `call_args` = receiver + index args,
    /// already prepared; `pointee_ty` is the member's declared type (what
    /// the assign target expr resolves to). The call result registers in
    /// `ref_results` via the accessor's CallableRefReturn; the store is the
    /// ref's single use, so its borrow ends here.
    fn emit_ref_accessor_store(
        &mut self,
        callee: Callee,
        call_args: Vec<CallArg>,
        pointee_ty: TyId,
        rhs: ValueId,
    ) -> ValueId {
        let ref_val = self.emit_call_returning(callee, call_args, pointee_ty);
        let ptr_ty = self.ctx.module.ty_arena.pointer(pointee_ty);
        let addr = self.emit_op1(Op::PtrTo(pointee_ty), ref_val, ptr_ty);
        self.emit_store_assign(addr, rhs);
        self.end_ref(ref_val);
        self.emit_literal(Immediate::unit())
    }

    /// If the assignment target is a computed property or subscript with a
    /// setter, emit a setter call and return unit. Otherwise return None
    /// so the caller falls through to stored assignment.
    fn try_lower_setter_assign(
        &mut self,
        target_id: HirExprId,
        value_id: HirExprId,
    ) -> Option<ValueId> {
        let target = self.hir.exprs[target_id].clone();
        match target {
            HirExpr::Field { base, name, .. } => {
                self.try_lower_field_setter(target_id, value_id, base, name.as_str_or_empty())
            },
            HirExpr::Def(entity, _, _) => self.try_lower_def_setter(target_id, value_id, entity),
            HirExpr::Call { callee, args, .. } => {
                self.try_lower_call_setter(target_id, value_id, callee, &args)
            },
            HirExpr::MethodCall {
                receiver,
                method,
                args,
                ..
            } => self.try_lower_method_call_setter(
                target_id,
                value_id,
                receiver,
                method.as_str_or_empty(),
                &args,
            ),
            _ => None,
        }
    }

    /// Arm 1: `obj.computedProp = v` / `Type.staticProp = v` / protocol property setter
    fn try_lower_field_setter(
        &mut self,
        target_id: HirExprId,
        value_id: HirExprId,
        base: HirExprId,
        field_name: &str,
    ) -> Option<ValueId> {
        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&target_id))
            .copied()?;

        let is_field = self.ctx.world.get::<NodeKind>(resolved) == Some(&NodeKind::Field);
        let parent_is_protocol =
            is_field
                && self.ctx.world.parent_of(resolved).is_some_and(|p| {
                    self.ctx.world.get::<NodeKind>(p) == Some(&NodeKind::Protocol)
                });
        let has_callable = self.ctx.world.get::<Callable>(resolved).is_some();
        let has_settable = self.ctx.world.get::<Settable>(resolved).is_some();

        // Protocol property setter → witness dispatch with "{name}.set"
        if parent_is_protocol && !has_callable && has_settable {
            let protocol = self.ctx.world.parent_of(resolved).unwrap();
            self.ctx.register_name(protocol);
            let is_static = self
                .ctx
                .world
                .get::<kestrel_ast_builder::Static>(resolved)
                .is_some();
            let rhs = self.lower_expr(value_id);
            let method_type_args = self.resolve_type_args(target_id);
            let method = WitnessMethodKey::simple(format!("{field_name}.set"));

            if is_static {
                let self_type = self.type_from_type_ref(base);
                let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
                let callee = Callee::Witness {
                    protocol,
                    method,
                    self_type,
                    method_type_args,
                };
                self.emit_call_void(callee, vec![rhs_arg]);
            } else {
                let receiver_ty = self.resolve_expr_type(base);
                let receiver_arg = self.prepare_call_arg_for_expr(base, ParamConvention::MutBorrow);
                let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
                let callee = Callee::Witness {
                    protocol,
                    method,
                    self_type: receiver_ty,
                    method_type_args,
                };
                self.emit_call_void(callee, vec![receiver_arg, rhs_arg]);
            }
            return Some(self.emit_literal(Immediate::unit()));
        }

        // Stage 1.5: a `mutating ref` accessor is the write provider when
        // declared — RHS lowered FIRST (pinned evaluation order), then the
        // place ref is fabricated and stored through.
        if let Some(accessor) = self.ctx.assignment_ref_accessor(resolved) {
            self.ctx.register_name(accessor);
            let is_static = self
                .ctx
                .world
                .get::<kestrel_ast_builder::Static>(resolved)
                .is_some();
            let rhs = self.lower_expr(value_id);
            let pointee_ty = self.resolve_expr_type(target_id);
            let mut call_args: Vec<CallArg> = Vec::new();
            let callee = if is_static {
                let self_type = self.type_from_type_ref(base);
                self.place_accessor_callee(accessor, self_type, vec![])
            } else {
                let receiver_ty = self.resolve_expr_type(base);
                let ta = self.resolve_type_args(target_id);
                call_args.push(self.prepare_call_arg_for_expr(base, ParamConvention::MutBorrow));
                self.place_accessor_callee(accessor, receiver_ty, ta)
            };
            return Some(self.emit_ref_accessor_store(callee, call_args, pointee_ty, rhs));
        }

        // Concrete computed property setter
        let setter = self.write_setter(resolved, Some(base))?;
        self.ctx.register_name(setter);
        let is_static = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Static>(resolved)
            .is_some();
        let rhs = self.lower_expr(value_id);

        if is_static {
            let self_type = self.type_from_type_ref(base);
            let type_args = self.prepend_receiver_type_args(self_type, vec![]);
            let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
            let callee = Callee::direct_with_args(setter, type_args, None);
            self.emit_call_void(callee, vec![rhs_arg]);
        } else {
            let receiver_ty = self.resolve_expr_type(base);
            let type_args = self.resolve_type_args(target_id);
            let type_args = self.prepend_receiver_type_args(receiver_ty, type_args);

            if let Some(protocol) = self.ctx.is_protocol_method(setter) {
                self.ctx.register_name(protocol);
                let key = self.ctx.witness_setter_key(setter);
                let receiver_arg = self.prepare_call_arg_for_expr(base, ParamConvention::MutBorrow);
                let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
                let callee = Callee::Witness {
                    protocol,
                    method: key,
                    self_type: receiver_ty,
                    method_type_args: type_args,
                };
                self.emit_call_void(callee, vec![receiver_arg, rhs_arg]);
            } else {
                let receiver_arg = self.prepare_call_arg_for_expr(base, ParamConvention::MutBorrow);
                let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
                let callee = Callee::direct_with_args(setter, type_args, None);
                self.emit_call_void(callee, vec![receiver_arg, rhs_arg]);
            }
        }
        Some(self.emit_literal(Immediate::unit()))
    }

    /// Arm 2: `globalComputedProp = v`
    fn try_lower_def_setter(
        &mut self,
        target_id: HirExprId,
        value_id: HirExprId,
        entity: kestrel_hecs::Entity,
    ) -> Option<ValueId> {
        // `Self.prop = v` inside a protocol-extension default body: the property
        // requirement collapses to a bare `Def`, so witness-dispatch the setter
        // with the protocol's `Self` (mono substitutes it to the conformer).
        // The Field twin lives in `try_lower_field_setter`; without this the
        // assignment falls to the stored-global path and emits a GlobalRef to
        // the requirement ("global entity not found in statics", #146).
        if let Some(protocol) = self.ctx.world.parent_of(entity)
            && self.ctx.world.get::<NodeKind>(protocol) == Some(&NodeKind::Protocol)
            && self.ctx.world.get::<NodeKind>(entity) == Some(&NodeKind::Field)
            && self.ctx.world.get::<Callable>(entity).is_none()
            && self.ctx.world.get::<Settable>(entity).is_some()
        {
            let field_name = self
                .ctx
                .world
                .get::<kestrel_ast_builder::Name>(entity)
                .map(|n| n.0.clone())
                .unwrap_or_default();
            self.ctx.register_name(protocol);
            let self_type = crate::ty::build_self_type(self.ctx, protocol);
            let rhs = self.lower_expr(value_id);
            let method_type_args = self.resolve_type_args(target_id);
            let method = WitnessMethodKey::simple(format!("{field_name}.set"));
            let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
            let callee = Callee::Witness {
                protocol,
                method,
                self_type,
                method_type_args,
            };
            self.emit_call_void(callee, vec![rhs_arg]);
            return Some(self.emit_literal(Immediate::unit()));
        }

        // Stage 1.5: `mutating ref` write provider (global member — no receiver).
        if let Some(accessor) = self.ctx.assignment_ref_accessor(entity) {
            self.ctx.register_name(accessor);
            let rhs = self.lower_expr(value_id);
            let pointee_ty = self.resolve_expr_type(target_id);
            let callee = Callee::direct_with_args(accessor, vec![], None);
            return Some(self.emit_ref_accessor_store(callee, vec![], pointee_ty, rhs));
        }
        let setter = self.write_setter(entity, None)?;
        self.ctx.register_name(setter);
        let rhs = self.lower_expr(value_id);
        let rhs_arg = self.prepare_call_arg(rhs, super::setter_value());
        let callee = Callee::direct_with_args(setter, vec![], None);
        self.emit_call_void(callee, vec![rhs_arg]);
        Some(self.emit_literal(Immediate::unit()))
    }

    /// Arm 3: `h(i) = v` — subscript setter
    fn try_lower_call_setter(
        &mut self,
        target_id: HirExprId,
        value_id: HirExprId,
        callee_expr: HirExprId,
        args: &[HirCallArg],
    ) -> Option<ValueId> {
        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&target_id))
            .copied()?;
        if self.ctx.world.get::<NodeKind>(resolved) != Some(&NodeKind::Subscript) {
            return None;
        }

        // Stage 1.5: a `mutating ref` accessor is the write provider when
        // declared — RHS lowered FIRST (pinned evaluation order: the test
        // wave pins `x(i) = expr-that-mutates-x`), then receiver + index
        // args, then the place ref is fabricated and stored through.
        if let Some(accessor) = self.ctx.assignment_ref_accessor(resolved) {
            self.ctx.register_name(accessor);
            let is_static = self
                .ctx
                .world
                .get::<kestrel_ast_builder::Static>(resolved)
                .is_some();
            let rhs = self.lower_expr(value_id);
            let pointee_ty = self.resolve_expr_type(target_id);
            let mut call_args: Vec<CallArg> = Vec::new();
            let callee = if is_static {
                let self_type = self.type_from_type_ref(callee_expr);
                self.place_accessor_callee(accessor, self_type, vec![])
            } else {
                let (recv_arg, receiver_ty) =
                    self.member_receiver_arg(target_id, callee_expr, ParamConvention::MutBorrow);
                let ta = self.resolve_type_args(target_id);
                call_args.push(recv_arg);
                self.place_accessor_callee(accessor, receiver_ty, ta)
            };
            for a in args {
                let v = self.lower_expr(a.value);
                call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            // NOTE: like the setter path below, omitted defaulted index args are
            // not yet materialized here — a `mutating ref` subscript accessor with
            // a defaulted index called as `x() = v` would hit the same arg-count
            // mismatch (#151/#149 twin). No repro exists for ref-accessor subscripts
            // with defaults yet; add the equivalent `expand_default_args` here when
            // one surfaces (the ref accessor's params are the index params only — no
            // trailing `newValue` — so it'd expand against the full param list).
            return Some(self.emit_ref_accessor_store(callee, call_args, pointee_ty, rhs));
        }

        let setter = self.write_setter(resolved, Some(callee_expr))?;
        self.ctx.register_name(setter);
        let is_static = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Static>(resolved)
            .is_some();
        let mut subscript_args: Vec<ValueId> =
            args.iter().map(|a| self.lower_expr(a.value)).collect();
        let rhs = self.lower_expr_holding(value_id, &mut subscript_args);

        if is_static {
            let self_type = self.type_from_type_ref(callee_expr);
            let type_args = self.prepend_receiver_type_args(self_type, vec![]);
            let mut call_args: Vec<CallArg> = subscript_args
                .into_iter()
                .map(|v| self.prepare_call_arg(v, ParamConvention::Borrow))
                .collect();
            // Fill omitted defaulted index params (`c() = v`). `newValue` has no
            // default so it is skipped here and pushed last. Without this the
            // call is built with too few args and fails codegen verification.
            self.expand_default_args(
                &mut call_args,
                setter,
                args.len(),
                &[],
                0,
                &Default::default(),
            );
            call_args.push(self.prepare_call_arg(rhs, super::setter_value()));
            let callee = Callee::direct_with_args(setter, type_args, None);
            self.emit_call_void(callee, call_args);
        } else {
            let type_args = self.resolve_type_args(target_id);

            // Use prepare_call_arg_for_expr to get the var address directly
            // (via the place resolver) instead of lower_expr which emits CopyAddr —
            // a shallow copy that breaks COW refcounting.
            let (recv_arg, receiver_ty) =
                self.member_receiver_arg(target_id, callee_expr, ParamConvention::MutBorrow);
            let mut call_args = vec![recv_arg];
            for v in subscript_args {
                call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            // Fill omitted defaulted index params (`c() = v`) before the trailing
            // `newValue` (which has no default and is pushed last). `expand_default_args`
            // appends to the end, so call it after the explicit index args and before
            // `rhs` to preserve the `[self, idx.., default(idx), newValue]` ABI order.
            self.expand_default_args(
                &mut call_args,
                setter,
                args.len(),
                &[],
                0,
                &Default::default(),
            );
            call_args.push(self.prepare_call_arg(rhs, super::setter_value()));

            if let Some(protocol) = self.ctx.is_protocol_method(setter) {
                self.ctx.register_name(protocol);
                let key = self.ctx.witness_setter_key(setter);
                let callee = Callee::Witness {
                    protocol,
                    method: key,
                    self_type: receiver_ty,
                    method_type_args: type_args,
                };
                self.emit_call_void(callee, call_args);
            } else {
                let type_args = self.prepend_receiver_type_args(receiver_ty, type_args);
                let callee = Callee::direct_with_args(setter, type_args, None);
                self.emit_call_void(callee, call_args);
            }
        }
        Some(self.emit_literal(Immediate::unit()))
    }

    /// Arm 4: `obj.field(i) = v` — subscript setter through a struct field
    fn try_lower_method_call_setter(
        &mut self,
        target_id: HirExprId,
        value_id: HirExprId,
        receiver: HirExprId,
        method_name: &str,
        args: &[HirCallArg],
    ) -> Option<ValueId> {
        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&target_id))
            .copied()?;
        if self.ctx.world.get::<NodeKind>(resolved) != Some(&NodeKind::Subscript) {
            return None;
        }

        let receiver_ty = self.resolve_expr_type(receiver);
        let receiver_entity = match self.ctx.module.ty_arena.get(receiver_ty) {
            MirTy::Named { entity, .. } => Some(*entity),
            _ => None,
        };
        let subscript_parent = self.ctx.world.parent_of(resolved);

        // Only handle subscript-on-field — if the subscript belongs directly
        // to the receiver type, the Call arm handles it.
        if subscript_parent.is_none() || subscript_parent == receiver_entity {
            return None;
        }

        let mutating_ref = self.ctx.assignment_ref_accessor(resolved);
        let setter = if mutating_ref.is_none() {
            Some(self.write_setter(resolved, Some(receiver))?)
        } else {
            None
        };

        // A reference-typed computed prefix (`p.mutatingValue(i) = v`): the
        // getter lends the referent, which is the subscript's receiver.
        if let Some(prop) = self.computed_subscript_prefix(target_id) {
            let mut subscript_args: Vec<ValueId> =
                args.iter().map(|a| self.lower_expr(a.value)).collect();
            let rhs = self.lower_expr_holding(value_id, &mut subscript_args);
            let type_args = self.resolve_type_args(target_id);
            // A value-returning get/set property is gotten into a writeback
            // slot (its setter runs at the statement's end). Without it the
            // store mutated a getter temporary and was lost.
            let writeback = self.computed_prefix_writeback_receiver(receiver, receiver_ty, prop);
            let (field_arg, field_ty) = match writeback {
                Some(found) => found,
                None => {
                    // A `mutating ref` place property lends through a mutable
                    // receiver; a getter returning `&mutating T` borrows it.
                    let recv_convention = match self.ctx.find_ref_accessor_child(prop, true) {
                        Some(_) => ParamConvention::MutBorrow,
                        None => ParamConvention::Borrow,
                    };
                    let recv_arg = self.prepare_call_arg_for_expr(receiver, recv_convention);
                    self.computed_prefix_receiver(
                        recv_arg,
                        receiver_ty,
                        prop,
                        ParamConvention::MutBorrow,
                    )
                },
            };
            let mut call_args = vec![field_arg];
            for v in subscript_args {
                call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            return Some(self.emit_subscript_store(
                target_id,
                mutating_ref,
                setter,
                field_ty,
                type_args,
                call_args,
                rhs,
            ));
        }

        // A `{ get set }` protocol requirement on a generic receiver
        // (`x.items(0) = 9`, `X: HasItems`): no stored field to address, so
        // get it into a writeback slot whose `"items.set"` witness runs at
        // the statement's end.
        if let Some(prop) = self.requirement_subscript_prefix(target_id) {
            let mut subscript_args: Vec<ValueId> =
                args.iter().map(|a| self.lower_expr(a.value)).collect();
            let rhs = self.lower_expr_holding(value_id, &mut subscript_args);
            let type_args = self.resolve_type_args(target_id);
            let (field_arg, field_ty) =
                self.computed_prefix_writeback_receiver(receiver, receiver_ty, prop)?;
            let mut call_args = vec![field_arg];
            for v in subscript_args {
                call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            return Some(self.emit_subscript_store(
                target_id,
                mutating_ref,
                setter,
                field_ty,
                type_args,
                call_args,
                rhs,
            ));
        }

        // Resolve field type and extract through it
        let recv_entity = receiver_entity?;
        let field_idx = self.ctx.resolve_field_idx(recv_entity, method_name)?;
        let mut field_ty = self
            .ctx
            .module
            .structs
            .get(&recv_entity)
            .and_then(|s| s.fields.get(field_idx.index()))
            .map(|f| f.ty)?;

        // Substitute struct type params → receiver's concrete type args
        if let MirTy::Named { type_args, .. } = self.ctx.module.ty_arena.get(receiver_ty) {
            let type_args = type_args.clone();
            if let Some(sdef) = self.ctx.module.structs.get(&recv_entity) {
                let mut subst = kestrel_mir::SubstMap::new();
                for (tp, &arg) in sdef.type_params.iter().zip(type_args.iter()) {
                    subst.type_params.insert(tp.entity, arg);
                }
                field_ty = kestrel_mir::substitute(&mut self.ctx.module.ty_arena, field_ty, &subst);
            }
        }

        // Get the receiver's field address directly via write_place_addr + field_addr,
        // then MutBorrow the field. Avoids shallow CopyAddr that breaks COW refcounting.
        let mut subscript_args: Vec<ValueId> =
            args.iter().map(|a| self.lower_expr(a.value)).collect();
        let rhs = self.lower_expr_holding(value_id, &mut subscript_args);
        let type_args = self.resolve_type_args(target_id);

        // An observed field is mutated in a writeback slot; its observer
        // setter stores the slot back when the assignment's writebacks drain.
        // A stored REFERENCE field (`let base: &mutating Array[T]`): the
        // write lands in the referent. Load the stored address via the
        // ref-slot extract (never the field's own slot) and dispatch on the
        // pointee — the twin of the read path in `rewrite_field_subscript`.
        let field_arg =
            if let Some((view, pointee)) = self.ref_field_view(receiver, field_idx, field_ty) {
                field_ty = pointee;
                CallArg {
                    value: view,
                    convention: ParamConvention::MutBorrow,
                }
            } else if let Some(slot) =
                self.observed_field_slot(receiver, recv_entity, method_name, field_ty)
            {
                CallArg {
                    value: self.lend_writeback_slot(slot, field_ty),
                    convention: ParamConvention::MutBorrow,
                }
            } else if let wb_mark = self.pending_writebacks.len()
                && let Some(recv_addr) = self.write_place_addr(receiver)
            {
                let field_addr = self.emit_field_addr(recv_addr, receiver_ty, field_idx);
                let borrow = self.mut_borrow_write_addr(field_addr, field_ty, wb_mark);
                CallArg {
                    value: borrow,
                    convention: ParamConvention::MutBorrow,
                }
            } else {
                let receiver_val = self.lower_expr(receiver);
                let field_val = self.emit_struct_extract(receiver_val, field_idx, field_ty);
                self.prepare_call_arg(field_val, ParamConvention::MutBorrow)
            };

        let mut call_args = vec![field_arg];
        for v in subscript_args {
            call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
        }

        Some(self.emit_subscript_store(
            target_id,
            mutating_ref,
            setter,
            field_ty,
            type_args,
            call_args,
            rhs,
        ))
    }

    /// The computed property a field-subscript place (`p.mutatingValue(i)`)
    /// is applied to, when its prefix is computed rather than stored.
    /// The settable protocol requirement a dotted subscript place is reached
    /// through (`x.items` in `x.items(0) = v`), if that is its prefix.
    fn requirement_subscript_prefix(&self, target_id: HirExprId) -> Option<Entity> {
        let prop = *self.typed.as_ref()?.field_subscripts.get(&target_id)?;
        self.ctx.requirement_setter(prop)
    }

    fn computed_subscript_prefix(&self, target_id: HirExprId) -> Option<Entity> {
        let prop = *self.typed.as_ref()?.field_subscripts.get(&target_id)?;
        self.ctx
            .world
            .get::<Callable>(prop)
            .is_some()
            .then_some(prop)
    }

    /// Store `rhs` into subscript place `target_id` whose receiver arg (and
    /// index args) are already in `call_args`: through the `mutating ref`
    /// accessor when declared, else the setter. `field_ty` is the receiver's
    /// type (the field or computed-ref pointee the subscript belongs to).
    #[allow(clippy::too_many_arguments)]
    fn emit_subscript_store(
        &mut self,
        target_id: HirExprId,
        mutating_ref: Option<Entity>,
        setter: Option<Entity>,
        field_ty: TyId,
        type_args: Vec<TyId>,
        mut call_args: Vec<CallArg>,
        rhs: ValueId,
    ) -> ValueId {
        // Stage 1.5: `mutating ref` write provider — fabricate the element
        // place through the accessor (receiver = the field place) and store
        // through it. RHS was lowered before the place fabrication above.
        if let Some(accessor) = mutating_ref {
            self.ctx.register_name(accessor);
            let pointee_ty = self.resolve_expr_type(target_id);
            let callee = self.place_accessor_callee(accessor, field_ty, type_args);
            return self.emit_ref_accessor_store(callee, call_args, pointee_ty, rhs);
        }

        let setter = setter.expect("setter present when no mutating ref accessor");
        self.ctx.register_name(setter);
        call_args.push(self.prepare_call_arg(rhs, super::setter_value()));

        if let Some(protocol) = self.ctx.is_protocol_method(setter) {
            self.ctx.register_name(protocol);
            let key = self.ctx.witness_setter_key(setter);
            let callee = Callee::Witness {
                protocol,
                method: key,
                self_type: field_ty,
                method_type_args: type_args,
            };
            self.emit_call_void(callee, call_args);
        } else {
            let type_args = self.prepend_receiver_type_args(field_ty, type_args);
            let callee = Callee::direct_with_args(setter, type_args, None);
            self.emit_call_void(callee, call_args);
        }
        self.emit_literal(Immediate::unit())
    }
}
