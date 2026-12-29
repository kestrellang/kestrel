pub mod args;
pub mod intrinsic;

use kestrel_ast_builder::{Callable, Gettable, InitEffect, NodeKind, Static};
use kestrel_hecs::Entity;
use kestrel_hir::body::{HirCallArg, HirExpr, HirExprId};
use kestrel_hir::ty::HirTy;
use kestrel_mir::callee::Callee;
use kestrel_mir::inst::CallArg;
use kestrel_mir::terminator::{SwitchArm, SwitchCase};
use kestrel_mir::{FieldIdx, Immediate, MirTy, Ownership, ParamConvention, TyId, ValueId};

use super::{AssignKind, OssaBodyCtx, VariantIdx, place};
use crate::ty::{lower_resolved_ty, lower_type};

impl OssaBodyCtx<'_, '_> {
    pub fn lower_call_expr(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        args: &[HirCallArg],
    ) -> ValueId {
        if let Some(entity) = self.resolve_callee_entity_from_expr(callee_expr)
            && let Some(val) = intrinsic::try_intrinsic(self, expr_id, callee_expr, entity, args)
        {
            return val;
        }

        if let Some(val) = self.try_enum_construct(expr_id, callee_expr, args) {
            return val;
        }

        if let Some(method) = self
            .typed
            .as_ref()
            .and_then(|t| t.callable_calls.get(&expr_id).copied())
        {
            return self.lower_callable_call(expr_id, callee_expr, method, args);
        }

        self.emit_resolved_call(expr_id, callee_expr, args)
    }

    /// `f(a, b)` through a calling protocol (inference recorded the tagged
    /// requirement in `callable_calls`): the arguments are packed into the
    /// `Args` tuple and the requirement is called as a witness on `f`, with
    /// the receiver convention it declares (`call` borrows, `callMutating`
    /// borrows mutably, `callOnce` consumes).
    fn lower_callable_call(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        method: Entity,
        args: &[HirCallArg],
    ) -> ValueId {
        if self.ctx.world.parent_of(method).is_none() {
            return self.emit_resolved_call(expr_id, callee_expr, args);
        }
        let receiver_ty = self.resolve_expr_type(callee_expr);
        let recv_conv = self.callable_receiver_convention(method);
        let wb_mark = self.pending_writebacks.len();
        // `f(x)` on an erased closure (`any (A) -> R`, a box over a raw
        // existential): peel the box like `f.call((x,))` would.
        let receiver = match self.prepare_peeled_receiver(expr_id, callee_expr, recv_conv) {
            Some(peeled) => peeled,
            None => PeeledReceiver {
                arg: self.prepare_call_arg_for_expr(callee_expr, recv_conv),
                ty: receiver_ty,
                consumed_box: None,
            },
        };
        self.finish_callable_call(expr_id, method, receiver, args, wb_mark)
    }

    /// The receiver convention calling requirement `method` declares:
    /// `call` borrows, `callMutating` borrows mutably, `callOnce` consumes.
    fn callable_receiver_convention(&mut self, method: Entity) -> ParamConvention {
        let Some(protocol) = self.ctx.world.parent_of(method) else {
            return ParamConvention::Borrow;
        };
        let method_key = self.ctx.witness_method_key(method);
        self.collect_witness_conventions(protocol, &method_key)
            .first()
            .copied()
            .unwrap_or(ParamConvention::Borrow)
    }

    /// The call half of [`Self::lower_callable_call`], once the receiver is
    /// prepared: pack `args` into the `Args` tuple and call `method` on the
    /// receiver, through its function table when it is a raw existential.
    fn finish_callable_call(
        &mut self,
        expr_id: HirExprId,
        method: Entity,
        receiver: PeeledReceiver,
        args: &[HirCallArg],
        wb_mark: usize,
    ) -> ValueId {
        let PeeledReceiver {
            arg: receiver_arg,
            ty: receiver_ty,
            consumed_box,
        } = receiver;
        let Some(protocol) = self.ctx.world.parent_of(method) else {
            return self.emit_lowering_gap(expr_id, "calling requirement has no protocol");
        };
        self.ctx.register_name(protocol);
        let result_ty = self.resolve_expr_type(expr_id);
        let method_key = self.ctx.witness_method_key(method);
        let conventions = self.collect_witness_conventions(protocol, &method_key);
        // A calling requirement borrows its `Args`, so the tuple only lends
        // its elements, as a call through a function value does: nothing is
        // copied. (A tuple that is consumed owns them, like a literal.) An
        // argument inference marked for a `&T` / `&mutating T` slot (a
        // borrowed or `mutating` parameter) is the borrow of its place, so the
        // body's writes land in the caller's variable.
        let ref_args = self
            .typed
            .as_ref()
            .map(|t| t.callable_ref_args.clone())
            .unwrap_or_default();
        let passthrough = self
            .typed
            .as_ref()
            .map(|t| t.callable_ref_passthrough.clone())
            .unwrap_or_default();
        let mut lent_refs = Vec::new();
        let mut elem_tys = Vec::with_capacity(args.len());
        let mut elems = Vec::with_capacity(args.len());
        let mut lent = Vec::new();
        let mut lent_values = Vec::new();
        let args_conv = conventions
            .get(1)
            .copied()
            .unwrap_or(ParamConvention::Consuming);
        let lends = args_conv == ParamConvention::Borrow && !args.is_empty();
        for a in args {
            let ty = self.resolve_expr_type(a.value);
            if let Some(&mutating) = ref_args.get(&a.value) {
                elem_tys.push(self.ctx.module.ty_arena.ref_ty(ty, mutating));
                let borrow = self.lower_borrow_init(a.value, mutating);
                lent.push(borrow);
                elems.push(borrow);
                continue;
            }
            if lends && !passthrough.contains(&a.value) {
                let borrow = self
                    .prepare_call_arg_for_expr(a.value, ParamConvention::Borrow)
                    .value;
                elem_tys.push(ty);
                lent_values.push(borrow);
                elems.push(borrow);
                continue;
            }
            let v = self.lower_expr(a.value);
            // A reference argument (`elem` bound from an `Optional[&T]`)
            // fills a `&T` slot as is: decaying it would hand the body a
            // value where it reads through a pointer.
            if passthrough.contains(&a.value)
                && let Some(mutating) = self.expr_ref_mutability(a.value)
            {
                elem_tys.push(self.ctx.module.ty_arena.ref_ty(ty, mutating));
                if !self.ref_binding_vals.contains_key(&v) && self.ref_results.contains(&v) {
                    lent_refs.push(v);
                }
                elems.push(v);
                continue;
            }
            elem_tys.push(ty);
            elems.push(self.decay_if_ref(v));
        }
        let tuple_ty = self.ctx.module.ty_arena.tuple(elem_tys);
        let tuple = if lends {
            self.emit_lent_tuple(tuple_ty, elems)
        } else {
            self.emit_tuple(tuple_ty, elems)
        };
        let call_args = vec![
            receiver_arg,
            CallArg {
                value: tuple,
                convention: args_conv,
            },
        ];
        // A raw existential receiver dispatches through its function table.
        if matches!(
            self.ctx.module.ty_arena.get(receiver_ty),
            MirTy::RawExistential { .. }
        ) && let Some(result) =
            self.emit_dynamic_call(method, receiver_ty, call_args.clone(), result_ty)
        {
            if let Some((box_val, borrow)) = consumed_box {
                self.emit_release_consumed_box(box_val, borrow);
            }
            self.end_lent_args(&lent, &lent_values);
            self.end_lent_refs(&lent_refs);
            self.drain_writebacks(wb_mark);
            return result;
        }
        let callee = Callee::Witness {
            protocol,
            method: method_key,
            self_type: receiver_ty,
            method_type_args: Vec::new(),
        };
        let result = self.emit_call_for_expr(expr_id, callee, call_args, result_ty);
        self.end_lent_args(&lent, &lent_values);
        self.end_lent_refs(&lent_refs);
        self.drain_writebacks(wb_mark);
        result
    }

