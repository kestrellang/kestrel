//! Per-function lowering.
//!
//! Value model (the central invariant, typed-`ptr`):
//!   - @owned scalar      -> the LLVM SSA value IS the scalar (i/f/`ptr` value)
//!   - @guaranteed scalar -> the value is a `ptr` ADDRESS of the scalar
//!     (`resolve_scalar` loads through it)
//!   - aggregate (any)    -> the value is a `ptr` ADDRESS of the memory
//!   - ZST                -> a null-`ptr` placeholder
//!
//! MIR block params become LLVM phi nodes (`block_phis`); the `Builder` is
//! threaded as a separate `&Builder` argument (never stored in the context) so
//! it never aliases the `&mut CodegenCtx` borrow.

use std::collections::HashMap;

use inkwell::basic_block::BasicBlock;
use inkwell::builder::Builder;
use inkwell::values::{AnyValue, BasicValueEnum, FunctionValue, PhiValue, PointerValue};

use kestrel_mir::ValueId;
use kestrel_mir::body::OssaBody;
use kestrel_mir::mono::{MonoFunction, MonoModule};
use kestrel_mir::value::Ownership;

use crate::abi::{self, PassMode, ReturnMode};
use crate::context::CodegenCtx;
use crate::error::CodegenError;
use crate::mem;
use crate::ty::TypeRepr;
use crate::{inst, terminator};

pub struct FuncCompiler<'a, 'ctx> {
    pub ctx: &'a mut CodegenCtx<'ctx>,
    pub func: &'ctx MonoFunction,
    pub body: &'ctx OssaBody,
    pub fn_value: FunctionValue<'ctx>,
    pub entry_block: BasicBlock<'ctx>,
    pub block_map: Vec<BasicBlock<'ctx>>,
    pub block_phis: Vec<Vec<PhiValue<'ctx>>>,
    pub value_map: HashMap<ValueId, BasicValueEnum<'ctx>>,
    /// sret destination address, set when the return mode is `Sret`.
    pub sret_ptr: Option<PointerValue<'ctx>>,
}

impl<'a, 'ctx> FuncCompiler<'a, 'ctx> {
    pub fn get_value(&self, id: ValueId) -> BasicValueEnum<'ctx> {
        *self.value_map.get(&id).unwrap_or_else(|| {
            let info = if id.index() < self.body.values.len() {
                let vd = &self.body.values[id.index()];
                format!("ty={:?} own={:?}", vd.ty, vd.ownership)
            } else {
                "OOB".into()
            };
            panic!(
                "ICE: ValueId {:?} ({}) not in value_map (func={})",
                id, info, self.func.name
            )
        })
    }

    /// Resolve a MIR value to its scalar form. A @guaranteed scalar is held as
    /// a `ptr` address, so it must be loaded; everything else is returned as-is.
    ///
    /// Representation contract for `MirTy::Ref`-typed values (stage 2b —
    /// mono substitution and shim destructures mint them; twin of the
    /// Cranelift comment): an @owned Ref value IS the pointer scalar; a
    /// @guaranteed Ref value is the address OF the ref slot. `repr(Ref)` is
    /// `Scalar(Ptr)`, so both fall out of the ordinary handling below —
    /// ref-SLOT stores/loads must instead use the slot-aware helpers (see
    /// `inst.rs`), never this function on a pointee-typed @guaranteed value.
    pub fn resolve_scalar(&mut self, builder: &Builder<'ctx>, id: ValueId) -> BasicValueEnum<'ctx> {
        let val = self.get_value(id);
        let ownership = self.body.values[id.index()].ownership;
        let ty = self.body.values[id.index()].ty;
        if ownership == Ownership::Guaranteed {
            let repr = self
                .ctx
                .tc
                .repr(ty, &self.ctx.module.ty_arena, self.ctx.module);
            if let TypeRepr::Scalar(t) = repr {
                let cx = self.ctx.cx;
                return mem::load(builder, t.llvm(cx), val.into_pointer_value(), "g").unwrap();
            }
        }
        val
    }

    pub fn map_value(&mut self, id: ValueId, val: BasicValueEnum<'ctx>) {
        self.value_map.insert(id, val);
    }

    /// Allocate a stack slot of `size` bytes aligned to `align`, returning its
    /// `ptr` address. The alloca is hoisted to the entry block (fixed stack-slot
    /// semantics — not re-allocated per loop iteration).
    pub fn alloca(&self, size: u64, align: u64) -> PointerValue<'ctx> {
        let cx = self.ctx.cx;
        let tmp = cx.create_builder();
        match self.entry_block.get_first_instruction() {
            Some(instr) => tmp.position_before(&instr),
            None => tmp.position_at_end(self.entry_block),
        }
        let arr_ty = cx.i8_type().array_type(size.max(1) as u32);
        let slot = tmp.build_alloca(arr_ty, "slot").unwrap();
        if let Some(instr) = slot.as_instruction() {
            let _ = instr.set_alignment(align.max(1) as u32);
        }
        slot
    }
}

