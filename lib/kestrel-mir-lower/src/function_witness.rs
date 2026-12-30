//! Built-in calling-protocol conformance of function types.
//!
//! Every function type conforms to its tier's calling protocol (`Callable`
//! for `(A) -> R`, `MutatingCallable` for `mutating (A) -> R`), with `Args`
//! the parameter tuple and `Result` the return type. Type inference answers
//! that conformance from the signature (`function_bound`); MIR needs a
//! witness whose call requirement unpacks `Args` and calls the value.
//!
//! std's `callable_functions.ks` supplies that witness for an all-by-value
//! signature, `(P0, P1) -> R`. A signature with a borrowed or `mutating`
//! parameter, `(&P0, mutating P1) -> R`, has no extension target, so it gets
//! one synthesized here: one generic witness per (tier, conventions) shape
//! the module mentions, matched by mono only against that exact shape
//! (`match_pattern` compares conventions).

use std::sync::Arc;

use indexmap::IndexSet;
use kestrel_ast::FnTypeKind;
use kestrel_ast_builder::Callable;
use kestrel_hir::body::HirBody;
use kestrel_mir::callee::Callee;
use kestrel_mir::inst::CallArg;
use kestrel_mir::item::TypeParamDef;
use kestrel_mir::item::function::{FunctionDef, ParamDef};
use kestrel_mir::value::{Ownership, RootProvenance, ValueDef};
use kestrel_mir::{FnKind, MirTy, Op, ParamConvention, TyId};
use kestrel_type_infer::captures::ClosureCaptureMap;

use crate::body::OssaBodyCtx;
use crate::body::closure_type::{
    CallWitness, builtin_entity, call_requirement_tags, register_call_witness,
};
use crate::context::LowerCtx;

/// One function-type shape: its tier and per-parameter conventions.
type Shape = (FnKind, Vec<ParamConvention>);

/// Synthesize the call witness of every borrowed / `mutating`-parameter
/// function-type shape the module mentions. A shape's types are generic, so
/// one pass over the lowered types finds every shape mono can meet:
/// substitution never changes a signature's conventions.
pub(crate) fn lower_function_value_witnesses(ctx: &mut LowerCtx) {
    let shapes: IndexSet<Shape> = (0..ctx.module.ty_arena.len())
        .map(TyId::new)
        .filter_map(|ty| match ctx.module.ty_arena.get(ty) {
            MirTy::FuncThick { kind, params, .. } => Some((
                *kind,
                params.iter().map(|(_, conv)| *conv).collect::<Vec<_>>(),
            )),
            _ => None,
        })
        .filter(|(_, convs)| convs.iter().any(|c| *c != ParamConvention::Consuming))
        .collect();
    for (kind, convs) in shapes {
        synthesize_call_witness(ctx, kind, &convs);
    }
}

/// The tier a function value of `kind` is called as.
fn tier_of(kind: FnKind) -> FnTypeKind {
    match kind {
        FnKind::Normal => FnTypeKind::Normal,
        FnKind::Mutating => FnTypeKind::Mutating,
    }
}

/// `(&_, mutating _, _) -> R`: a shape's readable name, for its witness
/// function and type params (unique per shape, so mangled names are too).
fn shape_name(kind: FnKind, convs: &[ParamConvention]) -> String {
    let params: Vec<&str> = convs
        .iter()
        .map(|c| match c {
            ParamConvention::Borrow => "&_",
            ParamConvention::MutBorrow => "mutating _",
            ParamConvention::Consuming => "_",
        })
        .collect();
    let tier = match kind {
        FnKind::Mutating => "mutating ",
        FnKind::Normal => "",
    };
    format!("lang.{tier}({})->", params.join(","))
}

