//! Closure literals with their own type (closure-types design, PR 3).
//!
//! A literal headed for a `some` holder (a `some (A) -> R` parameter's
//! generic, a `some` closure return) is typed by inference as
//! `ResolvedTy::Closure`: a type of its own, not a function view. Its value
//! is its environment struct, held inline with no box; calling it goes
//! through the calling protocols, so the synthesized closure function *is*
//! the witness for its tier's call requirement (`call`, `callMutating` or
//! `callOnce`), taking `self` (the environment) and the `Args` tuple.
//!
//! How the environment holds a capture is the literal's `owned` flag:
//! - **view** (a `some` / `some mutating` parameter): a `Pointer[T]` into the
//!   defining frame, exactly the view tier's field;
//! - **owned** (a return, a `some consuming` parameter): `T` by value,
//!   copied, cloned or moved in at creation like the owning tiers.
//!
//! `closure.rs` builds the literal; this module holds the pieces that
//! differ: the tier's requirement, the witness signature, the body prologue
//! and the witness registration.

use kestrel_ast::FnTypeKind;
use kestrel_ast_builder::Callable;
use kestrel_hecs::Entity;
use kestrel_hir::Builtin;
use kestrel_hir::body::HirExprId;
use kestrel_mir::item::witness::{WitnessDef, WitnessMethodBinding};
use kestrel_mir::{FieldIdx, MirTy, ParamConvention, TyId, ValueId};
use kestrel_type_infer::result::ResolvedTy;

use super::OssaBodyCtx;

/// A closure literal that has its own type.
#[derive(Clone, Debug)]
pub(crate) struct ConcreteClosure {
    /// The calling tier its holder needs.
    pub tier: FnTypeKind,
    /// Captures by value (see the module docs).
    pub owned: bool,
    /// The signature it is called as (a `ResolvedTy::Function`).
    pub sig: ResolvedTy,
}

impl ConcreteClosure {
    /// The calling protocol and its call requirement for this tier.
    fn requirement_tags(&self) -> (Builtin, Builtin) {
        call_requirement_tags(self.tier)
    }
}

impl OssaBodyCtx<'_, '_> {
    /// The closure type inference gave literal `expr`, if it has one.
    pub(crate) fn concrete_closure(&self, expr: HirExprId) -> Option<ConcreteClosure> {
        let ResolvedTy::Closure { sig, owned, .. } = self.typed.as_ref()?.expr_types.get(&expr)?
        else {
            return None;
        };
        let ResolvedTy::Function { kind, .. } = sig.as_ref() else {
            return None;
        };
        Some(ConcreteClosure {
            tier: *kind,
            owned: *owned,
            sig: sig.as_ref().clone(),
        })
    }

    fn builtin_entity(&self, builtin: Builtin) -> Option<Entity> {
        builtin_entity(self.ctx, builtin)
    }

    /// The conventions of the tier's call requirement: `[self, args]`. The
    /// closure function is that requirement's witness, so it takes exactly
    /// these.
    pub(crate) fn concrete_closure_conventions(
        &self,
        closure: &ConcreteClosure,
    ) -> [ParamConvention; 2] {
        let (_, method) = closure.requirement_tags();
        let convs = self
            .builtin_entity(method)
            .and_then(|m| self.ctx.world.get::<Callable>(m))
            .map(|c| super::call::args::conventions_from_callable(c, false))
            .unwrap_or_default();
        let self_conv = convs.first().copied().unwrap_or(match closure.tier {
            FnTypeKind::Mutating => ParamConvention::MutBorrow,
            FnTypeKind::Consuming => ParamConvention::Consuming,
            _ => ParamConvention::Borrow,
        });
        let args_conv = convs.get(1).copied().unwrap_or(ParamConvention::Borrow);
        [self_conv, args_conv]
    }

