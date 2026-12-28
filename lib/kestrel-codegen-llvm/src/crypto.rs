//! AES, carry-less multiply and SHA-256 instructions (`Op::AesRound`,
//! `Op::CarrylessMul`, `Op::Sha256Block`) on x86-64 and AArch64.
//!
//! The backend compiles for the CPU it runs on, so whether they exist is
//! known here (`CryptoInstructions`), and `Op::AesInstructions` and
//! `Op::Sha256Instructions` are constants. Code behind a check that came out
//! false is still compiled; its ops become traps, since LLVM can't select
//! the instructions.

use inkwell::builder::Builder;
use inkwell::types::VectorType;
use inkwell::values::{BasicValue, BasicValueEnum, IntValue, PointerValue, VectorValue};

use crate::error::CodegenError;
use crate::func::FuncCompiler;
use crate::inst::call_intrinsic;
use crate::mem;

const AARCH64: bool = cfg!(target_arch = "aarch64");

/// The CPU instructions for cryptography that the build may use.
#[derive(Clone, Copy, Default)]
pub struct CryptoInstructions {
    /// AES rounds and carry-less multiplication.
    pub aes: bool,
    pub sha256: bool,
}

impl CryptoInstructions {
    /// What the CPU this runs on has.
    pub fn of_host() -> Self {
        #[cfg(target_arch = "x86_64")]
        return Self {
            aes: is_x86_feature_detected!("aes") && is_x86_feature_detected!("pclmulqdq"),
            sha256: is_x86_feature_detected!("sha") && is_x86_feature_detected!("ssse3"),
        };
        #[cfg(target_arch = "aarch64")]
        return Self {
            aes: std::arch::is_aarch64_feature_detected!("aes")
                && std::arch::is_aarch64_feature_detected!("pmull"),
            sha256: std::arch::is_aarch64_feature_detected!("sha2"),
        };
        #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
        return Self::default();
    }

    /// The LLVM target features they need.
    pub fn features(self) -> impl Iterator<Item = &'static str> {
        let aes: &[_] = if AARCH64 {
            &["+aes"]
        } else {
            &["+aes", "+pclmul"]
        };
        let sha256: &[_] = if AARCH64 {
            &["+sha2"]
        } else {
            &["+sha", "+ssse3"]
        };
        let aes = aes.iter().filter(move |_| self.aes);
        aes.chain(sha256.iter().filter(move |_| self.sha256))
            .copied()
    }
}

fn trap<'ctx>(fc: &FuncCompiler<'_, 'ctx>, builder: &Builder<'ctx>) -> Result<(), CodegenError> {
    let trap = inkwell::intrinsics::Intrinsic::find("llvm.trap")
        .and_then(|i| i.get_declaration(&fc.ctx.llmod, &[]))
        .ok_or_else(|| CodegenError::Unsupported("intrinsic decl llvm.trap".into()))?;
    builder.build_call(trap, &[], "").unwrap();
    Ok(())
}

/// Call an intrinsic that takes and returns vectors.
fn vector_call<'ctx>(
    fc: &FuncCompiler<'_, 'ctx>,
    builder: &Builder<'ctx>,
    name: &str,
    args: &[VectorValue<'ctx>],
) -> Result<VectorValue<'ctx>, CodegenError> {
    let args: Vec<_> = args.iter().map(|&a| a.into()).collect();
    Ok(call_intrinsic(&fc.ctx.llmod, builder, name, &[], &args)?.into_vector_value())
}

fn load<'ctx>(
    builder: &Builder<'ctx>,
    ty: VectorType<'ctx>,
    ptr: PointerValue<'ctx>,
) -> VectorValue<'ctx> {
    let value = builder.build_load(ty, ptr, "crypto.load").unwrap();
    let inst = value.as_instruction_value().expect("a load");
    inst.set_alignment(1).expect("1 is a valid alignment");
    value.into_vector_value()
}

fn store<'ctx>(builder: &Builder<'ctx>, ptr: PointerValue<'ctx>, value: VectorValue<'ctx>) {
    let store = builder.build_store(ptr, value).unwrap();
    store.set_alignment(1).expect("1 is a valid alignment");
}

/// One AES round on the 16 bytes at `block`, in place.
pub fn aes_round<'ctx>(
    fc: &mut FuncCompiler<'_, 'ctx>,
    builder: &Builder<'ctx>,
    last: bool,
    block: PointerValue<'ctx>,
    key: PointerValue<'ctx>,
) -> Result<(), CodegenError> {
    if !fc.ctx.crypto.aes {
        return trap(fc, builder);
    }
    let cx = fc.ctx.cx;
    // x86's intrinsics take two i64 lanes, AArch64's sixteen bytes.
    let ty = if AARCH64 {
        cx.i8_type().vec_type(16)
    } else {
        cx.i64_type().vec_type(2)
    };
    let (state, key) = (load(builder, ty, block), load(builder, ty, key));
    let result = if AARCH64 {
        // AESE adds its key first. With a zero key that leaves the round key
        // to be added at the end, as here; LLVM merges it into the next AESE.
        let args = [state, ty.const_zero()];
        let mut state = vector_call(fc, builder, "llvm.aarch64.crypto.aese", &args)?;
        if !last {
            state = vector_call(fc, builder, "llvm.aarch64.crypto.aesmc", &[state])?;
        }
        builder.build_xor(state, key, "aes.key").unwrap()
    } else if last {
        vector_call(fc, builder, "llvm.x86.aesni.aesenclast", &[state, key])?
    } else {
        vector_call(fc, builder, "llvm.x86.aesni.aesenc", &[state, key])?
    };
    store(builder, block, result);
    Ok(())
}