/// The witness of one shape: a generic function over `P0 … Pn-1, R` taking
/// `self` (the function value, by the requirement's receiver convention) and
/// the `Args` tuple, calling `self` with each element by its parameter's
/// convention: a by-value element borrowed, a `&T` element's pointee
/// borrowed through it, a `&mutating T` element passed as the address.
fn synthesize_call_witness(ctx: &mut LowerCtx, kind: FnKind, convs: &[ParamConvention]) {
    let tags = call_requirement_tags(tier_of(kind));
    let Some(method) = builtin_entity(ctx, tags.1) else {
        return;
    };
    let receiver = ctx
        .world
        .get::<Callable>(method)
        .map(|c| crate::body::call::args::conventions_from_callable(c, false))
        .unwrap_or_default();
    let self_conv = receiver.first().copied().unwrap_or(match kind {
        FnKind::Mutating => ParamConvention::MutBorrow,
        FnKind::Normal => ParamConvention::Borrow,
    });
    let args_conv = receiver.get(1).copied().unwrap_or(ParamConvention::Borrow);

    let shape = shape_name(kind, convs);
    let type_params: Vec<TypeParamDef> = (0..convs.len())
        .map(|i| format!("P{i}"))
        .chain(["R".to_string()])
        .map(|name| {
            let entity = ctx.next_synthetic_entity();
            ctx.module.register_name(entity, format!("{shape}.{name}"));
            TypeParamDef::new(entity, name)
        })
        .collect();
    let tps: Vec<TyId> = type_params
        .iter()
        .map(|tp| ctx.intern(MirTy::TypeParam(tp.entity)))
        .collect();
    let (param_tys, ret) = (&tps[..convs.len()], tps[convs.len()]);
    let fn_ty = ctx.intern(MirTy::FuncThick {
        kind,
        params: param_tys
            .iter()
            .copied()
            .zip(convs.iter().copied())
            .collect(),
        ret,
    });
    let elem_tys: Vec<TyId> = param_tys
        .iter()
        .zip(convs)
        .map(|(&ty, conv)| match conv {
            ParamConvention::Borrow => ctx.module.ty_arena.ref_ty(ty, false),
            ParamConvention::MutBorrow => ctx.module.ty_arena.ref_ty(ty, true),
            ParamConvention::Consuming => ty,
        })
        .collect();
    let args_ty = ctx.intern(MirTy::Tuple(elem_tys.clone()));

    let func = ctx.next_synthetic_entity();
    let mut def = FunctionDef::new(func, format!("{shape}.call"), ret);
    def.type_params = type_params;
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut b = OssaBodyCtx::new(ctx, &empty, None, captures, func, false);
    let entry = b.new_block();
    b.body.entry = entry;
    b.current_block = Some(entry);
    b.push_scope();
    let mut param = |b: &mut OssaBodyCtx, name: &str, ty, conv, index: u32| {
        let ownership = match conv {
            ParamConvention::Consuming => Ownership::Owned,
            _ => Ownership::Guaranteed,
        };
        let val = b.body.alloc_value(ValueDef {
            ty,
            ownership,
            borrow_source: None,
            root: RootProvenance::Param(index),
            span: None,
        });
        b.body.value_names.insert(val, name.to_string());
        def.params.push(ParamDef::new(name, val, ty, conv));
        b.body.param_count += 1;
        val
    };
    let self_val = param(&mut b, "self", fn_ty, self_conv, 0);
    let args_val = param(&mut b, "args", args_ty, args_conv, 1);

    // A `mutating` receiver is the value's address: borrow the closure out
    // of it to call (as `callMutating`'s std bodies do).
    let callee = if self_conv == ParamConvention::MutBorrow {
        let ptr_ty = b.ctx.module.ty_arena.pointer(fn_ty);
        let addr = b.emit_op1(Op::PtrTo(fn_ty), self_val, ptr_ty);
        let view = b.emit_begin_borrow_addr(addr, fn_ty);
        let owned = b.emit_copy_value(view);
        b.emit_end_borrow(view);
        Some((owned, addr))
    } else {
        None
    };

    let elems = if args_conv == ParamConvention::Consuming {
        b.emit_destructure_tuple(args_val, &elem_tys)
    } else {
        let elems: Vec<_> = (0..elem_tys.len())
            .map(|i| b.emit_tuple_extract(args_val, i as u32, elem_tys[i]))
            .collect();
        // The borrowed `Args` tuple outlives the body: a `&T` element is a
        // parameter-scoped borrow, not an expression ref to end early.
        for &e in &elems {
            if b.ref_results.remove(&e) {
                b.untrack_borrow(e);
            }
        }
        elems
    };
    let mut borrows = Vec::new();
    let args: Vec<CallArg> = elems
        .iter()
        .zip(param_tys.iter().zip(convs))
        .map(|(&elem, (&ty, &conv))| {
            let value = match conv {
                ParamConvention::MutBorrow => elem,
                ParamConvention::Borrow => b.emit_begin_borrow_addr(elem, ty),
                ParamConvention::Consuming => b.emit_begin_borrow(elem),
            };
            if conv != ParamConvention::MutBorrow {
                borrows.push(value);
            }
            let convention = match conv {
                ParamConvention::MutBorrow => ParamConvention::MutBorrow,
                _ => ParamConvention::Borrow,
            };
            CallArg { value, convention }
        })
        .collect();
    let target = callee.map_or(self_val, |(owned, _)| owned);
    let result = b.emit_call_returning(Callee::Thick(target), args, ret);
    for v in borrows {
        b.emit_end_borrow(v);
    }
    if let Some((owned, addr)) = callee {
        b.emit_destroy_value(owned);
        b.emit_destroy_value(addr);
    }
    b.emit_ret(result);
    def.body = Some(b.body);

    kestrel_debug::ktrace!("closure-type", "built-in call witness {shape} ({func:?})");
    ctx.module.register_name(func, def.name.clone());
    ctx.module.add_function(def);
    let func_type_args = tps.clone();
    register_call_witness(
        ctx,
        tags,
        CallWitness {
            implementing: fn_ty,
            func,
            func_type_args,
            args_tuple: args_ty,
            ret,
        },
    );
}
