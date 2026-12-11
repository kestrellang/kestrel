use rustc_hash::{FxHashMap, FxHashSet};

use kestrel_hecs::Entity;

use crate::block::BlockParam;
use crate::body::OssaBody;
use crate::callee::Callee;
use crate::inst::{CallArg, InstKind, Instruction};
use crate::item::function::{FunctionDef, FunctionKind, ParamDef};
use crate::terminator::{Terminator, TerminatorKind};
use crate::ty::{MirTy, ParamConvention};
use crate::value::{Ownership, RootProvenance, ValueDef};
use crate::{Immediate, MirModule, TyId};

/// Scan for ApplyPartial references and generate thunk wrappers.
pub fn run_thunk_pass(module: &mut MirModule, next_entity: &mut u32) {
    let mut targets: Vec<Entity> = Vec::new();
    let mut seen = FxHashSet::default();
    // Targets that already have a thunk from a previous run — collected in
    // the same scan so we don't rescan all functions per target below.
    let mut has_thunk: FxHashSet<Entity> = FxHashSet::default();

    for func in module.functions.values() {
        if let FunctionKind::Thunk { original } = &func.kind {
            has_thunk.insert(*original);
        }
        let Some(body) = &func.body else { continue };
        for block in &body.blocks {
            for inst in &block.insts {
                if let InstKind::ApplyPartial {
                    callee: Callee::Direct { func: target, .. },
                    ..
                } = &inst.kind
                    && seen.insert(*target)
                {
                    targets.push(*target);
                }
            }
        }
    }

    // Map of target -> freshly created thunk, applied in ONE rewrite pass at
    // the end. Rewriting inside the per-target loop rescans every instruction
    // in the module per target — quadratic on whole-program builds.
    let mut thunk_for: FxHashMap<Entity, Entity> = FxHashMap::default();

    for target in &targets {
        if has_thunk.contains(target) {
            continue;
        }

        let Some(target_func) = module.functions.get(target) else {
            continue;
        };

        let target_name = target_func.name.clone();
        let ret_ty = target_func.ret;
        let type_params = target_func.type_params.clone();

        // Whether params[0] is a synthesized env pointer is a property of the
        // function KIND, never of the parameter's spelling — a user function
        // may legally name its first parameter `env`, `_env` or `self`, and
        // matching on the name silently forwarded the environment pointer into
        // it while dropping the last real argument (G3).
        let needs_env = target_func.kind.takes_env_param();
        // Hard `assert!`, not `debug_assert!`: nothing in CI builds a debug
        // compiler and compiles Kestrel with it, so a `debug_assert` in the
        // pipeline is effectively dead code that only bites whoever next runs
        // `cargo build` without `--release`. These are O(params) once per
        // thunk — cheap enough to always be live.
        assert!(
            !needs_env || target_func.params.first().is_some_and(|p| p.is_env),
            "{}: kind {:?} promises a leading env param but params[0] is {:?} — \
             the env param must stay at index 0 in mir-lower `closure.rs` / this pass",
            target_func.name,
            target_func.kind,
            target_func.params.first().map(|p| &p.name),
        );

        // Every param after the (optional) env pointer is a real parameter and
        // is forwarded positionally. Structural — no name filtering.
        let target_params: Vec<_> = target_func
            .params
            .iter()
            .skip(usize::from(needs_env))
            .cloned()
            .collect();

        let thunk_entity = Entity::from_raw(*next_entity);
        *next_entity += 1;
        let thunk_name = format!("{target_name}.thunk");
        module.register_name(thunk_entity, &thunk_name);

        // Type args for forwarding to the original
        let forward_type_args: Vec<TyId> = type_params
            .iter()
            .map(|tp| module.ty_arena.intern(MirTy::TypeParam(tp.entity)))
            .collect();
        let callee = Callee::direct_with_args(*target, forward_type_args, None);
        let real_params: Vec<(String, TyId, ParamConvention)> = target_params
            .iter()
            .map(|p| (p.name.clone(), p.ty, p.convention))
            .collect();

        let mut thunk_def = FunctionDef::new(thunk_entity, &thunk_name, ret_ty);
        thunk_def.type_params = type_params;
        thunk_def.kind = FunctionKind::Thunk { original: *target };
        let (params, body) = build_thunk_body(module, ret_ty, needs_env, &real_params, callee);
        thunk_def.params = params;

        // Fail-loud backstop. The forwarded arg list is built positionally from
        // the target's own params, so it must match it exactly in count, and in
        // per-position type for every REAL parameter. The type check is the
        // load-bearing half: G3's miscompile had a COINCIDENTALLY CORRECT count
        // (the env pointer was pushed and the same param was filtered out), and
        // only the types disagreed.
        //
        // The thunk's own params are `[_env, real...]`; it forwards `_env` only
        // when the target takes one, so the forwarded list is the thunk's
        // params minus `_env` when `!needs_env`.
        //
        // Index 0 under `needs_env` is the one position where the two types
        // legitimately differ: the thunk's env param is deliberately
        // TYPE-ERASED — `Pointer[()]` — because the thunk is what an indirect
        // closure call lands on and its signature must be uniform across every
        // closure; the target closure declares the concrete env it wants (see
        // mir-lower `closure.rs` `env_ty`), always a `MirTy::Pointer`. So the
        // strongest correct check at index 0 is "the target's env param is
        // pointer-shaped". That still catches G3 (`combine(env: Int, ...)`
        // mistaken for a closure: `Int` is not a pointer).
        //
        // Every position after the env is an exact `TyId` cloned off
        // `target_func.params` pre-monomorphization, so equality there is exact.
        let forwarded: Vec<TyId> = thunk_def
            .params
            .iter()
            .skip(usize::from(!needs_env))
            .map(|p| p.ty)
            .collect();
        if let Some(target_params_full) = module.functions.get(target).map(|f| &f.params) {
            assert_eq!(
                forwarded.len(),
                target_params_full.len(),
                "{thunk_name}: forwards {} args to a {}-param target",
                forwarded.len(),
                target_params_full.len(),
            );
            let env_positions = usize::from(needs_env);
            if let Some(env_param) = target_params_full.first().filter(|_| needs_env) {
                assert!(
                    matches!(module.ty_arena.get(env_param.ty), MirTy::Pointer(_)),
                    "{thunk_name}: target's kind {:?} promises a leading env pointer but \
                     params[0] `{}` is {:?} — the thunk forwards a type-erased `Pointer[()]` \
                     into that slot, so a non-pointer there is a miscompile",
                    module.functions.get(target).map(|f| &f.kind),
                    env_param.name,
                    module.ty_arena.get(env_param.ty),
                );
            }
            assert!(
                forwarded
                    .iter()
                    .zip(target_params_full.iter())
                    .skip(env_positions)
                    .all(|(&ty, p)| ty == p.ty),
                "{thunk_name}: forwarded arg types do not match the target's params \
                 (forwarded {:?}, expected {:?})",
                forwarded
                    .iter()
                    .skip(env_positions)
                    .map(|&ty| module.ty_arena.get(ty))
                    .collect::<Vec<_>>(),
                target_params_full
                    .iter()
                    .skip(env_positions)
                    .map(|p| (&p.name, module.ty_arena.get(p.ty)))
                    .collect::<Vec<_>>(),
            );
        }

        thunk_def.body = Some(body);
        module.add_function(thunk_def);
        thunk_for.insert(*target, thunk_entity);
    }

    thunk_witness_apply_partials(module, next_entity);

    if thunk_for.is_empty() {
        return;
    }

    // Rewrite all ApplyPartial references to their thunk entities in one pass.
    for func in module.functions.values_mut() {
        let Some(body) = &mut func.body else { continue };
        for block in &mut body.blocks {
            for inst in &mut block.insts {
                if let InstKind::ApplyPartial {
                    callee: Callee::Direct { func: f, .. },
                    ..
                } = &mut inst.kind
                    && let Some(thunk) = thunk_for.get(f)
                {
                    *f = *thunk;
                }
            }
        }
    }
}