    /// A mutable borrow of stored field `field_idx` of `base`, when `base`
    /// is an addressable place (a `var`, or a `mutating` method's `self`).
    fn mut_borrow_field(
        &mut self,
        base: HirExprId,
        base_ty: TyId,
        field_idx: FieldIdx,
    ) -> Option<ValueId> {
        let place = self.lower_place(base, place::FieldViews::Forbid, place::Access::Write)?;
        let place::PlaceRepr::Addr(base_addr) = place.repr else {
            return None;
        };
        let field_addr = self.emit_field_addr(base_addr, base_ty, field_idx);
        let MirTy::Pointer(pointee) = *self.ctx.module.ty_arena.get(self.body.value(field_addr).ty)
        else {
            return None;
        };
        Some(self.emit_begin_mut_borrow_addr(field_addr, pointee))
    }

    /// End the borrows a calling-protocol call lent through its `Args`
    /// tuple: they live exactly as long as the call.
    fn end_lent_args(&mut self, lent: &[ValueId], values: &[ValueId]) {
        for &borrow in lent {
            self.emit_end_borrow(borrow);
        }
        for &value in values {
            let value = self.resolve_value(value);
            self.end_arg_borrow(value);
        }
    }

    /// End the expression refs a calling-protocol call passed through its
    /// `Args` tuple as is: the call was their one use.
    fn end_lent_refs(&mut self, refs: &[ValueId]) {
        for &r in refs {
            self.end_ref_if_single_use(r);
        }
    }

    /// The receiver of call `expr_id` reached through the `Indirection`
    /// peels inference recorded for it (`wrapper.method()` with no `method`
    /// on the wrapper, or `f(x)` on a boxed existential). `None` when the
    /// receiver is not peeled.
    fn prepare_peeled_receiver(
        &mut self,
        expr_id: HirExprId,
        receiver_expr: HirExprId,
        recv_conv: ParamConvention,
    ) -> Option<PeeledReceiver> {
        let peels = self.indirection_peels_of(expr_id)?;
        if let Some((arg, held)) =
            self.existential_consuming_receiver(receiver_expr, &peels, recv_conv)
        {
            // A consuming requirement on an existential: keep the owned box
            // so the payload can be given up after the call.
            return Some(PeeledReceiver {
                arg,
                ty: lower_resolved_ty(self.ctx, &peels[0].target),
                consumed_box: Some(held),
            });
        }
        let mutating = recv_conv == ParamConvention::MutBorrow;
        let view = self.lower_indirection_chain(receiver_expr, &peels, mutating);
        Some(PeeledReceiver {
            arg: CallArg {
                value: view,
                convention: recv_conv,
            },
            ty: lower_resolved_ty(self.ctx, &peels.last()?.target),
            consumed_box: None,
        })
    }

