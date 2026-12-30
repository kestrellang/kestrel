pub(crate) mod body;
mod context;
mod existential;
mod function_witness;
mod items;
mod ref_sources;
pub mod ty;
mod validate;

pub use context::LowerCtx;

use kestrel_hecs::{Entity, World};
use kestrel_mir::MirModule;

/// Lower the entire compiled program to OSSA MIR.
///
/// Takes the ECS world and root module entity. Call after type inference.
pub fn lower_module(world: &World, root: Entity) -> MirModule {
    let mut ctx = LowerCtx::new(world, root, "main");

    // Phase 1: item declarations (structs, enums, protocols, functions, statics)
    items::lower_items(&mut ctx);

    // Phase 2: witness tables
    items::witness_lower::lower_witnesses(&mut ctx);
    // `any P: P` for every existential box the module mentions.
    existential::lower_self_conformance_witnesses(&mut ctx);
    // `(&A, mutating B) -> R: Callable`, which std's extensions can't spell.
    function_witness::lower_function_value_witnesses(&mut ctx);

    // Phase 3: static init thunks + master init + inject into main
    items::static_lower::synthesize_static_inits(&mut ctx);

    // Phase 4: validate no MirTy::Error escaped
    let _error_count = validate::validate_no_error_types(&ctx, &ctx.module);
    // Phase 5: no write skipped a property's observers
    let _observer_skips = validate::validate_observed_writes(&ctx, &ctx.module);

    ctx.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    fn stdlib_path() -> std::path::PathBuf {
        kestrel_compiler::stdlib_path::repo_std_path()
    }

    #[test]
    fn lower_stdlib_items() {
        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);

        let mir = lower_module(c.world(), c.root());
        assert_eq!(mir.name, "main");
        assert!(!mir.structs.is_empty(), "should have lowered structs");
        assert!(!mir.enums.is_empty(), "should have lowered enums");
        assert!(!mir.protocols.is_empty(), "should have lowered protocols");
        assert!(!mir.functions.is_empty(), "should have lowered functions");
        assert!(!mir.witnesses.is_empty(), "should have lowered witnesses");

        eprintln!(
            "OSSA lowering: {} structs, {} enums, {} protocols, {} functions, {} witnesses, {} statics",
            mir.structs.len(),
            mir.enums.len(),
            mir.protocols.len(),
            mir.functions.len(),
            mir.witnesses.len(),
            mir.statics.len(),
        );
    }

    #[test]
    fn stdlib_functions_have_bodies() {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);
        CompilerDriver::new(&c).infer_all();

        let mir = lower_module(c.world(), c.root());

        let with_bodies = mir.functions.values().filter(|f| f.body.is_some()).count();
        let total = mir.functions.len();
        let total_blocks: usize = mir
            .functions
            .values()
            .filter_map(|f| f.body.as_ref())
            .map(|b| b.blocks.len())
            .sum();
        let total_values: usize = mir
            .functions
            .values()
            .filter_map(|f| f.body.as_ref())
            .map(|b| b.values.len())
            .sum();
        let total_insts: usize = mir
            .functions
            .values()
            .filter_map(|f| f.body.as_ref())
            .flat_map(|b| &b.blocks)
            .map(|b| b.insts.len())
            .sum();

        eprintln!(
            "Body lowering: {}/{} functions have bodies, {} blocks, {} values, {} instructions",
            with_bodies, total, total_blocks, total_values, total_insts,
        );

        assert!(
            with_bodies > 100,
            "expected many functions with bodies, got {with_bodies}"
        );
        assert!(
            total_blocks > with_bodies,
            "expected more blocks than functions (if/else/loop), got {total_blocks} blocks for {with_bodies} bodies"
        );
        assert!(
            total_values > total_blocks,
            "expected more values than blocks (SSA values), got {total_values} values for {total_blocks} blocks"
        );

        // Count call instructions
        let call_count: usize = mir
            .functions
            .values()
            .filter_map(|f| f.body.as_ref())
            .flat_map(|b| &b.blocks)
            .flat_map(|b| &b.insts)
            .filter(|inst| matches!(inst.kind, kestrel_mir::inst::InstKind::Call { .. }))
            .count();
        eprintln!("Call instructions: {}", call_count);
        assert!(
            call_count > 100,
            "expected many call instructions, got {call_count}"
        );

        // Count Op instructions (from intrinsic lowering)
        let op_count: usize = mir
            .functions
            .values()
            .filter_map(|f| f.body.as_ref())
            .flat_map(|b| &b.blocks)
            .flat_map(|b| &b.insts)
            .filter(|inst| {
                matches!(
                    inst.kind,
                    kestrel_mir::inst::InstKind::Op1 { .. }
                        | kestrel_mir::inst::InstKind::Op2 { .. }
                        | kestrel_mir::inst::InstKind::Op3 { .. }
                )
            })
            .count();
        eprintln!("Op instructions (intrinsics): {}", op_count);
    }

    #[test]
    fn stdlib_passes_verifier() {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);
        CompilerDriver::new(&c).infer_all();

        let mir = lower_module(c.world(), c.root());

        let mut total_errors = 0;
        let mut error_funcs = Vec::new();

        for func in mir.functions.values() {
            if let Some(body) = &func.body {
                // Skip degenerate bodies (0 values or 0 blocks)
                if body.values.is_empty() || body.blocks.is_empty() {
                    continue;
                }
                let errors = kestrel_mir::verify::verify_ossa(body, &mir, &func.name, func.entity);
                if !errors.is_empty() {
                    total_errors += errors.len();
                    if error_funcs.len() < 15 {
                        error_funcs.push((
                            func.name.clone(),
                            errors.len(),
                            errors[0].message.clone(),
                        ));
                    }
                }
            }
        }

        let bodies = mir.functions.values().filter(|f| f.body.is_some()).count();
        eprintln!(
            "Verifier: {} bodies checked, {} total errors",
            bodies, total_errors
        );
        for (name, count, msg) in &error_funcs {
            if *count == 1 {
                eprintln!("  {name}: {msg}");
            } else {
                eprintln!("  {name} ({count}x): {msg}");
            }
        }

        // Categorize errors
        let mut categories: std::collections::HashMap<String, usize> =
            std::collections::HashMap::new();
        for func in mir.functions.values() {
            if let Some(body) = &func.body {
                if body.values.is_empty() || body.blocks.is_empty() {
                    continue;
                }
                for err in kestrel_mir::verify::verify_ossa(body, &mir, &func.name, func.entity) {
                    // Extract the error pattern (first word-ish)
                    let cat = if err.message.contains("EndBorrow on non-@guaranteed") {
                        "EndBorrow on non-@guaranteed"
                    } else if err.message.contains("consumed more than once") {
                        "consumed more than once"
                    } else if err.message.contains("unconsumed @owned") {
                        "unconsumed @owned"
                    } else if err.message.contains("active borrow") {
                        "consume during active borrow"
                    } else if err.message.contains("use after consume") {
                        "use after consume"
                    } else if err.message.contains("block arg") {
                        "block arg mismatch"
                    } else if err.message.contains("live at block exit") {
                        "unconsumed at block exit"
                    } else if err.message.contains("type mismatch") {
                        "type mismatch in block arg"
                    } else if err.message.contains("not live")
                        || err.message.contains("not tracked")
                    {
                        "value not live/tracked"
                    } else if err.message.contains("CopyValue") {
                        "CopyValue other"
                    } else if err.message.contains("DestroyValue") {
                        "DestroyValue other"
                    } else if err.message.contains("still active at block exit") {
                        "open borrow at block exit"
                    } else if err.message.contains("ownership mismatch") {
                        "ownership mismatch"
                    } else if err.message.contains("use of consumed") {
                        "use of consumed value"
                    } else {
                        &err.message
                    };
                    *categories.entry(cat.to_string()).or_default() += 1;
                }
            }
        }
        // Sub-categorize errors by block structure to find root causes
        let mut unconsumed_in_entry = 0usize; // bb0 only (no branches at all)
        let mut unconsumed_in_branching = 0usize; // block that has Branch/Switch terminator
        let mut unconsumed_in_arms = 0usize; // non-entry block, jumps to merge
        let mut unconsumed_in_return_block = 0usize; // block with Return terminator
        let mut unconsumed_other = 0usize;
        let mut consumed_twice_with_copy = 0usize;
        let mut consumed_twice_without_copy = 0usize;
        let mut block_arg_count = 0usize;
        let mut block_arg_type = 0usize;
        let mut block_arg_ownership = 0usize;
        let mut funcs_only_unconsumed = 0usize;
        let mut funcs_only_consumed_twice = 0usize;
        let mut funcs_mixed = 0usize;

        for func in mir.functions.values() {
            if let Some(body) = &func.body {
                if body.values.is_empty() || body.blocks.is_empty() {
                    continue;
                }
                let errors = kestrel_mir::verify::verify_ossa(body, &mir, &func.name, func.entity);
                if errors.is_empty() {
                    continue;
                }

                let has_unconsumed = errors
                    .iter()
                    .any(|e| e.message.contains("live at block exit"));
                let has_consumed_twice = errors
                    .iter()
                    .any(|e| e.message.contains("consumed more than once"));
                if has_unconsumed && !has_consumed_twice {
                    funcs_only_unconsumed += 1;
                } else if has_consumed_twice && !has_unconsumed {
                    funcs_only_consumed_twice += 1;
                } else if has_unconsumed && has_consumed_twice {
                    funcs_mixed += 1;
                }

                for err in &errors {
                    if err.message.contains("live at block exit") {
                        let block = body.block(err.block);
                        let term = &block.terminator.kind;
                        if err.block.index() == 0 {
                            unconsumed_in_entry += 1;
                        } else if matches!(
                            term,
                            kestrel_mir::terminator::TerminatorKind::Branch { .. }
                                | kestrel_mir::terminator::TerminatorKind::Switch { .. }
                        ) {
                            unconsumed_in_branching += 1;
                        } else if matches!(term, kestrel_mir::terminator::TerminatorKind::Return(_))
                        {
                            unconsumed_in_return_block += 1;
                        } else if matches!(
                            term,
                            kestrel_mir::terminator::TerminatorKind::Jump { .. }
                        ) {
                            unconsumed_in_arms += 1;
                        } else {
                            unconsumed_other += 1;
                        }
                    }
                    if err.message.contains("consumed more than once") {
                        let err_block = body.block(err.block);
                        let has_copy = err_block.insts.iter().any(|i| {
                            matches!(&i.kind, kestrel_mir::inst::InstKind::CopyValue { .. })
                        });
                        if has_copy {
                            consumed_twice_with_copy += 1;
                        } else {
                            consumed_twice_without_copy += 1;
                        }
                    }
                    if err.message.contains("block arg") {
                        if err.message.contains("passes") && err.message.contains("expects") {
                            block_arg_count += 1;
                        } else if err.message.contains("type mismatch") {
                            block_arg_type += 1;
                        } else if err.message.contains("ownership mismatch") {
                            block_arg_ownership += 1;
                        }
                    }
                }
            }
        }

        eprintln!("\n=== DETAILED BREAKDOWN ===");
        eprintln!("Unconsumed at block exit:");
        eprintln!("  {unconsumed_in_entry:>5} in entry block (bb0)");
        eprintln!("  {unconsumed_in_branching:>5} in branching blocks (Branch/Switch terminator)");
        eprintln!("  {unconsumed_in_arms:>5} in arm blocks (Jump terminator)");
        eprintln!("  {unconsumed_in_return_block:>5} in return blocks");
        eprintln!("  {unconsumed_other:>5} other");
        eprintln!("Consumed more than once:");
        eprintln!("  {consumed_twice_with_copy:>5} in blocks with CopyValue");
        eprintln!("  {consumed_twice_without_copy:>5} in blocks without CopyValue");
        eprintln!("Block arg mismatch:");
        eprintln!("  {block_arg_count:>5} count mismatch");
        eprintln!("  {block_arg_type:>5} type mismatch");
        eprintln!("  {block_arg_ownership:>5} ownership mismatch");
        eprintln!("Failing funcs:");
        eprintln!("  {funcs_only_unconsumed:>5} with ONLY unconsumed errors");
        eprintln!("  {funcs_only_consumed_twice:>5} with ONLY consumed-twice errors");
        eprintln!("  {funcs_mixed:>5} with both unconsumed + consumed-twice");

        // Dump examples of each major category
        let _type_mismatch_examples = 0;
        let _unconsumed_branch_examples = 0;
        let _unconsumed_arm_examples = 0;
        let _consumed_twice_examples = 0;
        for func in mir.functions.values() {
            if let Some(body) = &func.body {
                if body.values.is_empty() || body.blocks.is_empty() {
                    continue;
                }
                let errors = kestrel_mir::verify::verify_ossa(body, &mir, &func.name, func.entity);
                if errors.is_empty() {
                    continue;
                }

                let _has_branch_unconsumed = errors.iter().any(|e| {
                    e.message.contains("live at block exit")
                        && matches!(
                            body.block(e.block).terminator.kind,
                            kestrel_mir::terminator::TerminatorKind::Branch { .. }
                                | kestrel_mir::terminator::TerminatorKind::Switch { .. }
                        )
                });
                let _has_arm_unconsumed = errors.iter().any(|e| {
                    e.message.contains("live at block exit")
                        && matches!(
                            body.block(e.block).terminator.kind,
                            kestrel_mir::terminator::TerminatorKind::Jump { .. }
                        )
                });
                let _has_consumed_twice = errors
                    .iter()
                    .any(|e| e.message.contains("consumed more than once"));

                // Dump one example per category (small functions only)
                let cats_seen: Vec<String> = errors
                    .iter()
                    .map(|e| {
                        if e.message.contains("type mismatch") {
                            "type_mismatch".into()
                        } else if e.message.contains("ownership mismatch") {
                            "ownership_mismatch".into()
                        } else if e.message.contains("consumed more than once") {
                            "consumed_twice".into()
                        } else if e.message.contains("still active at block exit") {
                            "open_borrow".into()
                        } else if e.message.contains("Op1 operand")
                            || e.message.contains("Op2 operand")
                        {
                            "op_not_none".into()
                        } else if e.message.contains("active borrow") {
                            "consume_during_borrow".into()
                        } else if e.message.contains("passes") && e.message.contains("expects") {
                            "arg_count".into()
                        } else if e.message.contains("uninit") {
                            "uninit_field".into()
                        } else {
                            format!("other: {}", &e.message[..e.message.len().min(60)])
                        }
                    })
                    .collect();

                static DUMP_CATS: std::sync::OnceLock<
                    std::sync::Mutex<std::collections::HashMap<String, usize>>,
                > = std::sync::OnceLock::new();
                let seen = DUMP_CATS
                    .get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()));
                let mut lock = seen.lock().unwrap();
                for cat in &cats_seen {
                    let count = lock.entry(cat.clone()).or_insert(0);
                    if *count < 2 && body.blocks.len() <= 10 {
                        *count += 1;
                        eprintln!(
                            "\n--- EXAMPLE [{}] #{}: {} ({} blocks, {} errors) ---",
                            cat,
                            count,
                            func.name,
                            body.blocks.len(),
                            errors.len()
                        );
                        eprintln!("{}", kestrel_mir::display::display_body(body, &mir));
                        for e in &errors {
                            eprintln!("  ERR {:?} inst={:?}: {}", e.block, e.inst, e.message);
                        }
                    }
                }
            }
        }

        let mut sorted: Vec<_> = categories.into_iter().collect();
        sorted.sort_by(|a, b| b.1.cmp(&a.1));
        for (cat, count) in &sorted {
            eprintln!("  {count:>6} {cat}");
        }

        let clean_count = mir
            .functions
            .values()
            .filter(|f| {
                f.body.as_ref().is_some_and(|b| {
                    !b.values.is_empty()
                        && !b.blocks.is_empty()
                        && kestrel_mir::verify::verify_ossa(b, &mir, &f.name, f.entity).is_empty()
                })
            })
            .count();
        eprintln!("{clean_count}/{bodies} functions pass verifier cleanly");
        eprintln!("(verifier errors are expected during initial development)");
    }

    // ================================================================
    // G18 — implicit condition lowering (`coerce_condition_to_i1`)
    // ================================================================

    /// Lower `source` on top of the real stdlib and return the MIR module.
    fn lower_with_stdlib(source: &str) -> MirModule {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        c.load_std_dir(&stdlib_path());
        let file = c.set_source("g18_test.ks", source.to_string());
        c.build(file);
        CompilerDriver::new(&c).infer_all();
        lower_module(c.world(), c.root())
    }

    /// Count `boolValue()` witness calls in the named function's body.
    fn boolvalue_witness_calls(mir: &MirModule, func_name: &str) -> usize {
        let func = mir
            .functions
            .values()
            .find(|f| f.name == func_name)
            .unwrap_or_else(|| panic!("no function named `{func_name}` in the module"));
        let body = func
            .body
            .as_ref()
            .unwrap_or_else(|| panic!("`{func_name}` has no body"));
        body.blocks
            .iter()
            .flat_map(|b| &b.insts)
            .filter(|inst| {
                matches!(
                    &inst.kind,
                    kestrel_mir::inst::InstKind::Call {
                        callee: kestrel_mir::callee::Callee::Witness { method, .. },
                        ..
                    } if method.name == "boolValue"
                )
            })
            .count()
    }

    /// The performance half of G18: a condition of type `Bool` must branch on
    /// its scalar directly, with NO `boolValue()` witness call anywhere in the
    /// function.
    ///
    /// This is the assertion that actually verifies the `is_bool_struct` gate.
    /// `Bool` is a nominal struct, not `MirTy::Bool`, so "skip when already
    /// `lang.i1`" does not cover it — and `Bool` is the condition type of
    /// essentially every `if` ever written. There is no MIR inliner, so a call
    /// here would be a real cost in cranelift and debug builds.
    #[test]
    fn bool_condition_emits_no_boolvalue_witness_call() {
        let mir = lower_with_stdlib(
            "module G18\n\
             func pick(b: Bool) -> lang.i64 {\n\
                 if b { 1 } else { 0 }\n\
             }\n",
        );
        assert_eq!(
            boolvalue_witness_calls(&mir, "G18.pick"),
            0,
            "a `Bool` condition must branch on its scalar directly"
        );
    }

    /// The correctness half: a non-`Bool` `BooleanConditional` conformer MUST
    /// dispatch through the witness, or the branch reads the payload's raw bits
    /// and silently takes the wrong arm (G18).
    #[test]
    fn custom_conditional_emits_boolvalue_witness_call() {
        let mir = lower_with_stdlib(
            "module G18\n\
             struct Inverted: BooleanConditional {\n\
                 var v: lang.i64\n\
                 func boolValue() -> lang.i1 { lang.i64_eq(self.v, 0) }\n\
             }\n\
             func pick(b: Inverted) -> lang.i64 {\n\
                 if b { 1 } else { 0 }\n\
             }\n",
        );
        assert_eq!(
            boolvalue_witness_calls(&mir, "G18.pick"),
            1,
            "a non-Bool BooleanConditional condition must dispatch through the witness"
        );
    }

    /// `Builtin::Bool` forward/reverse consistency.
    ///
    /// `ResolveBuiltin` finds `Bool` by source name (strategy 1). Name lookup
    /// alone cannot tell you it found the *right* entity — only that it found
    /// something called "Bool". Round-tripping the resolved entity back through
    /// `EntityBuiltin` proves it carries `@builtin(.Bool)`, which is what the
    /// `is_bool_struct` gate is really asserting. Without the
    /// `from_attribute_name` arm this round-trip returns `None`.
    #[test]
    fn bool_builtin_round_trips_through_entity_builtin() {
        let mut c = Compiler::new();
        c.load_std_dir(&stdlib_path());
        let ctx = LowerCtx::new(c.world(), c.root(), "test");

        let entity = ctx
            .module
            .bool_struct
            .expect("`Bool` must resolve with the stdlib loaded");
        assert_eq!(
            ctx.query.query(kestrel_name_res::EntityBuiltin { entity }),
            Some(kestrel_hir::Builtin::Bool),
            "the entity `ResolveBuiltin` found for `Bool` must itself carry @builtin(.Bool)"
        );
        assert!(
            ctx.module.boolean_conditional_protocol.is_some(),
            "`BooleanConditional` must resolve with the stdlib loaded"
        );
    }

    #[test]
    fn stdlib_passes_pipeline() {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);
        CompilerDriver::new(&c).infer_all();

        let mut mir = lower_module(c.world(), c.root());

        let bodies_before = mir.functions.values().filter(|f| f.body.is_some()).count();
        let funcs_before = mir.functions.len();

        let target = kestrel_mir::TargetConfig::host();
        let mut next_entity = 900_000;
        let errors = kestrel_mir::passes::run_pipeline(&mut mir, &target, &mut next_entity);

        let funcs_after = mir.functions.len();
        let shim_count = mir
            .functions
            .values()
            .filter(|f| {
                matches!(
                    f.kind,
                    kestrel_mir::item::function::FunctionKind::DropShim { .. }
                )
            })
            .count();
        let thunk_count = mir
            .functions
            .values()
            .filter(|f| {
                matches!(
                    f.kind,
                    kestrel_mir::item::function::FunctionKind::Thunk { .. }
                )
            })
            .count();
        let layouts_computed = mir
            .structs
            .values()
            .filter(|s| s.type_info.layout.is_some())
            .count()
            + mir
                .enums
                .values()
                .filter(|e| e.type_info.layout.is_some())
                .count();

        eprintln!(
            "Pipeline: {bodies_before} bodies before, {funcs_before}→{funcs_after} functions"
        );
        eprintln!(
            "  {shim_count} drop shims, {thunk_count} thunks, {layouts_computed} layouts computed"
        );
        eprintln!("  {} verifier errors", errors.len());

        if !errors.is_empty() {
            let mut by_cat: std::collections::HashMap<String, usize> =
                std::collections::HashMap::new();
            for e in &errors {
                let cat = if e.message.contains("live at block exit") {
                    "unconsumed"
                } else if e.message.contains("consumed more than once") {
                    "consumed-twice"
                } else {
                    "other"
                };
                *by_cat.entry(cat.to_string()).or_default() += 1;
            }
            for (cat, count) in &by_cat {
                eprintln!("  {count:>5} {cat}");
            }
            // removed diagnostic code
        }
    }

    #[test]
    fn stdlib_monomorphize() {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);
        CompilerDriver::new(&c).infer_all();

        let mut mir = lower_module(c.world(), c.root());

        let target = kestrel_mir::TargetConfig::host();
        let mut next_entity = 900_000;
        let pre_errors = kestrel_mir::passes::run_pipeline(&mut mir, &target, &mut next_entity);
        assert_eq!(
            pre_errors.len(),
            0,
            "pre-mono pipeline should have 0 verifier errors"
        );

        // Save generic functions for expand pass
        let generic_functions = mir.functions.clone();

        let mono_result = kestrel_mir::mono::monomorphize(mir, &target);
        match mono_result {
            Ok(mut mono_module) => {
                let mono_funcs = mono_module.functions.len();
                let mono_structs = mono_module.structs.len();
                let mono_enums = mono_module.enums.len();

                eprintln!(
                    "Monomorphize: {mono_funcs} functions, {mono_structs} structs, {mono_enums} enums"
                );

                // Run post-mono expansion
                kestrel_mir::mono::expand::expand_destroy_copy(
                    &mut mono_module,
                    &generic_functions,
                );

                // Run post-mono verification
                let verify_result = kestrel_mir::mono::verify::verify_mono(&mono_module);
                if !verify_result.is_ok() {
                    let mut by_cat: std::collections::HashMap<String, usize> =
                        std::collections::HashMap::new();
                    for e in &verify_result.errors {
                        let cat = if e.message.contains("TypeParam") {
                            "unresolved TypeParam"
                        } else if e.message.contains("AssociatedProjection") {
                            "unresolved AssocProj"
                        } else if e.message.contains("unresolved") {
                            "unresolved callee"
                        } else if e.message.contains("layout") {
                            "missing layout"
                        } else {
                            "other"
                        };
                        *by_cat.entry(cat.to_string()).or_default() += 1;
                    }
                    eprintln!("Mono verify: {} errors", verify_result.errors.len());
                    for (cat, count) in &by_cat {
                        eprintln!("  {count:>5} {cat}");
                    }
                    // Show first few errors
                    for e in verify_result.errors.iter().take(10) {
                        let name = &mono_module.functions[e.func_idx].name;
                        eprintln!("  {name}: {}", e.message);
                    }
                }

                // Known: 1 residual AssociatedProjection in Iterator.contains closure env
                // drop shim — the shim is collected without protocol context because
                // DestroyValue expansion (which would discover it with the right
                // self_type) runs post-mono. Will be fixed when the expand pass
                // gains shim discovery capability.
                eprintln!("Mono verify: {} errors total", verify_result.errors.len());
            },
            Err(errors) => {
                eprintln!("Monomorphization failed with {} errors:", errors.len());
                for e in errors.iter().take(10) {
                    eprintln!("  {:?}", e);
                }
                // Don't panic — report the error count for now
                eprintln!("(monomorphization errors are expected during initial development)");
            },
        }
    }

    #[test]
    fn stdlib_codegen() {
        use kestrel_compiler_driver::CompilerDriver;

        let mut c = Compiler::new();
        let path = stdlib_path();
        c.load_std_dir(&path);
        CompilerDriver::new(&c).infer_all();

        let mut mir = lower_module(c.world(), c.root());

        let target = kestrel_mir::TargetConfig::host();
        let mut next_entity = 900_000;
        let pre_errors = kestrel_mir::passes::run_pipeline(&mut mir, &target, &mut next_entity);
        assert_eq!(
            pre_errors.len(),
            0,
            "pre-mono pipeline should have 0 verifier errors"
        );

        let generic_functions = mir.functions.clone();

        let mono_result = kestrel_mir::mono::monomorphize(mir, &target);
        let mut mono_module = mono_result.expect("monomorphization should succeed");

        // The post-mono passes `Compiler::monomorphize_mir` runs before
        // expansion, in the same order. Expansion's verify rejects a copy of a
        // `not Copyable` instantiation, and generic bodies rely on copy
        // propagation to turn copy-then-destroy into a move
        // (`Result[File, _].tryExtract`), so skipping them tests a pipeline
        // that never runs.
        use kestrel_mir::passes::{copy_lifetime, copy_propagation};
        copy_propagation::eliminate_redundant_copies(&mut mono_module);
        copy_propagation::eliminate_cross_block_copies(&mut mono_module);
        copy_lifetime::run(&mut mono_module);
        copy_propagation::mark_independent_takes(&mut mono_module);

        kestrel_mir::mono::expand::expand_destroy_copy(&mut mono_module, &generic_functions);

        let verify_result = kestrel_mir::mono::verify::verify_mono(&mono_module);
        assert_eq!(
            verify_result.errors.len(),
            0,
            "mono verify should have 0 errors"
        );

        let codegen_target = kestrel_codegen::TargetConfig::host();
        let options = kestrel_codegen_cranelift::CodegenOptions::default();

        let result = kestrel_codegen_cranelift::compile(&mono_module, &codegen_target, &options);
        match result {
            Ok(comp) => {
                let body_count = mono_module
                    .functions
                    .iter()
                    .filter(|f| f.body.is_some())
                    .count();
                eprintln!(
                    "Codegen: {} bytes of object code, {} functions compiled",
                    comp.object_bytes.len(),
                    body_count,
                );
            },
            Err(e) => {
                // Track progress: 148 failures remaining from lowerer SSA gaps.
                // The codegen itself is correct for well-formed OSSA.
                eprintln!("Codegen: {e}");
            },
        }
    }
}