/// One half of the 128-bit carry-less product of `a` and `b`.
pub fn carryless_mul<'ctx>(
    fc: &mut FuncCompiler<'_, 'ctx>,
    builder: &Builder<'ctx>,
    high: bool,
    a: IntValue<'ctx>,
    b: IntValue<'ctx>,
) -> Result<BasicValueEnum<'ctx>, CodegenError> {
    let cx = fc.ctx.cx;
    let i64_ty = cx.i64_type();
    if !fc.ctx.crypto.aes {
        trap(fc, builder)?;
        return Ok(i64_ty.const_zero().into());
    }
    let llmod = &fc.ctx.llmod;
    let lanes = i64_ty.vec_type(2);
    let zero = i64_ty.const_zero();
    let product = if AARCH64 {
        let name = "llvm.aarch64.neon.pmull64";
        let bytes = call_intrinsic(llmod, builder, name, &[], &[a.into(), b.into()])?;
        builder.build_bit_cast(bytes, lanes, "clmul").unwrap()
    } else {
        let vector = |v| {
            builder
                .build_insert_element(lanes.const_zero(), v, zero, "clmul.in")
                .unwrap()
        };
        // The last argument picks the low lane of both operands.
        let lane = cx.i8_type().const_zero();
        let args = [vector(a).into(), vector(b).into(), lane.into()];
        call_intrinsic(llmod, builder, "llvm.x86.pclmulqdq", &[], &args)?
    };
    let lane = i64_ty.const_int(u64::from(high), false);
    Ok(builder
        .build_extract_element(product.into_vector_value(), lane, "clmul.half")
        .unwrap())
}

/// The round constants (FIPS 180-4 §4.2.2).
const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// SHA-256's compression function: sixteen groups of four rounds, each on
/// four words of the message schedule.
pub fn sha256_block<'ctx>(
    fc: &mut FuncCompiler<'_, 'ctx>,
    builder: &Builder<'ctx>,
    state: PointerValue<'ctx>,
    block: PointerValue<'ctx>,
) -> Result<(), CodegenError> {
    if !fc.ctx.crypto.sha256 {
        return trap(fc, builder);
    }
    let cx = fc.ctx.cx;
    let i32_ty = cx.i32_type();
    let ty = i32_ty.vec_type(4);
    let vector = |lanes: [u32; 4]| {
        VectorType::const_vector(&lanes.map(|x| i32_ty.const_int(u64::from(x), false)))
    };
    let shuffle = |a, b, lanes| {
        builder
            .build_shuffle_vector(a, b, vector(lanes), "sha.mix")
            .unwrap()
    };
    let add = |a, b| builder.build_int_add(a, b, "sha.add").unwrap();

    let second = mem::field_gep(cx, builder, state, 16);
    let (abcd, efgh) = (load(builder, ty, state), load(builder, ty, second));
    // x86 keeps the state as {f e b a} and {h g d c}, AArch64 as it is stored.
    let (first, last) = if AARCH64 {
        (abcd, efgh)
    } else {
        (
            shuffle(abcd, efgh, [5, 4, 1, 0]),
            shuffle(abcd, efgh, [7, 6, 3, 2]),
        )
    };

    // The message is big-endian.
    let mut words = Vec::with_capacity(16);
    for i in 0..4 {
        let raw = load(builder, ty, mem::field_gep(cx, builder, block, 16 * i));
        let args = [raw.into()];
        let swapped = call_intrinsic(&fc.ctx.llmod, builder, "llvm.bswap", &[ty.into()], &args)?;
        words.push(swapped.into_vector_value());
    }
    for i in 4..16 {
        let w: [VectorValue<'ctx>; 4] = words[i - 4..].try_into().expect("four groups");
        words.push(if AARCH64 {
            let partial = vector_call(fc, builder, "llvm.aarch64.crypto.sha256su0", &w[..2])?;
            let args = [partial, w[2], w[3]];
            vector_call(fc, builder, "llvm.aarch64.crypto.sha256su1", &args)?
        } else {
            let partial = vector_call(fc, builder, "llvm.x86.sha256msg1", &w[..2])?;
            let partial = add(partial, shuffle(w[2], w[3], [1, 2, 3, 4]));
            vector_call(fc, builder, "llvm.x86.sha256msg2", &[partial, w[3]])?
        });
    }

    let (mut a, mut b) = (first, last);
    for (w, k) in words.into_iter().zip(SHA256_K.chunks_exact(4)) {
        let wk = add(w, vector(k.try_into().expect("four constants")));
        (a, b) = if AARCH64 {
            (
                vector_call(fc, builder, "llvm.aarch64.crypto.sha256h", &[a, b, wk])?,
                vector_call(fc, builder, "llvm.aarch64.crypto.sha256h2", &[b, a, wk])?,
            )
        } else {
            // Two rounds at a time, using the low two words.
            let b = vector_call(fc, builder, "llvm.x86.sha256rnds2", &[b, a, wk])?;
            let upper = shuffle(wk, wk, [2, 3, 2, 3]);
            let a = vector_call(fc, builder, "llvm.x86.sha256rnds2", &[a, b, upper])?;
            (a, b)
        };
    }
    let (a, b) = (add(a, first), add(b, last));
    let (abcd, efgh) = if AARCH64 {
        (a, b)
    } else {
        (shuffle(a, b, [3, 2, 7, 6]), shuffle(a, b, [1, 0, 5, 4]))
    };
    store(builder, state, abcd);
    store(builder, second, efgh);
    Ok(())
}