    pub fn lower_method_call_expr(
        &mut self,
        expr_id: HirExprId,
        receiver_expr: HirExprId,
        method_name: &str,
        hir_type_args: Option<&[HirTy]>,
        args: &[HirCallArg],
    ) -> ValueId {
        let mut receiver_ty = self.resolve_expr_type(receiver_expr);
        let result_ty = self.resolve_expr_type(expr_id);

        if self.body_context.is_protocol_extension()
            && let MirTy::Named { entity, type_args } =
                self.ctx.module.ty_arena.get(receiver_ty).clone()
            && type_args.is_empty()
            && self.ctx.world.get::<NodeKind>(entity) == Some(&NodeKind::Protocol)
        {
            receiver_ty = crate::ty::build_self_type(self.ctx, entity);
        }

        let resolved_entity = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id))
            .copied();
        let is_static = resolved_entity.is_some_and(|e| self.ctx.world.get::<Static>(e).is_some());

        let Some(resolved) = resolved_entity else {
            return self
                .emit_lowering_gap(expr_id, format!("could not resolve method `{method_name}`"));
        };

        // Stage 1.5 read-provider routing (method-call-shaped subscript
        // reads, incl. field-subscripts): a subscript with a `ref { … }`
        // accessor serves READS through the accessor child.
        let resolved = if matches!(
            self.ctx.world.get::<NodeKind>(resolved),
            Some(NodeKind::Subscript)
        ) {
            self.read_place_provider(resolved, expr_id)
                .unwrap_or(resolved)
        } else {
            resolved
        };

        // Field-stored thick/thin function: lower as field access + indirect call.
        // `self.predicate(arg)` where `predicate` is a struct field of function type.
        let entity_kind = self.ctx.world.get::<NodeKind>(resolved).cloned();
        if matches!(entity_kind, Some(NodeKind::Field)) {
            let base_ty = self.resolve_expr_type(receiver_expr);
            let struct_entity = match self.ctx.module.ty_arena.get(base_ty) {
                MirTy::Named { entity, .. } => Some(*entity),
                _ => None,
            };
            let field_info = struct_entity.and_then(|se| {
                self.ctx
                    .resolve_field_idx(se, method_name)
                    .map(|idx| (se, idx))
            });
            if let Some((se, field_idx)) = field_info
                && let Some(field_ty) = self.ctx.resolve_field_ty(se, field_idx)
                && let Some(method) = self
                    .typed
                    .as_ref()
                    .and_then(|t| t.callable_calls.get(&expr_id).copied())
            {
                // `self.transform(x)` on a callable field (an erased closure
                // `any (A) -> R`, or a user type conforming to a calling
                // protocol): borrow the field and call it.
                let wb_mark = self.pending_writebacks.len();
                // A generic callable field called through `callMutating`
                // (`F: mutating (A) -> R`) is lent mutably in place, so its
                // state updates land in the field.
                if self.indirection_peels_of(expr_id).is_none()
                    && self.callable_receiver_convention(method) == ParamConvention::MutBorrow
                    && let Some(borrow) = self.mut_borrow_field(receiver_expr, base_ty, field_idx)
                {
                    let receiver = PeeledReceiver {
                        arg: CallArg {
                            value: borrow,
                            convention: ParamConvention::MutBorrow,
                        },
                        ty: field_ty,
                        consumed_box: None,
                    };
                    return self.finish_callable_call(expr_id, method, receiver, args, wb_mark);
                }
                let base_val = self.lower_expr_for_borrow(receiver_expr);
                let field_val = self.emit_struct_extract(base_val, field_idx, field_ty);
                // A ref field (`let predicate: &F`) is the callee's place:
                // call the pointee through it.
                let callee_ty = self.ctx.module.ty_arena.peel_ref(field_ty);
                let mut receiver = PeeledReceiver {
                    arg: CallArg {
                        value: field_val,
                        convention: ParamConvention::Borrow,
                    },
                    ty: callee_ty,
                    consumed_box: None,
                };
                if let Some(peels) = self.indirection_peels_of(expr_id) {
                    let mutating =
                        self.callable_receiver_convention(method) == ParamConvention::MutBorrow;
                    let view =
                        self.apply_indirection_chain(receiver.arg, field_ty, &peels, mutating);
                    receiver = PeeledReceiver {
                        arg: CallArg {
                            value: view,
                            convention: self.callable_receiver_convention(method),
                        },
                        ty: lower_resolved_ty(self.ctx, &peels.last().unwrap().target),
                        consumed_box: None,
                    };
                }
                return self.finish_callable_call(expr_id, method, receiver, args, wb_mark);
            }
            if let Some((se, field_idx)) = field_info
                && let Some(field_ty) = self.ctx.resolve_field_ty(se, field_idx)
                && matches!(
                    self.ctx.module.ty_arena.get(field_ty),
                    MirTy::FuncThick { .. } | MirTy::FuncThin { .. } | MirTy::FuncC { .. }
                )
            {
                let base_val = self.lower_expr_for_borrow(receiver_expr);
                let field_val = self.emit_struct_extract(base_val, field_idx, field_ty);
                let call_args = self.lower_value_call_args(field_ty, args);
                let callee = self.value_callee(field_ty, field_val);
                return self.emit_call_returning(callee, call_args, result_ty);
            }
        }

        let method_type_args = if let Some(hir_args) = hir_type_args {
            let inferred = self.resolve_type_args(expr_id);
            if inferred.is_empty() {
                hir_args.iter().map(|ty| lower_type(self.ctx, ty)).collect()
            } else {
                inferred
            }
        } else {
            self.resolve_type_args(expr_id)
        };

        // Function-typed receiver: indirect call (all Borrow by ABI)
        if matches!(
            self.ctx.module.ty_arena.get(receiver_ty),
            MirTy::FuncThick { .. } | MirTy::FuncThin { .. } | MirTy::FuncC { .. }
        ) {
            let receiver_val = self.lower_expr(receiver_expr);
            let call_args = self.lower_value_call_args(receiver_ty, args);
            let callee = self.value_callee(receiver_ty, receiver_val);
            return self.emit_call_returning(callee, call_args, result_ty);
        }

        // Collect conventions early (needed for arg lowering), but defer
        // callee construction until after the field-subscript rewrite which
        // may update receiver_ty.
        let protocol_method = self.ctx.is_protocol_method(resolved);
        let (conventions, witness_key) = if let Some(protocol) = protocol_method {
            self.ctx.register_name(protocol);
            let key = self.ctx.witness_method_key(resolved);
            let convs = self.collect_witness_conventions(protocol, &key);
            (convs, Some((protocol, key)))
        } else {
            self.ctx.register_name(resolved);
            let convs = self.collect_conventions(resolved);
            (convs, None)
        };

        // Writebacks pushed by THIS call's arg prep (accessor-place receiver,
        // `x(i).mutate()`) drain right after the call — watermark-scoped.
        let wb_mark = self.pending_writebacks.len();
        let mut consumed_box: Option<(ValueId, ValueId)> = None;
        let mut call_args = if is_static {
            let callee = self.method_callee(
                resolved,
                &witness_key,
                receiver_ty,
                method_type_args.clone(),
            );
            let subst = self.callee_subst(resolved, &callee);
            self.lower_call_args_bound(args, resolved, &conventions, 0, &method_type_args, &subst)
        } else {
            let recv_conv = conventions
                .first()
                .copied()
                .unwrap_or(ParamConvention::Borrow);
            // Before the receiver opens its borrow (H12: `x.mutate({ x })`).
            let arg_convs = self.explicit_arg_conventions(args, Some(resolved), &conventions, 1);
            self.prepare_closure_arg_snapshots(Some((receiver_expr, recv_conv)), args, &arg_convs);
            // Indirection method peel: `wrapper.method()` where the wrapper has
            // no `method` → dispatch to the pointee, reached via
            // `value`'s `ref` / `mutating ref`. A mutating method (recv_conv
            // == MutBorrow) peels through the mutating accessor. `receiver_ty`
            // is retargeted to the pointee so the callee's type args resolve
            // against the pointee, not the wrapper.
            let receiver_arg = match self.prepare_peeled_receiver(expr_id, receiver_expr, recv_conv)
            {
                Some(peeled) => {
                    receiver_ty = peeled.ty;
                    consumed_box = peeled.consumed_box;
                    peeled.arg
                },
                None => self.prepare_call_arg_for_expr(receiver_expr, recv_conv),
            };
            let mut a = vec![receiver_arg];
            // `receiver_ty` still holds the field's owner for a subscript on
            // a field, where the callee's params stand for the field's.
            let on_field = self
                .typed
                .as_ref()
                .is_some_and(|t| t.field_subscripts.contains_key(&expr_id));
            let callee_ty = if on_field {
                self.stored_receiver_field_ty(receiver_ty, method_name)
            } else {
                Some(receiver_ty)
            };
            let subst = callee_ty
                .map(|ty| {
                    let callee =
                        self.method_callee(resolved, &witness_key, ty, method_type_args.clone());
                    self.callee_subst(resolved, &callee)
                })
                .unwrap_or_default();
            a.extend(self.lower_call_args_bound(
                args,
                resolved,
                &conventions,
                1,
                &method_type_args,
                &subst,
            ));
            a
        };

        // Field-subscript rewrite — may update receiver_ty
        if let Some(&field_entity) = self
            .typed
            .as_ref()
            .and_then(|t| t.field_subscripts.get(&expr_id))
        {
            let recv_conv = conventions
                .first()
                .copied()
                .unwrap_or(ParamConvention::Borrow);
            let (new_receiver_ty, new_args) = self.rewrite_field_subscript(
                receiver_expr,
                receiver_ty,
                call_args,
                field_entity,
                method_name,
                recv_conv,
            );
            receiver_ty = new_receiver_ty;
            call_args = new_args;
        }

        // A requirement on a raw existential receiver: dispatch through its
        // function table.
        if protocol_method.is_some()
            && matches!(
                self.ctx.module.ty_arena.get(receiver_ty),
                MirTy::RawExistential { .. }
            )
            && let Some(result) =
                self.emit_dynamic_call(resolved, receiver_ty, call_args.clone(), result_ty)
        {
            if let Some((box_val, borrow)) = consumed_box {
                self.emit_release_consumed_box(box_val, borrow);
            }
            self.drain_writebacks(wb_mark);
            return result;
        }

        // Build callee with the (possibly updated) receiver_ty
        let callee = self.method_callee(resolved, &witness_key, receiver_ty, method_type_args);

        // `self.init(…)` in an init body gives the whole `self` a value, as
        // `self = v` does: what it held drops first. The arguments may still
        // borrow from that, so they get their copies before.
        let delegates = self.is_delegation_self_receiver(receiver_expr)
            && self.body_context.init_self_addr().is_some()
            && self.ctx.world.get::<NodeKind>(resolved) == Some(&NodeKind::Initializer);
        if delegates && self.init_flow.kind(expr_id) != AssignKind::Fill {
            self.snapshot_overlapping_borrows(&mut call_args);
            self.empty_init_self(expr_id, &[]);
        }

        // Defaults are already filled by `lower_call_args_bound` above.
        let result = self.emit_call_for_expr(expr_id, callee, call_args, result_ty);
        self.drain_writebacks(wb_mark);

        // Failable-init delegation (#144): `self.init(...)` to a failable/throwing
        // init returns `Optional[()]` / `Result[(),E]`. Discarding it and falling
        // through to the implicit `.Some(())`/`.Ok(())` tail makes the outer init
        // claim success even when the inner failed (which already unwound the
        // partially-built self) — a stale read + double-drop. Branch on the
        // result: failure ⇒ propagate as the outer init's failure exit; success
        // ⇒ continue (the inner fully initialized self). Only matching effects
        // are handled here (Failable→Failable, Throwing→Throwing); the result
        // type then equals the outer init's return type.
        if delegates
            && let Some(inner_effect) = self.ctx.world.get::<InitEffect>(resolved).cloned()
            && self
                .ctx
                .module
                .functions
                .get(&self.func_entity)
                .map(|f| f.ret)
                == Some(result_ty)
        {
            let result = self.emit_delegation_propagation(result, result_ty, inner_effect);
            self.mark_init_self(true);
            return result;
        }
        if delegates {
            self.mark_init_self(true);
        }

        result
    }

    /// The callee of a method call on a `receiver_ty`: the witness of
    /// `requirement` (a protocol and its key), else `method` itself.
    fn method_callee(
        &self,
        method: Entity,
        requirement: &Option<(Entity, kestrel_mir::WitnessMethodKey)>,
        receiver_ty: TyId,
        method_type_args: Vec<TyId>,
    ) -> Callee {
        if let Some((protocol, key)) = requirement {
            return Callee::Witness {
                protocol: *protocol,
                method: key.clone(),
                self_type: receiver_ty,
                method_type_args,
            };
        }
        let mut type_args = self.prepend_receiver_type_args(receiver_ty, method_type_args);
        if let Some(mir_func) = self.ctx.module.functions.get(&method) {
            type_args.truncate(mir_func.type_params.len());
        }
        Callee::direct_with_args(method, type_args, None)
    }

    /// The type of stored field `idx` of `owner_ty`, with the owner's type
    /// arguments filled in.
    fn stored_field_ty(&mut self, owner_ty: TyId, idx: FieldIdx) -> Option<TyId> {
        let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(owner_ty) else {
            return None;
        };
        let type_args = type_args.clone();
        let def = self.ctx.module.structs.get(entity)?;
        let field_ty = def.fields.get(idx.index())?.ty;
        let mut subst = kestrel_mir::substitute::SubstMap::new();
        for (param, arg) in def.type_params.iter().zip(type_args) {
            subst.type_params.insert(param.entity, arg);
        }
        Some(kestrel_mir::substitute::substitute(
            &mut self.ctx.module.ty_arena,
            field_ty,
            &subst,
        ))
    }

    /// The receiver type a subscript on the stored field `name` of
    /// `owner_ty` dispatches on: the field's type, or its referent for a
    /// reference field. `None` when the field isn't stored.
    fn stored_receiver_field_ty(&mut self, owner_ty: TyId, name: &str) -> Option<TyId> {
        let MirTy::Named { entity, .. } = *self.ctx.module.ty_arena.get(owner_ty) else {
            return None;
        };
        let idx = self.ctx.resolve_field_idx(entity, name)?;
        let field_ty = self.stored_field_ty(owner_ty, idx)?;
        Some(match *self.ctx.module.ty_arena.get(field_ty) {
            MirTy::Ref { pointee, .. } => pointee,
            _ => field_ty,
        })
    }

    /// True when `receiver_expr` is exactly the enclosing init's `self` (the
    /// first body param) — i.e. a genuine `self.init(...)` delegation, not a
    /// same-named call on a field/local (`self.field.init(...)`, which lowers to
    /// a `Field` receiver, or `x.init(...)`, a different local). Guards
    /// `emit_delegation_propagation` against misfiring on non-delegations.
    fn is_delegation_self_receiver(&self, receiver_expr: HirExprId) -> bool {
        matches!(
            &self.hir.exprs[receiver_expr],
            HirExpr::Local(local, _) if self.hir.params.first() == Some(local)
        )
    }

    /// Lower the failure-propagating branch of a failable-init delegation (#144).
    /// `result` is the inner init's `Optional[()]` / `Result[(),E]` value; on the
    /// failure variant it already IS the outer init's failure value (same type),
    /// so the failure arm returns it after dropping any self fields the OUTER
    /// initialized before delegating (the inner already unwound its own). The
    /// success arm continues the body with `result` (`.Some`/`.Ok`).
    fn emit_delegation_propagation(
        &mut self,
        result: ValueId,
        result_ty: TyId,
        effect: InitEffect,
    ) -> ValueId {
        // Not the expected failable enum — leave the result as-is (defensive;
        // shouldn't occur for a resolved failable delegation).
        if !matches!(self.ctx.module.ty_arena.get(result_ty), MirTy::Named { .. }) {
            return result;
        }
        let Some((success_idx, failure_idx)) = self.ctx.effect_variant_idxs(&effect) else {
            return result;
        };

        let disc = self.emit_discriminant(result);

        // Branch region — thread all live owned values (incl. `result`) through
        // both arms. No merge: the failure arm returns, the success arm becomes
        // the continuation block.
        let saved_tracker = self.tracker.clone();
        self.tracker = super::LiveTracker::from_live(&self.all_live_tracked());
        let live_vals = self.tracker.values();
        let descs = self.tracker.descs();
        let (success_block, success_params) = self.new_block_with_params(&descs);
        let (failure_block, failure_params) = self.new_block_with_params(&descs);

        self.emit_switch(
            disc,
            vec![
                SwitchArm {
                    pattern: SwitchCase::Variant(success_idx),
                    target: success_block,
                    args: live_vals.clone(),
                },
                SwitchArm {
                    pattern: SwitchCase::Variant(failure_idx),
                    target: failure_block,
                    args: live_vals.clone(),
                },
            ],
        );

        let snapshot = self.snapshot_scope();
        let result_pos = live_vals.iter().position(|&v| v == result);

        // -- Failure: `result` is the failure value; mirror a failure `return`. --
        self.switch_to(failure_block);
        self.rebind_scope_values(&live_vals, &failure_params);
        let rebound_fail = result_pos.map(|p| failure_params[p]).unwrap_or(result);
        let ret_val = self.prepare_return_value(rebound_fail);
        let ret_val = self.emit_init_partial_drops(ret_val);
        self.drain_deferred_borrows();
        self.destroy_scopes_to_depth(0, &[ret_val]);
        // A guarded destroy in the exit renames threaded values.
        let ret_val = self.resolve_value(ret_val);
        self.emit_ret(ret_val);

        // -- Success: continue the body with `result` (.Some/.Ok). --
        self.restore_scope(&snapshot);
        self.switch_to(success_block);
        self.rebind_scope_values(&live_vals, &success_params);
        let rebound_ok = result_pos.map(|p| success_params[p]).unwrap_or(result);
        self.tracker = saved_tracker;
        self.tracker.rebind(&live_vals, &success_params);
        rebound_ok
    }

    fn rewrite_field_subscript(
        &mut self,
        receiver_expr: HirExprId,
        receiver_ty: TyId,
        mut call_args: Vec<CallArg>,
        field_entity: Entity,
        field_name: &str,
        receiver_convention: ParamConvention,
    ) -> (TyId, Vec<CallArg>) {
        let recv_entity = match self.ctx.module.ty_arena.get(receiver_ty) {
            MirTy::Named { entity, .. } => *entity,
            // A generic receiver (`h.item(1)`, `H: Holder`) has no stored
            // fields: a place requirement lends through its accessor, and a
            // where-clause equality (`H.Item = Array[Int64]`) names the
            // concrete type the subscript dispatches on.
            _ if !call_args.is_empty()
                && self
                    .ctx
                    .find_ref_accessor_child(field_entity, false)
                    .is_some() =>
            {
                let old_receiver = call_args.remove(0);
                let (field_arg, field_ty) = self.computed_prefix_receiver(
                    old_receiver,
                    receiver_ty,
                    field_entity,
                    receiver_convention,
                );
                call_args.insert(0, field_arg);
                return (field_ty, call_args);
            },
            _ => return (receiver_ty, call_args),
        };

        // Stored field: extract the field value and use it as the receiver
        if let Some(field_idx) = self.ctx.resolve_field_idx(recv_entity, field_name) {
            let Some(field_ty) = self.stored_field_ty(receiver_ty, field_idx) else {
                return (receiver_ty, call_args);
            };

            // A stored REFERENCE field (`let base: &Array[T]`) subscripted in
            // place (`s.base(i)`): the receiver is the referent, not the
            // field's own slot. Load the stored address via the ref-slot
            // extract and dispatch on the POINTEE type — the solver already
            // peeled the receiver (`solve_member`'s transparent-place peel),
            // so the witness must be keyed on `T`, never `&T`.
            if !call_args.is_empty()
                && let MirTy::Ref { pointee, .. } = *self.ctx.module.ty_arena.get(field_ty)
            {
                // Extract from the receiver borrow itself: its source may be
                // a stack ADDRESS (`begin_borrow_addr` of a local), which is
                // not a struct value to extract from.
                let old_receiver = call_args[0].value;
                let view = self.emit_struct_extract(old_receiver, field_idx, field_ty);
                call_args[0] = CallArg {
                    value: view,
                    convention: receiver_convention,
                };
                return (pointee, call_args);
            }

            if !call_args.is_empty() {
                // A mutating receiver (`modifying get`) on an observed field
                // mutates a writeback slot; the observer setter stores it
                // back when the call's writebacks drain.
                if receiver_convention == ParamConvention::MutBorrow
                    && let Some(slot) =
                        self.observed_field_slot(receiver_expr, recv_entity, field_name, field_ty)
                {
                    let old_receiver = call_args[0].value;
                    if self.body.value(old_receiver).borrow_source.is_some() {
                        self.emit_end_borrow(old_receiver);
                    }
                    call_args[0] = CallArg {
                        value: self.lend_writeback_slot(slot, field_ty),
                        convention: receiver_convention,
                    };
                    return (field_ty, call_args);
                }
                // Borrow-like receiver (subscript get/set): borrow the field
                // IN PLACE via its address when the base is addressable
                // (a var / field chain). `emit_struct_extract` would yield a
                // @guaranteed *value* that the callee — which takes self by
                // address — must spill to memory, and for a non-trivial element
                // type (e.g. `Array[String]`) that spill is a clone that
                // bitwise-aliases heap elements and then over-releases them
                // (corrupting `bag.items(i)` on a struct field). The address
                // path mirrors how `bag.field.prop` (e.g. `.count`) is lowered.
                // A receiver that is already a writeback slot (`o.pos.c(5)`
                // with `pos` observed): project into that slot.
                let old_receiver = call_args[0].value;
                if receiver_convention == ParamConvention::MutBorrow
                    && let Some(borrow) =
                        self.relend_lent_field(old_receiver, receiver_ty, field_idx, field_ty)
                {
                    call_args[0] = CallArg {
                        value: borrow,
                        convention: receiver_convention,
                    };
                    return (field_ty, call_args);
                }
                let wb_mark = self.pending_writebacks.len();
                let base_addr = match receiver_convention {
                    ParamConvention::Borrow => {
                        self.field_addr_chain(receiver_expr, crate::body::place::Access::Read)
                    },
                    ParamConvention::MutBorrow => self.write_place_addr(receiver_expr),
                    _ => None,
                };
                if let Some(base_addr) = base_addr {
                    if self.body.value(old_receiver).borrow_source.is_some() {
                        self.emit_end_borrow(old_receiver);
                    }
                    let faddr = self.emit_field_addr(base_addr, receiver_ty, field_idx);
                    let borrow = if receiver_convention == ParamConvention::MutBorrow {
                        self.mut_borrow_write_addr(faddr, field_ty, wb_mark)
                    } else {
                        self.emit_begin_borrow_addr(faddr, field_ty)
                    };
                    call_args[0] = CallArg {
                        value: borrow,
                        convention: receiver_convention,
                    };
                    return (field_ty, call_args);
                }
                // Fallback (non-addressable base, e.g. `makeBag().items(i)`):
                // extract the field value and use it as the receiver.
                let old_receiver = call_args[0].value;
                // If the old receiver is a borrow, end it, get the source, extract, re-borrow
                if let Some(source) = self.body.value(old_receiver).borrow_source {
                    self.emit_end_borrow(old_receiver);
                    let field_val = self.emit_struct_extract(source, field_idx, field_ty);
                    let field_arg = self.prepare_call_arg(field_val, receiver_convention);
                    call_args[0] = field_arg;
                } else {
                    let field_val = self.emit_struct_extract(old_receiver, field_idx, field_ty);
                    let field_arg = self.prepare_call_arg(field_val, receiver_convention);
                    call_args[0] = field_arg;
                }
                return (field_ty, call_args);
            }
            return (receiver_ty, call_args);
        }

        // Computed property: call the getter
        if self.ctx.world.get::<Gettable>(field_entity).is_some() {
            let old_receiver = call_args.remove(0);
            let (field_arg, field_ty) = self.computed_prefix_receiver(
                old_receiver,
                receiver_ty,
                field_entity,
                receiver_convention,
            );
            call_args.insert(0, field_arg);
            return (field_ty, call_args);
        }

        (receiver_ty, call_args)
    }

    pub fn lower_protocol_call_expr(
        &mut self,
        expr_id: HirExprId,
        receiver_expr: HirExprId,
        protocol: Entity,
        requirement: Option<Entity>,
        method_name: &str,
        _hir_type_args: Option<&[HirTy]>,
        args: &[HirCallArg],
    ) -> ValueId {
        // A `for` loop over an Iterator: no `iter()` call — the iterable is
        // consumed as the loop's iterator (inference decided; the move checker
        // records the same consume).
        if self
            .typed
            .as_ref()
            .is_some_and(|t| t.direct_iterators.contains(&expr_id))
        {
            return self.lower_expr(receiver_expr);
        }
        let mut receiver_ty = self.resolve_expr_type(receiver_expr);
        let result_ty = self.resolve_expr_type(expr_id);
        // `xs.first() ?? 0`: the operator works on the copied-out `Optional[T]`.
        if self.decays_optional_ref(receiver_expr) {
            receiver_ty = self.decayed_optional_ty(receiver_ty);
        }

        self.ctx.register_name(protocol);
        let method_type_args = self.resolve_type_args(expr_id);
        let (method_key, method_entity) =
            self.protocol_call_target(requirement, protocol, method_name, args);

        let conventions = self.collect_witness_conventions(protocol, &method_key);

        // Writebacks pushed by THIS call's arg prep (accessor-place receiver,
        // `x(i) += v`) drain right after the call — watermark-scoped so a
        // nested call in a sibling arg can't steal them.
        let wb_mark = self.pending_writebacks.len();
        let recv_conv = conventions
            .first()
            .copied()
            .unwrap_or(ParamConvention::Borrow);
        // Before the receiver opens its borrow (H12: `x.mutate({ x })`).
        let arg_convs = self.explicit_arg_conventions(args, method_entity, &conventions, 1);
        self.prepare_closure_arg_snapshots(Some((receiver_expr, recv_conv)), args, &arg_convs);
        let receiver_arg = self.prepare_call_arg_for_expr(receiver_expr, recv_conv);
        let mut call_args = vec![receiver_arg];
        let callee = Callee::Witness {
            protocol,
            method: method_key,
            self_type: receiver_ty,
            method_type_args: method_type_args.clone(),
        };
        // Bind+fill against the concrete method entity when known (so defaults can
        // be skipped anywhere); otherwise fall back to positional source order.
        if let Some(method_entity) = method_entity {
            let subst = self.callee_subst(method_entity, &callee);
            call_args.extend(self.lower_call_args_bound(
                args,
                method_entity,
                &conventions,
                1,
                &method_type_args,
                &subst,
            ));
        } else {
            call_args.extend(self.lower_call_args(args, &conventions, 1));
        }

        let result = self.emit_call_for_expr(expr_id, callee, call_args, result_ty);
        self.drain_writebacks(wb_mark);
        result
    }

    fn emit_resolved_call(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        args: &[HirCallArg],
    ) -> ValueId {
        let result_ty = self.resolve_expr_type(expr_id);

        // When the callee is ITSELF a call/method-call (`s.mk()()`, `fs(0)()`,
        // `p(0)()`), its result is a closure VALUE to be invoked indirectly. The
        // resolution recorded on that inner call is the INNER call's own callee
        // (the method `mk`, the `Slice.subscript`, the user `subscript`), NOT the
        // value the outer `()` calls — so the `callee_expr` resolution fallback
        // below must skip it, or the outer call re-dispatches to the inner
        // callee (#175 re-calls the method with the closure as self; #176
        // emits a Slice/user subscript witness on the FuncThick) (#175/#176).
        let callee_is_call = self.callee_is_call_result(callee_expr);
        let entity = if let Some(&resolved) = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id))
        {
            resolved
        } else if let Some(&resolved) = self
            .typed
            .as_ref()
            .filter(|_| !callee_is_call)
            .and_then(|t| t.resolutions.get(&callee_expr))
        {
            resolved
        } else if let HirExpr::Def(e, _, _) = &self.hir.exprs[callee_expr] {
            *e
        } else if let HirExpr::OverloadSet { candidates, .. } = &self.hir.exprs[callee_expr] {
            match candidates.first() {
                Some(&e) => e,
                None => {
                    return self
                        .emit_lowering_gap(expr_id, "could not resolve the callee of this call");
                },
            }
        } else {
            return self.lower_indirect_call(expr_id, callee_expr, args);
        };

        // Stage 1.5 read-provider routing: a subscript with a `ref { … }`
        // accessor serves READS through the accessor child (the parent may
        // be bodyless for pure-ref subscripts). Write/RMW operations never
        // reach this path — they route in the setter-assign / accessor-place
        // lowerings.
        let entity = if matches!(
            self.ctx.world.get::<NodeKind>(entity),
            Some(NodeKind::Subscript)
        ) {
            self.read_place_provider(entity, expr_id).unwrap_or(entity)
        } else {
            entity
        };

        self.ctx.register_name(entity);

        let entity_kind = self.ctx.world.get::<NodeKind>(entity).cloned();
        let has_callable = self.ctx.world.get::<Callable>(entity).is_some();
        if matches!(entity_kind, Some(NodeKind::Field)) && !has_callable {
            return self.lower_indirect_call(expr_id, callee_expr, args);
        }
        if !has_callable
            && !matches!(
                entity_kind,
                Some(
                    NodeKind::Struct
                        | NodeKind::Enum
                        | NodeKind::Protocol
                        | NodeKind::Initializer
                        | NodeKind::Function
                )
            )
        {
            return self.lower_indirect_call(expr_id, callee_expr, args);
        }

        let is_init = self.is_init_function(entity).is_some();
        let type_args = self.resolve_call_type_args(expr_id, callee_expr, entity, is_init);

        if is_init {
            return self.emit_init_call(entity, type_args, args, result_ty);
        }

        if self.is_struct_entity(entity) {
            return self.emit_struct_construct(entity, args, result_ty);
        }

        let has_receiver = self
            .ctx
            .world
            .get::<Callable>(entity)
            .is_some_and(|c| c.receiver.is_some());

        // The callee takes the type args; the arguments are lowered after.
        let instantiation = type_args.clone();

        // Resolve conventions and build callee before lowering args
        let (conventions, callee) = if let Some(protocol) = self.ctx.is_protocol_method(entity) {
            self.ctx.register_name(protocol);
            let key = self.ctx.witness_method_key(entity);
            let convs = self.collect_witness_conventions(protocol, &key);
            let self_type = if key.name == "init" {
                result_ty
            } else if self.ctx.world.get::<Static>(entity).is_some() {
                // `Self.staticReq()` inside a protocol-extension default body
                // collapses to a bare `Def(requirement)` with no receiver
                // expression, so the base type is lost. The witness self_type
                // is the protocol's `Self` (a TypeParam that mono substitutes
                // to the conformer) — NOT `resolve_expr_type(callee_expr)`,
                // which yields the requirement's *function* type and leaves the
                // witness unresolvable at mono (#146).
                // In a default argument, `Self` is the outer callee's.
                let self_type = crate::ty::build_self_type(self.ctx, protocol);
                self.subst_default_arg_ty(self_type)
            } else {
                self.resolve_expr_type(callee_expr)
            };
            let callee = Callee::Witness {
                protocol,
                method: key,
                self_type,
                method_type_args: type_args,
            };
            (convs, callee)
        } else {
            let convs = self.collect_conventions(entity);
            let callee = if has_receiver {
                // A subscript call peeled through `Indirection` (`v(1)` where
                // only `v`'s target declares the subscript) dispatches on the
                // pointee, so its type args come from the pointee's type.
                let receiver_ty = match self.indirection_peels_of(expr_id) {
                    Some(peels) => lower_resolved_ty(self.ctx, &peels.last().unwrap().target),
                    None => self.resolve_expr_type(callee_expr),
                };
                let mut ta = self.prepend_receiver_type_args(receiver_ty, type_args);
                if let Some(mir_func) = self.ctx.module.functions.get(&entity) {
                    ta.truncate(mir_func.type_params.len());
                }
                Callee::direct_with_args(entity, ta, None)
            } else {
                Callee::direct_with_args(entity, type_args, None)
            };
            (convs, callee)
        };

        // Writebacks pushed by THIS call's arg prep drain right after the
        // call — watermark-scoped.
        let wb_mark = self.pending_writebacks.len();
        let conv_offset = if has_receiver { 1 } else { 0 };
        let subst = self.callee_subst(entity, &callee);
        let mut call_args = self.lower_call_args_bound(
            args,
            entity,
            &conventions,
            conv_offset,
            &instantiation,
            &subst,
        );
        if has_receiver {
            let recv_conv = conventions
                .first()
                .copied()
                .unwrap_or(ParamConvention::Borrow);
            let (receiver_arg, _) = self.member_receiver_arg(expr_id, callee_expr, recv_conv);
            call_args.insert(0, receiver_arg);
        }

        // Defaults are already filled by `lower_call_args_bound` above.
        let result = self.emit_call_for_expr(expr_id, callee, call_args, result_ty);
        self.drain_writebacks(wb_mark);
        result
    }

    fn try_enum_construct(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        args: &[HirCallArg],
    ) -> Option<ValueId> {
        let entity = match &self.hir.exprs[callee_expr] {
            HirExpr::Def(e, _, _) => *e,
            _ => return None,
        };
        if self.ctx.world.get::<NodeKind>(entity) != Some(&NodeKind::EnumCase) {
            return None;
        }

        let result_ty = self.resolve_enum_case_type(expr_id, callee_expr, entity);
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

        Some(self.emit_enum_construct(result_ty, variant_idx, args))
    }

    /// Lower an enum case's payload and build the case.
    pub(crate) fn emit_enum_construct(
        &mut self,
        enum_ty: TyId,
        variant: VariantIdx,
        args: &[HirCallArg],
    ) -> ValueId {
        let slot_tys = self.enum_variant_payload_tys(enum_ty, variant);
        let payload = args
            .iter()
            .enumerate()
            .map(|(i, arg)| self.lower_slot_value(arg.value, slot_tys.get(i).copied()))
            .collect();
        self.emit_enum_variant(enum_ty, variant, payload)
    }

    fn emit_struct_construct(
        &mut self,
        struct_entity: Entity,
        args: &[HirCallArg],
        result_ty: TyId,
    ) -> ValueId {
        // Bind labeled arguments by NAME. Position-only binding made any
        // disagreement between the memberwise-init roster (type-infer) and the
        // MIR layout a silent wrong-slot write — that was F3. An unknown label
        // must ICE rather than fall back to position: falling back is precisely
        // the behaviour that hid the divergence.
        //
        // A struct missing from `module.structs` never reached the items phase,
        // so there is no roster to check against; those stay positional.
        let known_struct = self.ctx.module.structs.contains_key(&struct_entity);
        let slot_tys = self.struct_field_tys(result_ty);
        let fields: Vec<(FieldIdx, ValueId)> = args
            .iter()
            .enumerate()
            .map(|(i, arg)| {
                let idx = match (&arg.label, known_struct) {
                    (Some(label), true) => self
                        .ctx
                        .resolve_field_idx(struct_entity, label)
                        .unwrap_or_else(|| {
                            panic!(
                                "ICE: struct {struct_entity:?} has no field '{label}' \
                                 (argument {i}); the memberwise-init roster and the MIR \
                                 layout disagree"
                            )
                        }),
                    _ => FieldIdx::new(i),
                };
                let slot_ty = slot_tys.get(idx.index()).copied();
                (idx, self.lower_slot_value(arg.value, slot_ty))
            })
            .collect();
        // `lazy var` caches are never arguments: they start empty. A
        // defaulted field left out of the call (`S(a: 1)` for `var b = 3`)
        // gets its default, lowered inline as an explicit init does.
        let mut fields = fields;
        if known_struct {
            let defaults = self.field_default_values_except(result_ty, &fields);
            fields.extend(defaults);
            fields.extend(self.empty_lazy_caches(result_ty));
        }

        self.emit_struct(result_ty, fields)
    }

    pub(crate) fn emit_init_call(
        &mut self,
        entity: Entity,
        type_args: Vec<TyId>,
        args: &[HirCallArg],
        result_ty: TyId,
    ) -> ValueId {
        let init_effect = self.ctx.world.get::<InitEffect>(entity).cloned();
        if let Some(init_effect) = init_effect {
            return self.emit_failable_init_call(entity, type_args, args, result_ty, init_effect);
        }
        let instantiation = type_args.clone();

        let ptr_ty = self.ctx.module.ty_arena.pointer(result_ty);
        let one = self.emit_literal(Immediate::i64(1));
        let self_addr = self.emit_op1(kestrel_mir::Op::StackAlloc(result_ty), one, ptr_ty);

        let (conventions, callee) = if let Some(protocol) = self.ctx.is_protocol_method(entity) {
            self.ctx.register_name(protocol);
            let key = self.ctx.witness_method_key(entity);
            let convs = self.collect_witness_conventions(protocol, &key);
            let callee = Callee::Witness {
                protocol,
                method: key,
                self_type: result_ty,
                method_type_args: type_args,
            };
            (convs, callee)
        } else {
            let convs = self.collect_conventions(entity);
            let callee = Callee::direct_with_args(entity, type_args, None);
            (convs, callee)
        };

        // Self arg is the stack-allocated output pointer (always MutBorrow).
        let mut call_args = vec![CallArg {
            value: self_addr,
            convention: ParamConvention::MutBorrow,
        }];
        let subst = self.callee_subst(entity, &callee);
        call_args.extend(self.lower_call_args_bound(
            args,
            entity,
            &conventions,
            1,
            &instantiation,
            &subst,
        ));

        self.root_init_self(self_addr, &call_args, result_ty);
        self.emit_call_void(callee, call_args);
        let ownership = self.ownership_for(result_ty);
        if ownership == Ownership::Owned {
            self.emit_take(self_addr, result_ty)
        } else {
            self.emit_load(self_addr, result_ty)
        }
    }

    /// An init may keep any reference it is given in the `self` it builds, so
    /// the slot (and the value read out of it) points at what the arguments
    /// after `self` do, as a call's ref-carrying result does.
    fn root_init_self(&mut self, self_addr: ValueId, call_args: &[CallArg], self_ty: TyId) {
        let args: Vec<CallArg> = call_args[1..]
            .iter()
            .map(|a| CallArg {
                value: self.resolve_value(a.value),
                ..a.clone()
            })
            .collect();
        if let Some(root) = self.carried_root(&args, self_ty) {
            self.stamp_root(self_addr, root);
        }
    }

    /// Failable/throwing init: the init body writes fields into `self` and
    /// returns `Optional[()]` or `Result[(), E]`. The call site unwraps
    /// `Optional[T]` → allocates `Pointer[T]`, calls the init, then branches
    /// on the return discriminant to wrap the result.
    fn emit_failable_init_call(
        &mut self,
        entity: Entity,
        type_args: Vec<TyId>,
        args: &[HirCallArg],
        result_ty: TyId,
        effect: InitEffect,
    ) -> ValueId {
        let instantiation = type_args.clone();
        // result_ty is Optional[T] or Result[T, E]. Extract inner struct type.
        // result_ty is Optional[T] or Result[T, E]; T is its first arg.
        let (enum_entity, inner_ty) = match self.ctx.module.ty_arena.get(result_ty) {
            MirTy::Named { entity, type_args } if !type_args.is_empty() => (*entity, type_args[0]),
            _ => panic!("effectful init result_ty must be Optional[T] or Result[T, E]"),
        };

        // Allocate self as Pointer[T], not Pointer[Optional[T]]
        let ptr_ty = self.ctx.module.ty_arena.pointer(inner_ty);
        let one = self.emit_literal(Immediate::i64(1));
        let self_addr = self.emit_op1(kestrel_mir::Op::StackAlloc(inner_ty), one, ptr_ty);

        // Build the init return type: Optional[()] or Result[(), E]
        let unit_ty = self.ctx.module.ty_arena.unit();
        let err_ty = match &effect {
            InitEffect::Throwing => match self.ctx.module.ty_arena.get(result_ty) {
                MirTy::Named { type_args, .. } if type_args.len() >= 2 => type_args[1],
                _ => unit_ty,
            },
            _ => unit_ty,
        };
        let init_ret_ty = match &effect {
            InitEffect::Failable => self.ctx.module.ty_arena.named(enum_entity, vec![unit_ty]),
            InitEffect::Throwing => self
                .ctx
                .module
                .ty_arena
                .named(enum_entity, vec![unit_ty, err_ty]),
        };

        let (conventions, callee) = if let Some(protocol) = self.ctx.is_protocol_method(entity) {
            self.ctx.register_name(protocol);
            let key = self.ctx.witness_method_key(entity);
            let convs = self.collect_witness_conventions(protocol, &key);
            let callee = Callee::Witness {
                protocol,
                method: key,
                self_type: inner_ty,
                method_type_args: type_args,
            };
            (convs, callee)
        } else {
            let convs = self.collect_conventions(entity);
            let callee = Callee::direct_with_args(entity, type_args, None);
            (convs, callee)
        };

        let mut call_args = vec![CallArg {
            value: self_addr,
            convention: ParamConvention::MutBorrow,
        }];
        let subst = self.callee_subst(entity, &callee);
        call_args.extend(self.lower_call_args_bound(
            args,
            entity,
            &conventions,
            1,
            &instantiation,
            &subst,
        ));

        // Call returns Optional[()] or Result[(), E]
        self.root_init_self(self_addr, &call_args, inner_ty);
        let init_ret = self.emit_call_returning(callee, call_args, init_ret_ty);

        // Resolve variant indices by the cases' builtin tags.
        let (success_idx, failure_idx) = self
            .ctx
            .effect_variant_idxs(&effect)
            .expect("effectful init needs std's tagged Optional/Result cases");

        // Extract discriminant as I32 for switching (same pattern as match lowering)
        let disc = self.emit_discriminant(init_ret);

        // Set up branching region — thread live values through both arms
        let saved_tracker = self.tracker.clone();
        self.tracker = super::LiveTracker::from_live(&self.all_live_tracked());
        let live_vals = self.tracker.values();
        let descs = self.tracker.descs();

        let result_ownership = self.ownership_for(result_ty);
        let mut merge_descs: Vec<(TyId, Ownership)> = vec![(result_ty, result_ownership)];
        merge_descs.extend(&descs);
        let (success_block, success_params) = self.new_block_with_params(&descs);
        let (failure_block, failure_params) = self.new_block_with_params(&descs);
        let (merge_block, merge_param_vals) = self.new_block_with_params(&merge_descs);

        self.emit_switch(
            disc,
            vec![
                SwitchArm {
                    pattern: SwitchCase::Variant(success_idx),
                    target: success_block,
                    args: live_vals.clone(),
                },
                SwitchArm {
                    pattern: SwitchCase::Variant(failure_idx),
                    target: failure_block,
                    args: live_vals.clone(),
                },
            ],
        );

        let snapshot = self.snapshot_scope();

        // Find positions in live_vals so we can use rebound versions after branch
        let self_addr_pos = live_vals.iter().position(|&v| v == self_addr);
        let init_ret_pos = live_vals.iter().position(|&v| v == init_ret);

        // -- Success: take self from the pointer, wrap in Some/Ok --
        self.switch_to(success_block);
        self.rebind_scope_values(&live_vals, &success_params);
        let rebound_self_addr = self_addr_pos
            .map(|pos| success_params[pos])
            .unwrap_or(self_addr);
        let self_val = self.emit_take(rebound_self_addr, inner_ty);
        let wrapped = self.emit_enum_variant(result_ty, success_idx, vec![self_val]);
        let tracker_vals = self.tracker.values();
        let mut args = vec![wrapped];
        args.extend(&tracker_vals);
        self.emit_jump(merge_block, args);

        // -- Failure: emit None/Err, destroy the uninitialized self allocation --
        self.restore_scope(&snapshot);
        self.switch_to(failure_block);
        self.rebind_scope_values(&live_vals, &failure_params);
        let none_val = if matches!(effect, InitEffect::Failable) {
            self.emit_enum_variant(result_ty, failure_idx, vec![])
        } else {
            // Throwing: extract error payload from init_ret and re-wrap as Result[T, E]
            let rebound_init_ret = init_ret_pos
                .map(|pos| failure_params[pos])
                .unwrap_or(init_ret);
            let error_payload =
                self.emit_enum_payload(rebound_init_ret, failure_idx, FieldIdx::new(0), err_ty);
            self.emit_enum_variant(result_ty, failure_idx, vec![error_payload])
        };
        let tracker_vals = self.tracker.values();
        let mut args = vec![none_val];
        args.extend(&tracker_vals);
        self.emit_jump(merge_block, args);

        // -- Merge --
        self.restore_scope(&snapshot);
        self.switch_to(merge_block);
        let merge_live = &merge_param_vals[1..];
        self.rebind_scope_values(&live_vals, merge_live);
        let result_param = merge_param_vals[0];
        if result_ownership == Ownership::Owned {
            self.track_owned(result_param);
        }

        self.tracker = saved_tracker;
        self.tracker.rebind(&live_vals, merge_live);
        result_param
    }

    /// How to call a function VALUE of type `ty`: a thin code pointer, a
    /// closure, or a C function address (called with the C ABI).
    fn value_callee(&self, ty: TyId, val: ValueId) -> Callee {
        match self.ctx.module.ty_arena.get(ty) {
            MirTy::FuncThin { .. } => Callee::Thin(val),
            MirTy::FuncC { .. } => Callee::C(val),
            _ => Callee::Thick(val),
        }
    }

    /// Arguments of a call through a function value of type `ty`. A C
    /// function takes its params by their own conventions (by value, or a
    /// pointer for `&T`); Kestrel function values borrow every argument.
    fn lower_value_call_args(&mut self, ty: TyId, args: &[HirCallArg]) -> Vec<CallArg> {
        let MirTy::FuncC { params, .. } = self.ctx.module.ty_arena.get(ty) else {
            return self.lower_call_args_default(args);
        };
        let convs: Vec<ParamConvention> = params.iter().map(|(_, c)| *c).collect();
        self.lower_call_args(args, &convs, 0)
    }

    fn lower_indirect_call(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        args: &[HirCallArg],
    ) -> ValueId {
        let callee_ty = self.resolve_expr_type(callee_expr);
        let callee_val = self.lower_callee_value(callee_expr);
        let result_ty = self.resolve_expr_type(expr_id);

        // Read the callee's per-param conventions from its function type. Only a
        // `MutBorrow` param changes behavior (it must receive a by-reference
        // arg via the mut-borrow machinery); every other param keeps the
        // pre-#106 indirect-call default of `Borrow`.
        let convs: Vec<ParamConvention> = match self.ctx.module.ty_arena.get(callee_ty) {
            MirTy::FuncThick { params, .. } | MirTy::FuncThin { params, .. } => {
                params.iter().map(|(_, c)| *c).collect()
            },
            _ => Vec::new(),
        };
        let call_args = if matches!(self.ctx.module.ty_arena.get(callee_ty), MirTy::FuncC { .. }) {
            self.lower_value_call_args(callee_ty, args)
        } else if convs.contains(&ParamConvention::MutBorrow) {
            let mapped: Vec<ParamConvention> = convs
                .iter()
                .map(|c| {
                    if *c == ParamConvention::MutBorrow {
                        ParamConvention::MutBorrow
                    } else {
                        ParamConvention::Borrow
                    }
                })
                .collect();
            self.lower_call_args(args, &mapped, 0)
        } else {
            self.lower_call_args_default(args)
        };

        let callee = self.value_callee(callee_ty, callee_val);

        self.emit_call_returning(callee, call_args, result_ty)
    }

    /// Lower a call's callee to its value. A call reads (does not consume) its
    /// callee, so a non-var local — e.g. a captured closure called more than
    /// once — is used directly rather than moved/copied. The callee value is
    /// not an OSSA operand of `Call`, so leaving it @owned and live is correct:
    /// it is dropped once at scope exit. A frame-view closure is POD, so a
    /// value loaded here needs no release either.
    fn lower_callee_value(&mut self, callee_expr: HirExprId) -> ValueId {
        if let HirExpr::Local(hir_local, _) = &self.hir.exprs[callee_expr]
            && !self.is_var_local(hir_local)
        {
            return self.map_local(*hir_local);
        }
        self.lower_expr(callee_expr)
    }

    /// Whether `callee_expr` is itself a call whose RESULT is the value the
    /// outer `()` invokes: `s.mk()()`, `fs(0)()`, and desugared operator
    /// calls such as `f!(2)` (a `forceUnwrap` protocol call, behind its
    /// `Sugar` wrapper). Its recorded resolution is the inner call's callee,
    /// never what the outer call dispatches to.
    fn callee_is_call_result(&self, callee_expr: HirExprId) -> bool {
        kestrel_type_infer::mutating_use::is_call(&self.hir, callee_expr)
    }

    fn resolve_callee_entity_from_expr(&self, callee_expr: HirExprId) -> Option<Entity> {
        // A call/method-call callee_expr produces a closure VALUE — its
        // resolution is the inner call's own callee, not an entity the outer
        // call dispatches to. Don't surface it (mirrors emit_resolved_call).
        if !self.callee_is_call_result(callee_expr)
            && let Some(&resolved) = self
                .typed
                .as_ref()
                .and_then(|t| t.resolutions.get(&callee_expr))
        {
            return Some(resolved);
        }
        match &self.hir.exprs[callee_expr] {
            HirExpr::Def(e, _, _) => Some(*e),
            _ => None,
        }
    }

    fn is_struct_entity(&self, entity: Entity) -> bool {
        self.ctx.world.get::<NodeKind>(entity) == Some(&NodeKind::Struct)
    }

    fn resolve_enum_case_type(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        case_entity: Entity,
    ) -> TyId {
        let inferred = self.resolve_expr_type(expr_id);
        match self.ctx.module.ty_arena.get(inferred).clone() {
            MirTy::Named { type_args, .. } if type_args.is_empty() => {
                let parent =
                    self.ctx.world.parent_of(case_entity).unwrap_or_else(|| {
                        panic!("ICE: enum case {:?} has no parent", case_entity)
                    });
                let is_generic = self
                    .ctx
                    .world
                    .get::<kestrel_ast_builder::TypeParams>(parent)
                    .is_some_and(|tp| !tp.0.is_empty());
                if is_generic {
                    let type_args = self.resolve_type_args(callee_expr);
                    if !type_args.is_empty() {
                        self.ctx.register_name(parent);
                        return self.ctx.module.ty_arena.named(parent, type_args);
                    }
                }
                inferred
            },
            MirTy::Error => {
                if let Some(parent) = self.ctx.world.parent_of(case_entity) {
                    self.ctx.register_name(parent);
                    let type_args = self.resolve_type_args(callee_expr);
                    self.ctx.module.ty_arena.named(parent, type_args)
                } else {
                    inferred
                }
            },
            _ => inferred,
        }
    }
}

/// A call receiver reached through `Indirection` peels.
struct PeeledReceiver {
    arg: CallArg,
    /// The pointee type: the receiver type the callee resolves against.
    ty: TyId,
    /// The owned box a consuming existential call gives up afterwards, and
    /// its borrow.
    consumed_box: Option<(ValueId, ValueId)>,
}