/// A function value whose target is a protocol requirement reached through a
/// type parameter (`let f = T.make`) is an `ApplyPartial` on a
/// `Callee::Witness`. Mono resolves that witness to the concrete method
/// (`A.make`), which has the method's own signature, not the thick-closure
/// convention `(env, args...)`; storing it raw made the call pass the env
/// pointer as the first real argument (a segfault). Wrap each such site in a
/// generic thunk whose body is the witness call: mono specializes the thunk
/// with the caller's type args like any other function, so every concrete
/// type gets a correctly shaped wrapper.
///
/// Only capture-free sites: a bound method value captures its receiver and
/// is lowered as a closure, not a bare witness.
fn thunk_witness_apply_partials(module: &mut MirModule, next_entity: &mut u32) {
    // (caller, block index, inst index) of each witness ApplyPartial.
    let mut sites: Vec<(Entity, usize, usize)> = Vec::new();
    for (&caller, func) in &module.functions {
        let Some(body) = &func.body else { continue };
        for (b, block) in body.blocks.iter().enumerate() {
            for (i, inst) in block.insts.iter().enumerate() {
                if let InstKind::ApplyPartial {
                    callee: Callee::Witness { .. },
                    captures,
                    retain: None,
                    release: None,
                    ..
                } = &inst.kind
                    && captures.is_empty()
                {
                    sites.push((caller, b, i));
                }
            }
        }
    }

    for (caller, b, i) in sites {
        let func = &module.functions[&caller];
        let body = func.body.as_ref().expect("site came from a body");
        let InstKind::ApplyPartial { result, callee, .. } = &body.blocks[b].insts[i].kind else {
            unreachable!("site indexes an ApplyPartial");
        };
        let callee = callee.clone();
        let MirTy::FuncThick { params, ret, .. } =
            module.ty_arena.get(body.value(*result).ty).clone()
        else {
            continue;
        };
        // The witness's self type and method args name the caller's type
        // params; the thunk declares the same params and mono substitutes them.
        let type_params = func.type_params.clone();
        let caller_name = func.name.clone();

        let thunk_entity = Entity::from_raw(*next_entity);
        *next_entity += 1;
        let thunk_name = format!("{caller_name}.witness_thunk{}", thunk_entity.index());
        module.register_name(thunk_entity, &thunk_name);

        // The thick type erases conventions to the closure ABI; the witness
        // call needs the requirement's own (conformance makes every witness
        // agree, E469/E477, so any one of them answers).
        let Some(conventions) = requirement_conventions(module, &callee) else {
            continue;
        };
        if conventions.len() != params.len() {
            continue;
        }
        let real_params: Vec<(String, TyId, ParamConvention)> = params
            .iter()
            .zip(conventions)
            .enumerate()
            .map(|(n, (&(ty, _), conv))| (format!("_{n}"), ty, conv))
            .collect();
        let (thunk_params, thunk_body) = build_thunk_body(module, ret, false, &real_params, callee);

        let forward_type_args: Vec<TyId> = type_params
            .iter()
            .map(|tp| module.ty_arena.intern(MirTy::TypeParam(tp.entity)))
            .collect();
        let mut thunk_def = FunctionDef::new(thunk_entity, &thunk_name, ret);
        thunk_def.type_params = type_params;
        // `original` is the thunk itself: there is no direct target, and this
        // keeps a later run from thunking the thunk.
        thunk_def.kind = FunctionKind::Thunk {
            original: thunk_entity,
        };
        thunk_def.params = thunk_params;
        thunk_def.body = Some(thunk_body);
        module.add_function(thunk_def);

        let body = module
            .functions
            .get_mut(&caller)
            .and_then(|f| f.body.as_mut());
        if let Some(InstKind::ApplyPartial { callee, .. }) =
            body.map(|body| &mut body.blocks[b].insts[i].kind)
        {
            *callee = Callee::direct_with_args(thunk_entity, forward_type_args, None);
        }
    }
}

