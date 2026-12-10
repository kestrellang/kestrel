//! An erased closure lent as a frame view: the "borrow" cell of the closure
//! coercion grid (docs/plans/closure-types/closure-types-design.md,
//! "Coercions"). `any (A) -> R` passed where `(A) -> R` is expected becomes a
//! view closure whose one capture is the handle's frame address; its call
//! function peels the box and calls the handle's calling requirement through
//! the function table, like `f.call((a,))`.
//!
//! One thunk and environment struct per lending site. Both are generic over
//! the type params the handle's type mentions, so a generic body lends its
//! `any (T) -> U` without a monomorphic copy.

use std::sync::Arc;

use kestrel_hecs::Entity;
use kestrel_hir::Builtin;
use kestrel_hir::body::HirBody;
use kestrel_mir::callee::Callee;
use kestrel_mir::inst::CallArg;
use kestrel_mir::item::struct_def::{FieldDef, StructDef};
use kestrel_mir::item::{FunctionDef, FunctionKind, ParamDef, TypeParamDef};
use kestrel_mir::value::{Ownership, RootProvenance, ValueDef};
use kestrel_mir::{FieldIdx, MirTy, ParamConvention, TyId, ValueId};
use kestrel_type_infer::captures::ClosureCaptureMap;

use super::OssaBodyCtx;
use crate::existential::{box_peel, collect_type_params};

impl OssaBodyCtx<'_, '_> {
    /// Lend erased closure `handle` (of box type `box_ty`) as the view
    /// closure type `view_ty`. `None` when either type is not the expected
    /// shape; the caller keeps `handle`.
    pub(crate) fn emit_erased_view(
        &mut self,
        handle: ValueId,
        box_ty: TyId,
        view_ty: TyId,
    ) -> Option<ValueId> {
        let MirTy::FuncThick { params, ret, .. } = self.ctx.module.ty_arena.get(view_ty).clone()
        else {
            return None;
        };
        let requirement = self.erased_call_requirement(box_ty)?;
        let mut tps = Vec::new();
        collect_type_params(&self.ctx.module.ty_arena, box_ty, &mut tps);
        for &(p, _) in &params {
            collect_type_params(&self.ctx.module.ty_arena, p, &mut tps);
        }
        collect_type_params(&self.ctx.module.ty_arena, ret, &mut tps);
        let type_args: Vec<TyId> = tps
            .iter()
            .map(|&p| self.ctx.intern(MirTy::TypeParam(p)))
            .collect();

        // The environment: one `Pointer[B]` into this frame.
        let env_entity = self.ctx.next_synthetic_entity();
        let name = format!("{}.__erased_view", self.ctx.register_name(requirement));
        self.ctx
            .module
            .register_name(env_entity, format!("{name}.env"));
        let type_params: Vec<TypeParamDef> = tps
            .iter()
            .map(|&p| {
                TypeParamDef::new(
                    p,
                    self.ctx
                        .module
                        .entity_names
                        .get(&p)
                        .cloned()
                        .unwrap_or_default(),
                )
            })
            .collect();
        let handle_ptr_ty = self.ctx.module.ty_arena.pointer(box_ty);
        let mut env_def = StructDef::new(env_entity, &format!("{name}.env"));
        env_def.type_params = type_params.clone();
        env_def.add_field(FieldDef::new("cap0".to_string(), handle_ptr_ty));
        self.ctx.module.add_struct(env_def);
        let env_named = self
            .ctx
            .module
            .ty_arena
            .named(env_entity, type_args.clone());

        let thunk = synthesize_thunk(
            self.ctx,
            &name,
            env_entity,
            env_named,
            type_params,
            box_ty,
            requirement,
            &params,
            ret,
        )?;

        let addr = self.anchor_value_in_slot(handle, box_ty);
        let callee = Callee::direct_with_args(thunk, type_args, None);
        Some(self.emit_apply_partial(callee, vec![addr], view_ty))
    }

    /// The calling requirement of the erased closure type `box_ty`
    /// (`B[rawany Callable…]`): `call`, or `callMutating` for `any mutating`.
    fn erased_call_requirement(&mut self, box_ty: TyId) -> Option<Entity> {
        let MirTy::Named { type_args, .. } = self.ctx.module.ty_arena.get(box_ty).clone() else {
            return None;
        };
        let raw = *type_args.first()?;
        let bounds = crate::existential::bounds_of(self.ctx, raw);
        let resolve = |ctx: &crate::LowerCtx, builtin| {
            ctx.query.query(kestrel_name_res::ResolveBuiltin {
                builtin,
                root: ctx.root,
            })
        };
        for (protocol, method) in [
            (Builtin::CallableProtocol, Builtin::CallableCallMethod),
            (
                Builtin::MutatingCallableProtocol,
                Builtin::MutatingCallableCallMethod,
            ),
        ] {
            if resolve(self.ctx, protocol).is_some_and(|p| bounds.contains(&p)) {
                return resolve(self.ctx, method);
            }
        }
        None
    }
}