pub fn compile_function<'ctx>(
    ctx: &mut CodegenCtx<'ctx>,
    func_idx: usize,
    fn_value: FunctionValue<'ctx>,
) -> Result<(), CodegenError> {
    let module: &'ctx MonoModule = ctx.module;
    let func = &module.functions[func_idx];
    let body = match &func.body {
        Some(b) => b,
        None => return Ok(()),
    };

    let cx = ctx.cx;
    let ptr_scalar = ctx.tc.ptr_scalar;

    let builder = cx.create_builder();

    // Create one LLVM block per MIR block.
    let mut block_map = Vec::with_capacity(body.blocks.len());
    for i in 0..body.blocks.len() {
        block_map.push(cx.append_basic_block(fn_value, &format!("bb{i}")));
    }
    let entry = block_map[body.entry.index()];

    let mut value_map: HashMap<ValueId, BasicValueEnum> = HashMap::new();
    let mut block_phis: Vec<Vec<PhiValue>> = (0..body.blocks.len()).map(|_| Vec::new()).collect();

    // Phi nodes for non-entry block params (entry params are function params).
    for (i, mir_block) in body.blocks.iter().enumerate() {
        if i == body.entry.index() {
            continue;
        }
        builder.position_at_end(block_map[i]);
        for param in &mir_block.params {
            let llty = if param.ownership == Ownership::Guaranteed {
                ptr_scalar.llvm(cx)
            } else {
                match ctx.tc.repr(param.ty, &module.ty_arena, module) {
                    TypeRepr::Scalar(t) => t.llvm(cx),
                    TypeRepr::Aggregate { .. } | TypeRepr::Zst => ptr_scalar.llvm(cx),
                }
            };
            let phi = builder.build_phi(llty, "phi").unwrap();
            value_map.insert(param.value, phi.as_basic_value());
            block_phis[i].push(phi);
        }
    }

    // Map function parameters in the entry block.
    builder.position_at_end(entry);
    let ret_repr = ctx.tc.repr(func.ret, &module.ty_arena, module);
    let ret_mode = abi::return_mode(ret_repr);

    let mut param_idx = 0u32;
    let sret_ptr = if matches!(ret_mode, ReturnMode::Sret) {
        let p = fn_value
            .get_nth_param(param_idx)
            .unwrap()
            .into_pointer_value();
        param_idx += 1;
        Some(p)
    } else {
        None
    };

    for i in 0..body.param_count.min(func.params.len()) {
        let value_id = ValueId::new(i);
        let param_ty = body.values[i].ty;
        let repr = ctx.tc.repr(param_ty, &module.ty_arena, module);
        match abi::param_pass_mode(func.params[i].convention, repr) {
            // ByVal: the scalar itself. ByRef: the `ptr` address. Both are the
            // nth LLVM param value as declared by `build_signature`.
            PassMode::ByVal(_) | PassMode::ByRef => {
                value_map.insert(value_id, fn_value.get_nth_param(param_idx).unwrap());
                param_idx += 1;
            },
            PassMode::Zst => {
                value_map.insert(value_id, mem::null_ptr(cx).into());
            },
        }
    }

    let mut fc = FuncCompiler {
        ctx,
        func,
        body,
        fn_value,
        entry_block: entry,
        block_map,
        block_phis,
        value_map,
        sret_ptr,
    };

    // A @guaranteed value is its address: a scalar a function value only
    // lends (`passes/thunk.rs`) arrives by value, so spill it to get one.
    for i in 0..body.param_count.min(func.params.len()) {
        let repr = fc.ctx.tc.repr(body.values[i].ty, &module.ty_arena, module);
        if body.values[i].ownership != Ownership::Guaranteed
            || !matches!(
                abi::param_pass_mode(func.params[i].convention, repr),
                PassMode::ByVal(_)
            )
        {
            continue;
        }
        let id = ValueId::new(i);
        let slot = fc.alloca(repr.size(), repr.align());
        mem::store(&builder, slot, fc.value_map[&id]).unwrap();
        fc.map_value(id, slot.into());
    }

    // Lower each block.
    for i in 0..fc.body.blocks.len() {
        builder.position_at_end(fc.block_map[i]);
        let block = &fc.body.blocks[i];
        let mut diverged = false;
        for instruction in &block.insts {
            if inst::compile_inst(&mut fc, &builder, &instruction.kind)? {
                diverged = true;
                break;
            }
        }
        if !diverged {
            terminator::compile_terminator(&mut fc, &builder, &block.terminator)?;
        }
    }

    if fc.ctx.options.emit_ir {
        let text = fc.fn_value.print_to_string().to_string();
        fc.ctx.ir_outputs.push((func.name.clone(), text));
    }

    Ok(())
}