    /// Bind each capture inside the closure body from `self`, the
    /// environment, per the tier and holding:
    /// - `callOnce` (owned `self`): destructure into owned locals, so the
    ///   body may move captures out (the consuming box's take, minus the box);
    /// - `callMutating` (`self` is the environment's address): an owned
    ///   capture is its field's address, so writes persist across calls; a
    ///   view capture loads the frame pointer from its field;
    /// - `call` (borrowed `self`): extract each field; a view capture is the
    ///   frame pointer, an owned one a copy of the value.
    ///
    /// Returns the `(slot index, binding)` of each capture.
    pub(crate) fn bind_concrete_captures(
        &mut self,
        closure: &ConcreteClosure,
        self_val: ValueId,
        env_named: TyId,
        slot_tys: &[TyId],
    ) -> Vec<CaptureBinding> {
        let field_ty = |this: &mut Self, cap_ty: TyId| {
            if closure.owned {
                cap_ty
            } else {
                this.ctx.module.ty_arena.pointer(cap_ty)
            }
        };
        match closure.tier {
            FnTypeKind::Consuming => {
                let field_tys: Vec<TyId> = slot_tys.iter().map(|&t| field_ty(self, t)).collect();
                let fields = self.emit_destructure_struct(self_val, &field_tys);
                fields
                    .into_iter()
                    .zip(slot_tys)
                    .map(|(field, &cap_ty)| {
                        if !closure.owned {
                            return CaptureBinding::View(field);
                        }
                        // A frame slot like a `var`: writes persist, and drop
                        // tracking releases whatever the body did not move out.
                        let addr = self.emit_uninit(cap_ty);
                        self.emit_store_init(addr, field);
                        let flag = self.maybe_alloc_var_flag(cap_ty);
                        CaptureBinding::Slot(addr, flag)
                    })
                    .collect()
            },
            FnTypeKind::Mutating => (0..slot_tys.len())
                .map(|i| {
                    let addr = self.emit_field_addr(self_val, env_named, FieldIdx::new(i));
                    if closure.owned {
                        return CaptureBinding::Addr(addr);
                    }
                    let ptr_ty = field_ty(self, slot_tys[i]);
                    CaptureBinding::View(self.emit_load(addr, ptr_ty))
                })
                .collect(),
            _ => (0..slot_tys.len())
                .map(|i| {
                    let ty = field_ty(self, slot_tys[i]);
                    let field = self.emit_struct_extract(self_val, FieldIdx::new(i), ty);
                    // An owned capture stays @guaranteed, like a `Borrow`
                    // param: the call only borrows `self`, so a consuming use
                    // in the body copies (or, for a non-Copyable capture, is
                    // rejected) instead of moving out of the environment.
                    if closure.owned {
                        return CaptureBinding::Value(field);
                    }
                    CaptureBinding::View(self.emit_copy_value(field))
                })
                .collect(),
        }
    }

    /// Register the closure type's conformance: its tier's call witness
    /// (see [`register_call_witness`]), bound to `func`.
    pub(crate) fn register_closure_witness(
        &mut self,
        closure: &ConcreteClosure,
        env_named: TyId,
        func: Entity,
        func_type_args: Vec<TyId>,
        args_tuple: TyId,
        ret: TyId,
    ) {
        register_call_witness(
            self.ctx,
            closure.requirement_tags(),
            CallWitness {
                implementing: env_named,
                func,
                func_type_args,
                args_tuple,
                ret,
            },
        );
    }

    /// `MirTy` of a closure parameter list's `Args` tuple.
    /// The signature `closure` is called as: its parameter types, their
    /// conventions and its return type. Lowered part by part, since the
    /// signature's tier (`consuming`, say) is no value type of its own.
    pub(crate) fn concrete_sig_shape(
        &mut self,
        closure: &ConcreteClosure,
    ) -> (Vec<TyId>, Vec<ParamConvention>, TyId) {
        let ResolvedTy::Function {
            params,
            conventions,
            ret,
            ..
        } = &closure.sig
        else {
            unreachable!("ICE: a concrete closure's signature is a function type")
        };
        let tys = params
            .iter()
            .map(|p| crate::ty::lower_resolved_ty_preserving(self.ctx, p))
            .collect();
        let convs = (0..params.len())
            .map(|i| {
                conventions
                    .get(i)
                    .copied()
                    .map_or(ParamConvention::Consuming, crate::ty::to_mir_convention)
            })
            .collect();
        (
            tys,
            convs,
            crate::ty::lower_resolved_ty_preserving(self.ctx, ret),
        )
    }

    /// The closure's `Args` tuple: a borrowed / `mutating` parameter is a
    /// `&T` / `&mutating T` element, as type-infer pins `Args`
    /// (`function_bound`) and as an erased call packs it.
    pub(crate) fn args_tuple_ty(&mut self, param_tys: &[TyId], convs: &[ParamConvention]) -> TyId {
        let elems = param_tys
            .iter()
            .zip(convs)
            .map(|(&ty, conv)| self.args_elem_ty(ty, *conv))
            .collect();
        self.ctx.intern(MirTy::Tuple(elems))
    }

    /// One `Args` element for a parameter of type `ty` passed by `conv`.
    pub(crate) fn args_elem_ty(&mut self, ty: TyId, conv: ParamConvention) -> TyId {
        match conv {
            ParamConvention::Borrow => self.ctx.module.ty_arena.ref_ty(ty, false),
            ParamConvention::MutBorrow => self.ctx.module.ty_arena.ref_ty(ty, true),
            ParamConvention::Consuming => ty,
        }
    }
}