/// `fn thunk(env: Pointer[Env], a0, …) -> R`: load the handle's address from
/// the environment, peel the box and call `requirement` with the arguments
/// packed into its `Args` tuple.
#[allow(clippy::too_many_arguments)]
fn synthesize_thunk(
    ctx: &mut crate::LowerCtx,
    name: &str,
    env_entity: Entity,
    env_named: TyId,
    type_params: Vec<TypeParamDef>,
    box_ty: TyId,
    requirement: Entity,
    params: &[(TyId, ParamConvention)],
    ret: TyId,
) -> Option<Entity> {
    let MirTy::Named {
        entity: boxed,
        type_args: box_args,
    } = ctx.module.ty_arena.get(box_ty).clone()
    else {
        return None;
    };
    let raw = *box_args.first()?;
    let protocol = ctx.world.parent_of(requirement)?;
    let receiver = ctx
        .world
        .get::<kestrel_ast_builder::Callable>(requirement)
        .and_then(|c| {
            c.receiver
                .as_ref()
                .map(crate::items::function_sig::receiver_convention)
        })
        .unwrap_or(ParamConvention::Borrow);
    let peel = box_peel(ctx, boxed, receiver == ParamConvention::MutBorrow)?;
    ctx.register_name(peel);
    ctx.register_name(protocol);

    let entity = ctx.next_synthetic_entity();
    ctx.module.register_name(entity, name.to_string());
    let env_ptr_ty = ctx.module.ty_arena.pointer(env_named);
    let mut func = FunctionDef::new(entity, name, ret);
    func.kind = FunctionKind::ClosureCall {
        env_struct: env_entity,
    };
    func.type_params = type_params;
    func.params
        .push(ParamDef::env("env", ValueId::new(0), env_ptr_ty));
    // Indirect calls pass every non-`mutating` argument by borrow.
    let convs: Vec<ParamConvention> = params
        .iter()
        .map(|&(_, c)| match c {
            ParamConvention::MutBorrow => ParamConvention::MutBorrow,
            _ => ParamConvention::Borrow,
        })
        .collect();
    for (i, (&(ty, _), &conv)) in params.iter().zip(&convs).enumerate() {
        func.params.push(ParamDef::new(
            &format!("a{i}"),
            ValueId::new(i + 1),
            ty,
            conv,
        ));
    }
    ctx.module.add_function(func);

    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut b = OssaBodyCtx::new(ctx, &empty, None, captures, entity, false);
    let entry = b.new_block();
    b.body.entry = entry;
    b.current_block = Some(entry);
    b.push_scope();
    b.body.param_count = 1 + params.len();
    let env = b
        .body
        .alloc_value(ValueDef::owned(env_ptr_ty).with_root(RootProvenance::Param(0)));
    let args: Vec<(ValueId, TyId, ParamConvention)> = params
        .iter()
        .zip(&convs)
        .enumerate()
        .map(|(i, (&(ty, _), &conv))| {
            let v = b.body.alloc_value(ValueDef {
                ty,
                ownership: Ownership::Guaranteed,
                borrow_source: None,
                root: RootProvenance::Param((i + 1) as u32),
                span: None,
            });
            (v, ty, conv)
        })
        .collect();

    // The handle, borrowed in place through the captured address.
    let handle_ptr_ty = b.ctx.module.ty_arena.pointer(box_ty);
    let env_borrow = b.emit_begin_borrow_addr(env, env_named);
    let field = b.emit_struct_extract(env_borrow, FieldIdx::new(0), handle_ptr_ty);
    let handle_addr = b.emit_copy_value(field);
    b.emit_end_borrow(env_borrow);
    let handle = b.emit_begin_borrow_addr(handle_addr, box_ty);
    let view = b.emit_call_returning(
        Callee::direct_with_args(peel, box_args, None),
        vec![CallArg {
            value: handle,
            convention: receiver,
        }],
        raw,
    );

    // The `Args` tuple owns its elements; a `mutating` one is the address.
    let elem_tys: Vec<TyId> = args
        .iter()
        .map(|&(_, ty, conv)| match conv {
            ParamConvention::MutBorrow => b.ctx.module.ty_arena.ref_ty(ty, true),
            _ => ty,
        })
        .collect();
    let elems: Vec<ValueId> = args
        .iter()
        .map(|&(v, _, conv)| match conv {
            ParamConvention::MutBorrow => v,
            _ => b.emit_copy_value(v),
        })
        .collect();
    let tuple_ty = b.ctx.module.ty_arena.tuple(elem_tys);
    let tuple = b.emit_tuple(tuple_ty, elems);
    let key = b.ctx.witness_method_key(requirement);
    let args_conv = b
        .collect_witness_conventions(protocol, &key)
        .get(1)
        .copied()
        .unwrap_or(ParamConvention::Consuming);
    let result = b.emit_dynamic_call(
        requirement,
        raw,
        vec![
            CallArg {
                value: view,
                convention: receiver,
            },
            CallArg {
                value: tuple,
                convention: args_conv,
            },
        ],
        ret,
    )?;
    // A borrowed `Args` tuple is still ours to drop.
    if args_conv != ParamConvention::Consuming {
        b.emit_destroy_value(tuple);
    }
    b.emit_end_borrow(handle);
    b.emit_destroy_value(handle_addr);
    b.emit_ret(result);
    let body = b.body;
    if let Some(f) = ctx.module.functions.get_mut(&entity) {
        f.body = Some(body);
    }
    Some(entity)
}