/// The params and body of a thunk: a type-erased `_env` pointer, then each
/// real param, forwarded positionally to `callee` (with `_env` first when the
/// target takes one, else `_env` is dropped).
///
/// Each non-`mutating` param arrives and is forwarded Consuming even when the
/// target borrows it: the thick caller keeps ownership of a borrowed
/// argument, and the borrowing target never drops it, so nothing is dropped
/// twice. Mono's witness-convention check allows exactly this in a thunk.
fn build_thunk_body(
    module: &mut MirModule,
    ret_ty: TyId,
    needs_env: bool,
    real_params: &[(String, TyId, ParamConvention)],
    callee: Callee,
) -> (Vec<ParamDef>, OssaBody) {
    let unit_ty = module.ty_arena.unit();
    let env_ty = module.ty_arena.pointer(unit_ty);
    let mut params = Vec::new();
    let mut body = OssaBody::new();
    let entry = body.alloc_block();
    body.entry = entry;

    // Env parameter — @owned (pointer)
    let env_val = body.alloc_value(ValueDef::owned(env_ty));
    body.block_mut(entry).params.push(BlockParam {
        value: env_val,
        ty: env_ty,
        ownership: Ownership::Owned,
    });
    params.push(ParamDef::env("_env", env_val, env_ty));
    body.param_count += 1;

    let mut forward_args: Vec<CallArg> = Vec::new();
    if needs_env {
        forward_args.push(CallArg {
            value: env_val,
            convention: ParamConvention::Consuming,
        });
    }

    for (name, ty, convention) in real_params {
        // A by-reference (`mutating`) param arrives as a @guaranteed mutable
        // borrow and is forwarded unchanged, so writes reach the caller's
        // place. Every other param arrives Consuming (by value for scalars),
        // and is forwarded Consuming so the call spills scalars to the stack
        // when the target expects ByRef (Borrow).
        let (ownership, conv) = if *convention == ParamConvention::MutBorrow {
            (Ownership::Guaranteed, ParamConvention::MutBorrow)
        } else {
            (Ownership::Owned, ParamConvention::Consuming)
        };
        let val = body.alloc_value(ValueDef {
            ty: *ty,
            ownership,
            borrow_source: None,
            root: RootProvenance::derived(),
            span: None,
        });
        body.block_mut(entry).params.push(BlockParam {
            value: val,
            ty: *ty,
            ownership,
        });
        params.push(ParamDef::new(name, val, *ty, conv));
        body.param_count += 1;
        forward_args.push(CallArg {
            value: val,
            convention: conv,
        });
    }

    let mut insts = Vec::new();
    // Destroy unused env pointer (no captures)
    if !needs_env {
        insts.push(Instruction::new(InstKind::DestroyValue {
            operand: env_val,
        }));
    }

    let is_unit = module.ty_arena.get(ret_ty) == &MirTy::Tuple(vec![]);
    let ret_val = if is_unit {
        insts.push(Instruction::new(InstKind::Call {
            result: None,
            callee,
            args: forward_args,
        }));
        let unit_val = body.alloc_value(ValueDef::owned(unit_ty));
        insts.push(Instruction::new(InstKind::Literal {
            result: unit_val,
            value: Immediate::unit(),
        }));
        unit_val
    } else {
        let result_val = body.alloc_value(ValueDef {
            ty: ret_ty,
            ownership: Ownership::Owned,
            borrow_source: None,
            root: RootProvenance::derived(),
            span: None,
        });
        insts.push(Instruction::new(InstKind::Call {
            result: Some(result_val),
            callee,
            args: forward_args,
        }));
        result_val
    };
    body.block_mut(entry).insts = insts;
    body.block_mut(entry).terminator = Terminator::new(TerminatorKind::Return(ret_val));
    (params, body)
}