/// The calling protocol a `tier` value conforms to, and its call requirement.
pub(crate) fn call_requirement_tags(tier: FnTypeKind) -> (Builtin, Builtin) {
    match tier {
        FnTypeKind::Mutating => (
            Builtin::MutatingCallableProtocol,
            Builtin::MutatingCallableCallMethod,
        ),
        FnTypeKind::Consuming => (
            Builtin::ConsumingCallableProtocol,
            Builtin::ConsumingCallableCallMethod,
        ),
        _ => (Builtin::CallableProtocol, Builtin::CallableCallMethod),
    }
}

/// What one calling-protocol witness binds: the conforming type, the
/// function satisfying the call requirement (with its type args in the
/// witness's vocabulary), and the `Args` / `Result` it answers.
pub(crate) struct CallWitness {
    pub implementing: TyId,
    pub func: Entity,
    pub func_type_args: Vec<TyId>,
    pub args_tuple: TyId,
    pub ret: TyId,
}

pub(crate) fn builtin_entity(ctx: &crate::LowerCtx, builtin: Builtin) -> Option<Entity> {
    ctx.query.query(kestrel_name_res::ResolveBuiltin {
        builtin,
        root: ctx.root,
    })
}

/// Register a calling-protocol conformance: one witness for the protocol
/// in `tags` (with its call requirement), binding that requirement to
/// `w.func`, every other member to its protocol-extension default, and
/// `Args` / `Result` to the signature. Inherited protocols are reached
/// through this witness (the mono selector's descendant pass), as for any
/// refining conformance. Shared by closure literals' own types and the
/// built-in conformance of function types (`function_witness`).
pub(crate) fn register_call_witness(
    ctx: &mut crate::LowerCtx,
    tags: (Builtin, Builtin),
    w: CallWitness,
) {
    let (protocol_tag, method_tag) = tags;
    let (Some(protocol), Some(method)) = (
        builtin_entity(ctx, protocol_tag),
        builtin_entity(ctx, method_tag),
    ) else {
        return;
    };
    let members = ctx.query.query(kestrel_name_res::ProtocolMembers {
        protocol,
        root: ctx.root,
    });
    // One witness per protocol the tier refines too (`Callable` ⇒
    // `MutatingCallable` ⇒ `ConsumingCallable`), as for any conformer:
    // a table or projection keyed on a parent protocol (`Args` is
    // declared on `ConsumingCallable`) finds its own witness.
    let mut protocols = vec![protocol];
    protocols.extend(
        ctx.query
            .query(kestrel_name_res::ConformingProtocols {
                entity: protocol,
                root: ctx.root,
            })
            .iter()
            .copied(),
    );
    for owner in protocols {
        ctx.register_name(owner);
        let mut witness = WitnessDef::new(owner, w.implementing);
        for (tag, ty) in [
            (Builtin::CallableArgs, w.args_tuple),
            (Builtin::CallableResult, w.ret),
        ] {
            if let Some(assoc) = builtin_entity(ctx, tag)
                && ctx.world.parent_of(assoc) == Some(owner)
            {
                witness.add_type_binding(assoc, ty);
            }
        }
        for member in members
            .iter()
            .filter(|m| m.extension.is_none() && m.declaring_protocol == owner)
        {
            let key = ctx.witness_method_key(member.entity);
            if member.entity == method {
                witness.add_method(WitnessMethodBinding::new(
                    key,
                    w.func,
                    w.func_type_args.clone(),
                ));
                continue;
            }
            // A weaker call binds to its protocol-extension default.
            let Some(name) =
                kestrel_name_res::helpers::member_lookup_name(&ctx.query, member.entity)
            else {
                continue;
            };
            let default = members
                .named(name)
                .find(|m| m.extension.is_some())
                .map(|m| m.entity);
            if let Some(default) = default {
                ctx.register_name(default);
                witness.add_method(WitnessMethodBinding::new(key, default, Vec::new()));
            }
        }
        kestrel_debug::ktrace!(
            "closure-type",
            "witness of {owner:?} for {:?}: {} methods",
            w.func,
            witness.methods.len()
        );
        ctx.module.add_witness(witness);
    }
}

/// How one capture is bound inside a concrete closure's body.
pub(crate) enum CaptureBinding {
    /// A frame pointer (view capture): bound like the view tier's.
    View(ValueId),
    /// The capture's field address inside the environment.
    Addr(ValueId),
    /// An owned frame slot, with its drop flag.
    Slot(ValueId, Option<ValueId>),
    /// A read-only copy of the value.
    Value(ValueId),
}