/// The parameter conventions of the requirement a witness callee names, read
/// off any witness function bound to it.
fn requirement_conventions(module: &MirModule, callee: &Callee) -> Option<Vec<ParamConvention>> {
    let Callee::Witness {
        protocol, method, ..
    } = callee
    else {
        return None;
    };
    let func = module
        .witnesses
        .iter()
        .filter(|w| w.protocol == *protocol)
        .flat_map(|w| &w.methods)
        .find(|m| m.key == *method)?
        .func;
    let def = module.functions.get(&func)?;
    Some(def.params.iter().map(|p| p.convention).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::block::BlockParam;
    use crate::body::OssaBody;
    use crate::value::{RootProvenance, ValueDef};

    /// Build a minimal function with an OSSA body (just returns unit).
    fn add_stub_function(
        module: &mut MirModule,
        entity: Entity,
        name: &str,
        ret_ty: TyId,
        params: Vec<(String, TyId, ParamConvention)>,
    ) {
        let mut body = OssaBody::new();
        let entry = body.alloc_block();
        body.entry = entry;

        let mut func = FunctionDef::new(entity, name, ret_ty);

        for (pname, pty, conv) in &params {
            let val = body.alloc_value(ValueDef {
                ty: *pty,
                ownership: Ownership::Owned,
                borrow_source: None,
                root: RootProvenance::derived(),
                span: None,
            });
            body.block_mut(entry).params.push(BlockParam {
                value: val,
                ty: *pty,
                ownership: Ownership::Owned,
            });
            func.params.push(ParamDef::new(pname, val, *pty, *conv));
            body.param_count += 1;
        }

        let unit_ty = module.ty_arena.unit();
        let unit_val = body.alloc_value(ValueDef::owned(unit_ty));
        body.block_mut(entry)
            .insts
            .push(Instruction::new(InstKind::Literal {
                result: unit_val,
                value: Immediate::unit(),
            }));
        let ret_val = if module.ty_arena.get(ret_ty) == &MirTy::Tuple(vec![]) {
            unit_val
        } else {
            // For non-unit returns, just return a literal (simplified for tests)
            let rv = body.alloc_value(ValueDef::owned(ret_ty));
            body.block_mut(entry)
                .insts
                .push(Instruction::new(InstKind::Literal {
                    result: rv,
                    value: Immediate::i64(0),
                }));
            rv
        };
        body.block_mut(entry).terminator = Terminator::new(TerminatorKind::Return(ret_val));

        func.body = Some(body);
        module.add_function(func);
    }

    /// Build a caller function that has an ApplyPartial instruction.
    fn add_caller_with_apply(module: &mut MirModule, caller_entity: Entity, target: Entity) {
        let unit_ty = module.ty_arena.unit();
        let i64_ty = module.ty_arena.i64();

        let mut body = OssaBody::new();
        let entry = body.alloc_block();
        body.entry = entry;

        // ApplyPartial result — simplified as @owned i64 for test purposes
        let thick_ty = module.ty_arena.intern(MirTy::FuncThick {
            kind: crate::ty::FnKind::Normal,
            params: vec![],
            ret: i64_ty,
        });
        let result_val = body.alloc_value(ValueDef::owned(thick_ty));
        body.block_mut(entry)
            .insts
            .push(Instruction::new(InstKind::ApplyPartial {
                result: result_val,
                callee: Callee::direct(target),
                captures: vec![],
                retain: None,
                release: None,
            }));

        let unit_val = body.alloc_value(ValueDef::owned(unit_ty));
        body.block_mut(entry)
            .insts
            .push(Instruction::new(InstKind::Literal {
                result: unit_val,
                value: Immediate::unit(),
            }));
        body.block_mut(entry).terminator = Terminator::new(TerminatorKind::Return(unit_val));

        let mut func = FunctionDef::new(caller_entity, "caller", unit_ty);
        func.body = Some(body);
        module.add_function(func);
    }

    #[test]
    fn generates_thunk_for_apply_partial() {
        let mut module = MirModule::new("test");
        let i64_ty = module.ty_arena.i64();

        let add_entity = Entity::from_raw(1);
        module.register_name(add_entity, "add");
        add_stub_function(
            &mut module,
            add_entity,
            "add",
            i64_ty,
            vec![
                ("a".into(), i64_ty, ParamConvention::Consuming),
                ("b".into(), i64_ty, ParamConvention::Consuming),
            ],
        );

        let caller = Entity::from_raw(2);
        add_caller_with_apply(&mut module, caller, add_entity);

        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);

        let thunk = module.functions.values().find(
            |f| matches!(&f.kind, FunctionKind::Thunk { original } if *original == add_entity),
        );
        assert!(thunk.is_some(), "thunk should be generated");

        let thunk = thunk.unwrap();
        assert!(thunk.name.contains("thunk"));
        assert!(thunk.body.is_some());

        let body = thunk.body.as_ref().unwrap();
        // At least env param
        assert!(body.param_count >= 1);
    }

    #[test]
    fn no_duplicate_thunks() {
        let mut module = MirModule::new("test");
        let i64_ty = module.ty_arena.i64();

        let target = Entity::from_raw(1);
        module.register_name(target, "target");
        add_stub_function(
            &mut module,
            target,
            "target",
            i64_ty,
            vec![("x".into(), i64_ty, ParamConvention::Consuming)],
        );

        // Two ApplyPartial references in one caller
        let caller_entity = Entity::from_raw(2);
        {
            let unit_ty = module.ty_arena.unit();
            let thick_ty = module.ty_arena.intern(MirTy::FuncThick {
                kind: crate::ty::FnKind::Normal,
                params: vec![],
                ret: i64_ty,
            });

            let mut body = OssaBody::new();
            let entry = body.alloc_block();
            body.entry = entry;

            let r1 = body.alloc_value(ValueDef::owned(thick_ty));
            body.block_mut(entry)
                .insts
                .push(Instruction::new(InstKind::ApplyPartial {
                    result: r1,
                    callee: Callee::direct(target),
                    captures: vec![],
                    retain: None,
                    release: None,
                }));
            let r2 = body.alloc_value(ValueDef::owned(thick_ty));
            body.block_mut(entry)
                .insts
                .push(Instruction::new(InstKind::ApplyPartial {
                    result: r2,
                    callee: Callee::direct(target),
                    captures: vec![],
                    retain: None,
                    release: None,
                }));

            let uv = body.alloc_value(ValueDef::owned(unit_ty));
            body.block_mut(entry)
                .insts
                .push(Instruction::new(InstKind::Literal {
                    result: uv,
                    value: Immediate::unit(),
                }));
            body.block_mut(entry).terminator = Terminator::new(TerminatorKind::Return(uv));

            let mut func = FunctionDef::new(caller_entity, "caller", unit_ty);
            func.body = Some(body);
            module.add_function(func);
        }

        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);

        let thunk_count = module
            .functions
            .values()
            .filter(|f| matches!(&f.kind, FunctionKind::Thunk { .. }))
            .count();
        assert_eq!(thunk_count, 1, "should deduplicate thunks");
    }

    #[test]
    fn skips_existing_thunk() {
        let mut module = MirModule::new("test");
        let i64_ty = module.ty_arena.i64();

        let target = Entity::from_raw(1);
        module.register_name(target, "target");
        add_stub_function(
            &mut module,
            target,
            "target",
            i64_ty,
            vec![("x".into(), i64_ty, ParamConvention::Consuming)],
        );

        // Pre-existing thunk
        let thunk_entity = Entity::from_raw(2);
        {
            let mut thunk_func = FunctionDef::new(thunk_entity, "target.thunk", i64_ty);
            thunk_func.kind = FunctionKind::Thunk { original: target };
            module.add_function(thunk_func);
        }

        let caller = Entity::from_raw(3);
        add_caller_with_apply(&mut module, caller, target);

        let func_count_before = module.functions.len();
        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);

        assert_eq!(
            module.functions.len(),
            func_count_before,
            "should not generate another thunk"
        );
    }

    #[test]
    fn no_apply_partial_no_thunks() {
        let mut module = MirModule::new("test");
        let unit_ty = module.ty_arena.unit();

        let main_entity = Entity::from_raw(1);
        add_stub_function(&mut module, main_entity, "main", unit_ty, vec![]);

        let func_count_before = module.functions.len();
        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);
        assert_eq!(module.functions.len(), func_count_before);
    }

    #[test]
    fn thunk_forwards_call() {
        let mut module = MirModule::new("test");
        let i64_ty = module.ty_arena.i64();

        let target = Entity::from_raw(1);
        module.register_name(target, "compute");
        add_stub_function(
            &mut module,
            target,
            "compute",
            i64_ty,
            vec![("x".into(), i64_ty, ParamConvention::Consuming)],
        );

        let caller = Entity::from_raw(2);
        add_caller_with_apply(&mut module, caller, target);

        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);

        let thunk = module
            .functions
            .values()
            .find(|f| matches!(&f.kind, FunctionKind::Thunk { .. }))
            .unwrap();
        let body = thunk.body.as_ref().unwrap();

        // Entry block should have a Call instruction forwarding to target
        let has_call = body.blocks[0].insts.iter().any(|i| {
            matches!(
                &i.kind,
                InstKind::Call {
                    callee: Callee::Direct { func, .. },
                    ..
                } if *func == target
            )
        });
        assert!(has_call, "thunk should forward call to target");
    }

    /// G3: whether params[0] is an env pointer is decided by `FunctionKind`,
    /// not by the parameter's spelling. A plain `FunctionKind::Free` function
    /// whose first parameter happens to be named `env` must have BOTH of its
    /// parameters forwarded, with the env pointer forwarded to neither.
    /// Under the old name-based rule this thunk forwarded (env_ptr, x) into
    /// (env: Int64, x: Int64) — a same-count, wrong-type miscompile.
    #[test]
    fn env_named_user_param_is_not_an_env_pointer() {
        let mut module = MirModule::new("test");
        let i64_ty = module.ty_arena.i64();

        let target = Entity::from_raw(1);
        module.register_name(target, "combine");
        add_stub_function(
            &mut module,
            target,
            "combine",
            i64_ty,
            vec![
                ("env".into(), i64_ty, ParamConvention::Consuming),
                ("x".into(), i64_ty, ParamConvention::Consuming),
            ],
        );
        assert_eq!(module.functions[&target].kind, FunctionKind::Free);

        let caller = Entity::from_raw(2);
        add_caller_with_apply(&mut module, caller, target);

        let mut next_entity = 100;
        run_thunk_pass(&mut module, &mut next_entity);

        let thunk = module
            .functions
            .values()
            .find(|f| matches!(&f.kind, FunctionKind::Thunk { .. }))
            .expect("thunk should be generated");
        let body = thunk.body.as_ref().unwrap();

        let args = body.blocks[0]
            .insts
            .iter()
            .find_map(|i| match &i.kind {
                InstKind::Call {
                    callee: Callee::Direct { func, .. },
                    args,
                    ..
                } if *func == target => Some(args),
                _ => None,
            })
            .expect("thunk should forward a call to the target");

        assert_eq!(
            args.len(),
            2,
            "both user params must be forwarded, not just `x`"
        );
        assert_eq!(
            body.value(args[0].value).ty,
            i64_ty,
            "first forwarded arg must be the user's `env: Int64` param, not the env pointer"
        );
        assert_eq!(body.value(args[1].value).ty, i64_ty);

        // The env pointer the thunk itself receives is destroyed, not forwarded.
        let env_param = &thunk.params[0];
        assert_eq!(env_param.name, "_env");
        assert!(
            args.iter().all(|a| a.value != env_param.value),
            "the thunk's own env pointer must not be forwarded to a Free target"
        );
    }
}
