use kestrel_ast_builder::Intrinsic;
use kestrel_hecs::Entity;
use kestrel_hir::body::{HirCallArg, HirExprId};
use kestrel_mir::inst::InstKind;
use kestrel_mir::{
    DivGuard, FloatBits, FloatMathKind, FloatPredicateKind, Immediate, ImmediateKind, IntBits, Op,
    Signedness, ValueId,
};

use crate::body::OssaBodyCtx;

struct IntrinsicEntry {
    name: &'static str,
    op: Op,
    arity: u8,
}

static TABLE: &[IntrinsicEntry] = &[
    IntrinsicEntry {
        name: "i8_signed_mul_high",
        op: Op::MulHigh(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_mul_high",
        op: Op::MulHigh(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_mul_high",
        op: Op::MulHigh(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_mul_high",
        op: Op::MulHigh(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_mul_high",
        op: Op::MulHigh(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_mul_high",
        op: Op::MulHigh(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_mul_high",
        op: Op::MulHigh(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_mul_high",
        op: Op::MulHigh(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i1_eq",
        op: Op::BoolEq,
        arity: 2,
    },
    IntrinsicEntry {
        name: "i1_and",
        op: Op::BoolAnd,
        arity: 2,
    },
    IntrinsicEntry {
        name: "i1_or",
        op: Op::BoolOr,
        arity: 2,
    },
    IntrinsicEntry {
        name: "i1_not",
        op: Op::BoolNot,
        arity: 1,
    },
    IntrinsicEntry {
        name: "i8_add",
        op: Op::Add(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_sub",
        op: Op::Sub(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_mul",
        op: Op::Mul(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_add_overflows",
        op: Op::AddOverflows(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_add_overflows",
        op: Op::AddOverflows(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_sub_overflows",
        op: Op::SubOverflows(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_sub_overflows",
        op: Op::SubOverflows(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_mul_overflows",
        op: Op::MulOverflows(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_mul_overflows",
        op: Op::MulOverflows(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_div",
        op: Op::Div(IntBits::I8, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_rem",
        op: Op::Rem(IntBits::I8, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_div",
        op: Op::Div(IntBits::I8, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_rem",
        op: Op::Rem(IntBits::I8, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_neg",
        op: Op::Neg(IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i8_not",
        op: Op::Not(IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i8_eq",
        op: Op::Eq(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_ne",
        op: Op::Ne(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_lt",
        op: Op::Lt(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_le",
        op: Op::Le(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_gt",
        op: Op::Gt(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_ge",
        op: Op::Ge(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_lt",
        op: Op::Lt(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_le",
        op: Op::Le(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_gt",
        op: Op::Gt(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_ge",
        op: Op::Ge(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_and",
        op: Op::And(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_or",
        op: Op::Or(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_xor",
        op: Op::Xor(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_shl",
        op: Op::Shl(IntBits::I8),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_signed_shr",
        op: Op::Shr(IntBits::I8, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_unsigned_shr",
        op: Op::Shr(IntBits::I8, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i8_popcount",
        op: Op::Popcount(IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i8_clz",
        op: Op::Clz(IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i8_ctz",
        op: Op::Ctz(IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_add",
        op: Op::Add(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_sub",
        op: Op::Sub(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_mul",
        op: Op::Mul(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_add_overflows",
        op: Op::AddOverflows(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_add_overflows",
        op: Op::AddOverflows(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_sub_overflows",
        op: Op::SubOverflows(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_sub_overflows",
        op: Op::SubOverflows(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_mul_overflows",
        op: Op::MulOverflows(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_mul_overflows",
        op: Op::MulOverflows(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_div",
        op: Op::Div(IntBits::I16, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_rem",
        op: Op::Rem(IntBits::I16, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_div",
        op: Op::Div(IntBits::I16, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_rem",
        op: Op::Rem(IntBits::I16, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_neg",
        op: Op::Neg(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_not",
        op: Op::Not(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_eq",
        op: Op::Eq(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_ne",
        op: Op::Ne(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_lt",
        op: Op::Lt(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_le",
        op: Op::Le(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_gt",
        op: Op::Gt(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_ge",
        op: Op::Ge(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_lt",
        op: Op::Lt(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_le",
        op: Op::Le(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_gt",
        op: Op::Gt(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_ge",
        op: Op::Ge(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_and",
        op: Op::And(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_or",
        op: Op::Or(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_xor",
        op: Op::Xor(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_shl",
        op: Op::Shl(IntBits::I16),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_signed_shr",
        op: Op::Shr(IntBits::I16, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_unsigned_shr",
        op: Op::Shr(IntBits::I16, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i16_popcount",
        op: Op::Popcount(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_clz",
        op: Op::Clz(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_ctz",
        op: Op::Ctz(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i16_bswap",
        op: Op::Bswap(IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_add",
        op: Op::Add(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_sub",
        op: Op::Sub(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_mul",
        op: Op::Mul(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_add_overflows",
        op: Op::AddOverflows(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_add_overflows",
        op: Op::AddOverflows(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_sub_overflows",
        op: Op::SubOverflows(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_sub_overflows",
        op: Op::SubOverflows(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_mul_overflows",
        op: Op::MulOverflows(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_mul_overflows",
        op: Op::MulOverflows(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_div",
        op: Op::Div(IntBits::I32, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_rem",
        op: Op::Rem(IntBits::I32, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_div",
        op: Op::Div(IntBits::I32, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_rem",
        op: Op::Rem(IntBits::I32, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_neg",
        op: Op::Neg(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_not",
        op: Op::Not(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_eq",
        op: Op::Eq(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_ne",
        op: Op::Ne(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_lt",
        op: Op::Lt(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_le",
        op: Op::Le(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_gt",
        op: Op::Gt(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_ge",
        op: Op::Ge(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_lt",
        op: Op::Lt(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_le",
        op: Op::Le(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_gt",
        op: Op::Gt(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_ge",
        op: Op::Ge(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_and",
        op: Op::And(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_or",
        op: Op::Or(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_xor",
        op: Op::Xor(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_shl",
        op: Op::Shl(IntBits::I32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_signed_shr",
        op: Op::Shr(IntBits::I32, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_unsigned_shr",
        op: Op::Shr(IntBits::I32, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i32_popcount",
        op: Op::Popcount(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_clz",
        op: Op::Clz(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_ctz",
        op: Op::Ctz(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i32_bswap",
        op: Op::Bswap(IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_add",
        op: Op::Add(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_sub",
        op: Op::Sub(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_mul",
        op: Op::Mul(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_add_overflows",
        op: Op::AddOverflows(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_add_overflows",
        op: Op::AddOverflows(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_sub_overflows",
        op: Op::SubOverflows(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_sub_overflows",
        op: Op::SubOverflows(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_mul_overflows",
        op: Op::MulOverflows(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_mul_overflows",
        op: Op::MulOverflows(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_div",
        op: Op::Div(IntBits::I64, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_rem",
        op: Op::Rem(IntBits::I64, Signedness::Signed, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_div",
        op: Op::Div(IntBits::I64, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_rem",
        op: Op::Rem(IntBits::I64, Signedness::Unsigned, DivGuard::Checked),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_neg",
        op: Op::Neg(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_not",
        op: Op::Not(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_eq",
        op: Op::Eq(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_ne",
        op: Op::Ne(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_lt",
        op: Op::Lt(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_le",
        op: Op::Le(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_gt",
        op: Op::Gt(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_ge",
        op: Op::Ge(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_lt",
        op: Op::Lt(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_le",
        op: Op::Le(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_gt",
        op: Op::Gt(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_ge",
        op: Op::Ge(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_and",
        op: Op::And(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_or",
        op: Op::Or(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_xor",
        op: Op::Xor(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_shl",
        op: Op::Shl(IntBits::I64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_signed_shr",
        op: Op::Shr(IntBits::I64, Signedness::Signed),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_unsigned_shr",
        op: Op::Shr(IntBits::I64, Signedness::Unsigned),
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_popcount",
        op: Op::Popcount(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_clz",
        op: Op::Clz(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_ctz",
        op: Op::Ctz(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "i64_bswap",
        op: Op::Bswap(IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_i16",
        op: Op::IntWiden(IntBits::I8, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_i32",
        op: Op::IntWiden(IntBits::I8, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_i64",
        op: Op::IntWiden(IntBits::I8, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_i32",
        op: Op::IntWiden(IntBits::I16, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_i64",
        op: Op::IntWiden(IntBits::I16, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_i64",
        op: Op::IntWiden(IntBits::I32, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_i32",
        op: Op::IntTruncate(IntBits::I64, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_i16",
        op: Op::IntTruncate(IntBits::I64, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_i8",
        op: Op::IntTruncate(IntBits::I64, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_i16",
        op: Op::IntTruncate(IntBits::I32, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_i8",
        op: Op::IntTruncate(IntBits::I32, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_i8",
        op: Op::IntTruncate(IntBits::I16, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_i16",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_i32",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_i64",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_i32",
        op: Op::IntUnsignedWiden(IntBits::I16, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_i64",
        op: Op::IntUnsignedWiden(IntBits::I16, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_i64",
        op: Op::IntUnsignedWiden(IntBits::I32, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_i8",
        op: Op::IntTruncate(IntBits::I16, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_i8",
        op: Op::IntTruncate(IntBits::I32, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_i16",
        op: Op::IntTruncate(IntBits::I32, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_i8",
        op: Op::IntTruncate(IntBits::I64, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_i16",
        op: Op::IntTruncate(IntBits::I64, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_i32",
        op: Op::IntTruncate(IntBits::I64, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_add",
        op: Op::FAdd(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_sub",
        op: Op::FSub(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_mul",
        op: Op::FMul(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_div",
        op: Op::FDiv(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_neg",
        op: Op::FNeg(FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_add",
        op: Op::FAdd(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_sub",
        op: Op::FSub(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_mul",
        op: Op::FMul(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_div",
        op: Op::FDiv(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_neg",
        op: Op::FNeg(FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_eq",
        op: Op::FEq(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_ne",
        op: Op::FNe(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_lt",
        op: Op::FLt(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_le",
        op: Op::FLe(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_gt",
        op: Op::FGt(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_ge",
        op: Op::FGe(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_eq",
        op: Op::FEq(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_ne",
        op: Op::FNe(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_lt",
        op: Op::FLt(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_le",
        op: Op::FLe(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_gt",
        op: Op::FGt(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_ge",
        op: Op::FGe(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "cast_i64_f64",
        op: Op::IntToFloat(IntBits::I64, FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_f32",
        op: Op::IntToFloat(IntBits::I32, FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_f64",
        op: Op::IntToFloat(IntBits::I32, FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f64_i64",
        op: Op::FloatToInt(FloatBits::F64, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f32_i32",
        op: Op::FloatToInt(FloatBits::F32, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f32_i64",
        op: Op::FloatToInt(FloatBits::F32, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_f32",
        op: Op::IntToFloat(IntBits::I64, FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f32_f64",
        op: Op::FloatWiden(FloatBits::F32, FloatBits::F64),
        arity: 1,
    },
    // Casts between every integer width/signedness pair and between signed
    // integers and floats (the seeder's `cast_<from>_<to>` cross product;
    // `seed_cast_ops` skips the pairs no `Op` can express). The SOURCE's
    // signedness picks sign- vs zero-extension, as in the rows above.
    IntrinsicEntry {
        name: "cast_f32_i16",
        op: Op::FloatToInt(FloatBits::F32, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f32_i8",
        op: Op::FloatToInt(FloatBits::F32, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f64_i16",
        op: Op::FloatToInt(FloatBits::F64, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f64_i32",
        op: Op::FloatToInt(FloatBits::F64, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f64_i8",
        op: Op::FloatToInt(FloatBits::F64, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_f32",
        op: Op::IntToFloat(IntBits::I16, FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_f64",
        op: Op::IntToFloat(IntBits::I16, FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_u32",
        op: Op::IntWiden(IntBits::I16, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_u64",
        op: Op::IntWiden(IntBits::I16, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i16_u8",
        op: Op::IntTruncate(IntBits::I16, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_u16",
        op: Op::IntTruncate(IntBits::I32, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_u64",
        op: Op::IntWiden(IntBits::I32, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i32_u8",
        op: Op::IntTruncate(IntBits::I32, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_u16",
        op: Op::IntTruncate(IntBits::I64, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_u32",
        op: Op::IntTruncate(IntBits::I64, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i64_u8",
        op: Op::IntTruncate(IntBits::I64, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_f32",
        op: Op::IntToFloat(IntBits::I8, FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_f64",
        op: Op::IntToFloat(IntBits::I8, FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_u16",
        op: Op::IntWiden(IntBits::I8, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_u32",
        op: Op::IntWiden(IntBits::I8, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_i8_u64",
        op: Op::IntWiden(IntBits::I8, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_u32",
        op: Op::IntUnsignedWiden(IntBits::I16, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_u64",
        op: Op::IntUnsignedWiden(IntBits::I16, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u16_u8",
        op: Op::IntTruncate(IntBits::I16, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_u16",
        op: Op::IntTruncate(IntBits::I32, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_u64",
        op: Op::IntUnsignedWiden(IntBits::I32, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u32_u8",
        op: Op::IntTruncate(IntBits::I32, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_u16",
        op: Op::IntTruncate(IntBits::I64, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_u32",
        op: Op::IntTruncate(IntBits::I64, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u64_u8",
        op: Op::IntTruncate(IntBits::I64, IntBits::I8),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_u16",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I16),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_u32",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_u8_u64",
        op: Op::IntUnsignedWiden(IntBits::I8, IntBits::I64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "cast_f64_f32",
        op: Op::FloatTruncate(FloatBits::F64, FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_floor",
        op: Op::FloatMath(FloatBits::F32, FloatMathKind::Floor),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_ceil",
        op: Op::FloatMath(FloatBits::F32, FloatMathKind::Ceil),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_round",
        op: Op::FloatMath(FloatBits::F32, FloatMathKind::Round),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_trunc",
        op: Op::FloatMath(FloatBits::F32, FloatMathKind::Trunc),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_sqrt",
        op: Op::FloatMath(FloatBits::F32, FloatMathKind::Sqrt),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_floor",
        op: Op::FloatMath(FloatBits::F64, FloatMathKind::Floor),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_ceil",
        op: Op::FloatMath(FloatBits::F64, FloatMathKind::Ceil),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_round",
        op: Op::FloatMath(FloatBits::F64, FloatMathKind::Round),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_trunc",
        op: Op::FloatMath(FloatBits::F64, FloatMathKind::Trunc),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_sqrt",
        op: Op::FloatMath(FloatBits::F64, FloatMathKind::Sqrt),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_fma",
        op: Op::FloatFma(FloatBits::F32),
        arity: 3,
    },
    IntrinsicEntry {
        name: "f64_fma",
        op: Op::FloatFma(FloatBits::F64),
        arity: 3,
    },
    IntrinsicEntry {
        name: "f32_copysign",
        op: Op::FloatCopysign(FloatBits::F32),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f64_copysign",
        op: Op::FloatCopysign(FloatBits::F64),
        arity: 2,
    },
    IntrinsicEntry {
        name: "f32_to_bits",
        op: Op::FloatToBits(FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_to_bits",
        op: Op::FloatToBits(FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_from_bits",
        op: Op::BitsToFloat(FloatBits::F32),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_from_bits",
        op: Op::BitsToFloat(FloatBits::F64),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_is_nan",
        op: Op::FloatPred(FloatBits::F32, FloatPredicateKind::IsNan),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_is_nan",
        op: Op::FloatPred(FloatBits::F64, FloatPredicateKind::IsNan),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f32_is_infinite",
        op: Op::FloatPred(FloatBits::F32, FloatPredicateKind::IsInfinite),
        arity: 1,
    },
    IntrinsicEntry {
        name: "f64_is_infinite",
        op: Op::FloatPred(FloatBits::F64, FloatPredicateKind::IsInfinite),
        arity: 1,
    },
    IntrinsicEntry {
        name: "ptr_offset",
        op: Op::PtrOffset,
        arity: 2,
    },
    IntrinsicEntry {
        name: "ptr_to_address",
        op: Op::PtrToAddress,
        arity: 1,
    },
    IntrinsicEntry {
        name: "ptr_is_null",
        op: Op::PtrIsNull,
        arity: 1,
    },
    IntrinsicEntry {
        name: "ref_to_ptr",
        op: Op::RefToPtr,
        arity: 1,
    },
    IntrinsicEntry {
        name: "str_ptr",
        op: Op::StrPtr,
        arity: 1,
    },
    IntrinsicEntry {
        name: "str_len",
        op: Op::StrLen,
        arity: 1,
    },
    IntrinsicEntry {
        name: "atomic_add",
        op: Op::AtomicAdd,
        arity: 2,
    },
    IntrinsicEntry {
        name: "atomic_sub",
        op: Op::AtomicSub,
        arity: 2,
    },
    IntrinsicEntry {
        name: "aes_round",
        op: Op::AesRound { last: false },
        arity: 2,
    },
    IntrinsicEntry {
        name: "aes_last_round",
        op: Op::AesRound { last: true },
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_clmul_low",
        op: Op::CarrylessMul { high: false },
        arity: 2,
    },
    IntrinsicEntry {
        name: "i64_clmul_high",
        op: Op::CarrylessMul { high: true },
        arity: 2,
    },
    IntrinsicEntry {
        name: "sha256_block",
        op: Op::Sha256Block,
        arity: 2,
    },
];

/// Split a `<base>_unchecked` intrinsic name into its base entry name and the
/// guard flag. `<base>_unchecked` reuses the base div/rem `TABLE` entry with its
/// guards dropped, rather than 16 near-duplicate rows, so it stays in lockstep
/// with the checked entries.
///
/// A function rather than an inline `strip_suffix` because the coverage test
/// below must resolve names exactly the way `try_intrinsic` does — reading the
/// rule off the source text instead reported all 16 `_unchecked` names as
/// unlowerable when every one of them works.
fn split_unchecked(name: &str) -> (&str, bool) {
    match name.strip_suffix("_unchecked") {
        Some(base) => (base, true),
        None => (name, false),
    }
}

#[cfg(test)]
mod coverage_tests {
    use super::split_unchecked;
    use kestrel_ast_builder::{Name, NodeKind, seed_lang_module};
    use kestrel_hecs::{Entity, World};

    /// Every name `seed_lang_module` declares under `lang.`, collected by
    /// actually running the seeder — the seeder builds names with cross-product
    /// loops, so there is no static list to read.
    fn seeded_intrinsic_names() -> Vec<String> {
        let mut world = World::new();
        let root = world.spawn();
        let lang = seed_lang_module(&mut world, root);

        let mut names = Vec::new();
        let mut stack: Vec<Entity> = world.children_of(lang).to_vec();
        while let Some(e) = stack.pop() {
            stack.extend_from_slice(world.children_of(e));
            if world.get::<NodeKind>(e) != Some(&NodeKind::Function) {
                continue;
            }
            if let Some(Name(n)) = world.get::<Name>(e) {
                names.push(n.clone());
            }
        }
        names.sort();
        names.dedup();
        names
    }

    /// Every `lang.*` intrinsic the AST builder declares must be reachable by
    /// `try_intrinsic`, which dispatches on the name through several `match`
    /// blocks plus the `TABLE` fallback.
    ///
    /// The check is "does this name appear as a string literal in this file",
    /// deliberately: the two sides are a cross-product loop in
    /// `kestrel-ast-builder/src/lang_module.rs` and hand-written arms here, and
    /// nothing else relates them. A name absent from this source cannot
    /// possibly be lowered, so the test cannot fail spuriously.
    ///
    /// A seeded name that reaches no arm makes `try_intrinsic` return `None`;
    /// the call stays a `Callee::Direct` to a bodyless `Intrinsic` entity and
    /// dies at post-mono verification. Verified against `lang.cast_i64_u8`:
    ///
    /// ```text
    /// bug: internal compiler error: post-mono verify failed in
    /// '_K0N4_Test4_mainERi8' at bb0[4]: Call Callee::Direct not resolved to
    /// Callee::Resolved (callee='lang.cast_i64_u8' ...)
    /// ```
    ///
    /// So this fails loudly rather than miscompiling — but it is an ICE where
    /// a diagnostic belongs, and the seeder advertises 121 intrinsics that
    /// cannot be called. Either lower them or stop seeding them.
    #[test]
    fn every_seeded_intrinsic_has_a_lowering() {
        let source = include_str!("intrinsic.rs");
        let seeded = seeded_intrinsic_names();
        assert!(
            seeded.len() > 50,
            "seeder produced only {} names — the walk is broken",
            seeded.len()
        );

        let missing: Vec<&String> = seeded
            .iter()
            .filter(|n| {
                // Resolve the name the way `try_intrinsic` does before looking
                // for it, or every `_unchecked` name reads as unlowerable.
                let (base, _) = split_unchecked(n);
                !source.contains(&format!("\"{base}\""))
            })
            .collect();

        assert!(
            missing.is_empty(),
            "{} of {} seeded `lang.*` intrinsics have no lowering arm in \
             kestrel-mir-lower/src/body/call/intrinsic.rs — calling any of \
             these ICEs at post-mono verify (Callee::Direct not resolved). \
             Either add a lowering arm or stop seeding the name:\n  {}",
            missing.len(),
            seeded.len(),
            missing
                .iter()
                .map(|s| s.as_str())
                .collect::<Vec<_>>()
                .join("\n  ")
        );
    }
}

pub(crate) fn try_intrinsic(
    bctx: &mut OssaBodyCtx,
    expr_id: HirExprId,
    callee_expr: HirExprId,
    callee_entity: Entity,
    args: &[HirCallArg],
) -> Option<ValueId> {
    bctx.ctx.world.get::<Intrinsic>(callee_entity)?;
    let name = bctx
        .ctx
        .world
        .get::<kestrel_ast_builder::Name>(callee_entity)?
        .0
        .clone();

    if name == "panic" || name == "panic_unwind" {
        bctx.emit_panic("panic");
        return Some(bctx.emit_literal(Immediate::unit()));
    }

    match name.as_str() {
        "f32_infinity" => {
            return Some(
                bctx.emit_literal(Immediate::new(ImmediateKind::FloatInfinity(FloatBits::F32))),
            );
        },
        "f64_infinity" => {
            return Some(
                bctx.emit_literal(Immediate::new(ImmediateKind::FloatInfinity(FloatBits::F64))),
            );
        },
        "f32_nan" => {
            return Some(
                bctx.emit_literal(Immediate::new(ImmediateKind::FloatNan(FloatBits::F32))),
            );
        },
        "f64_nan" => {
            return Some(
                bctx.emit_literal(Immediate::new(ImmediateKind::FloatNan(FloatBits::F64))),
            );
        },
        _ => {},
    }

    let mut type_args = bctx.resolve_type_args(expr_id);
    if type_args.is_empty() {
        type_args = bctx.resolve_type_args(callee_expr);
    }
    match name.as_str() {
        // `*_val` measure the pointee at runtime: mono folds a sized pointee
        // to the static answer and reads an unsized one's function table
        // (`kestrel_mir::mono::fat`).
        "sizeof_val" | "alignof_val" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let ptr = bctx.lower_expr(args.first()?.value);
            let op = if name == "sizeof_val" {
                Op::SizeOfVal(ty_arg)
            } else {
                Op::AlignOfVal(ty_arg)
            };
            return Some(bctx.emit_op1(op, ptr, result_ty));
        },
        // Mono picks the table's clone word or the clone thunk at `T`.
        "clone_val_into" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            crate::existential::clone_thunk(bctx.ctx)?;
            let src = bctx.lower_expr(args.first()?.value);
            let dst = bctx.lower_expr(args.get(1)?.value);
            return Some(bctx.emit_op2(Op::CloneIntoVal(ty_arg), src, dst, result_ty));
        },
        "ptr_with_meta" => {
            let result_ty = bctx.resolve_expr_type(expr_id);
            let addr = bctx.lower_expr(args.first()?.value);
            let from = bctx.lower_expr(args.get(1)?.value);
            return Some(bctx.emit_op2(Op::PtrWithMeta(result_ty), addr, from, result_ty));
        },
        "sizeof" | "alignof" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let op = if name.starts_with("sizeof") {
                Op::SizeOf(ty_arg)
            } else {
                Op::AlignOf(ty_arg)
            };
            let unit = bctx.emit_literal(Immediate::unit());
            return Some(bctx.emit_op1(op, unit, result_ty));
        },
        // Folded to a constant at mono, once `T`'s copy behavior is concrete.
        "is_bitwise" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let unit = bctx.emit_literal(Immediate::unit());
            return Some(bctx.emit_op1(Op::IsBitwise(ty_arg), unit, result_ty));
        },
        "overflow_checks" | "aes_instructions" | "sha256_instructions" => {
            let result_ty = bctx.resolve_expr_type(expr_id);
            let op = match name.as_str() {
                "aes_instructions" => Op::AesInstructions,
                "sha256_instructions" => Op::Sha256Instructions,
                _ => Op::OverflowChecks,
            };
            let unit = bctx.emit_literal(Immediate::unit());
            return Some(bctx.emit_op1(op, unit, result_ty));
        },
        "ptr_null" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let unit = bctx.emit_literal(Immediate::unit());
            return Some(bctx.emit_op1(Op::PtrNull(ty_arg), unit, result_ty));
        },
        "ptr_to" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            return Some(bctx.emit_op1(Op::PtrTo(ty_arg), arg, result_ty));
        },
        // `(ptr, count)` viewed as a fat `ptr[slice[T]]`: the count sits in
        // the word a raw existential keeps its table in.
        "slice_from_parts" => {
            let result_ty = bctx.resolve_expr_type(expr_id);
            let ptr = bctx.lower_expr(args.first()?.value);
            let count = bctx.lower_expr(args.get(1)?.value);
            let i8_ty = bctx.ctx.module.ty_arena.i8();
            let raw = bctx.ctx.module.ty_arena.pointer(i8_ty);
            let data = bctx.emit_op1(Op::PtrCast(i8_ty), ptr, raw);
            let meta = bctx.emit_op1(Op::PtrFromAddress(i8_ty), count, raw);
            let pair_ty = bctx.ctx.module.ty_arena.tuple(vec![raw, raw]);
            let pair = bctx.emit_tuple(pair_ty, vec![data, meta]);
            return Some(bctx.emit_op1(Op::FatPtr(result_ty), pair, result_ty));
        },
        // A fat slice pointer's second word, as an integer.
        "slice_count" => {
            let result_ty = bctx.resolve_expr_type(expr_id);
            let ptr = bctx.lower_expr(args.first()?.value);
            let i8_ty = bctx.ctx.module.ty_arena.i8();
            let raw = bctx.ctx.module.ty_arena.pointer(i8_ty);
            let meta = bctx.emit_op1(Op::FatWord(1), ptr, raw);
            return Some(bctx.emit_op1(Op::PtrToAddress, meta, result_ty));
        },
        "ptr_from_address" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            return Some(bctx.emit_op1(Op::PtrFromAddress(ty_arg), arg, result_ty));
        },
        "ptr_read" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            // PtrRead produces @guaranteed. Tracked in scope so
            // EndBorrow fires at scope exit, not at the next call.
            let view = bctx.alloc_guaranteed(result_ty, arg);
            bctx.push_inst(InstKind::Op1 {
                result: view,
                op: Op::PtrRead(ty_arg),
                arg,
            });
            bctx.track_borrow(view);
            return Some(view);
        },
        "ptr_take" => {
            // Consuming move-out of the pointee → a MIR `Take` (owned, memcpy
            // into a fresh slot). Emitted at lowering, after the move checker,
            // so producing an @owned non-Copyable value here is legal (no E503).
            let ty_arg = *type_args.first()?;
            let arg = bctx.lower_expr(args.first()?.value);
            return Some(bctx.emit_take(arg, ty_arg));
        },
        "ptr_mut_borrow" => {
            // Mutable by-reference view of the pointee. Lowered exactly like
            // `ptr_read`: a @guaranteed `Op1(PtrRead)` whose result "represents
            // data living at the resolved address" — codegen `resolve_scalar`s
            // the pointer arg (loading through a @guaranteed field access like
            // `self._raw`) to the actual pointee address. The difference from
            // `ptr_read` is purely at the use site: `Pointer.withMut` passes this
            // @guaranteed view as a `mutating` (MutBorrow) closure arg, so the
            // closure mutates the pointee in place — no clone, no write-back.
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            let view = bctx.alloc_guaranteed(result_ty, arg);
            bctx.push_inst(InstKind::Op1 {
                result: view,
                op: Op::PtrRead(ty_arg),
                arg,
            });
            bctx.track_borrow(view);
            return Some(view);
        },
        "ptr_ref" | "ptr_mut_ref" => {
            // Stage-1 reference bridge: a borrow view of the pointee, shaped
            // exactly like `ptr_mut_borrow` above, plus THE provenance stamp —
            // PointerDerived is the escape-checker root that may escape
            // returns ("inherits the pointer's contract", gaps §10.3). The
            // result type is already the PEELED pointee (expression types
            // never carry MirTy::Ref).
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            let view = bctx.alloc_guaranteed(result_ty, arg);
            bctx.stamp_root(
                view,
                kestrel_mir::value::RootProvenance::PointerDerived {
                    mutable: name == "ptr_mut_ref",
                },
            );
            bctx.push_inst(InstKind::Op1 {
                result: view,
                op: Op::PtrRead(ty_arg),
                arg,
            });
            bctx.track_borrow(view);
            // Direct `lang.ptr_ref(..)` calls get the same single-use ref
            // lifetime machinery as ret_borrow call results.
            bctx.ref_results.insert(view);
            return Some(view);
        },
        "drop_in_place" => {
            let ty_arg = *type_args.first()?;
            let arg = bctx.lower_expr(args.first()?.value);
            bctx.push_inst(kestrel_mir::inst::InstKind::DestroyAddr {
                address: arg,
                ty: ty_arg,
                why: kestrel_mir::inst::DestroyWhy::Cleanup,
            });
            return Some(bctx.emit_literal(Immediate::unit()));
        },
        "ptr_write" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let ptr = bctx.lower_expr(args.first()?.value);
            // Consume the value — PtrWrite moves it into the destination address.
            let val = bctx.lower_expr_for_consuming(args.get(1)?.value);
            bctx.consume(val);
            return Some(bctx.emit_op2(Op::PtrWrite(ty_arg), ptr, val, result_ty));
        },
        "cast_ptr" => {
            let ty_arg = type_args.get(1).or(type_args.first()).copied()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let arg = bctx.lower_expr(args.first()?.value);
            return Some(bctx.emit_op1(Op::PtrCast(ty_arg), arg, result_ty));
        },
        "stack_alloc" => {
            let ty_arg = *type_args.first()?;
            let result_ty = bctx.resolve_expr_type(expr_id);
            let count = bctx.lower_expr(args.first()?.value);
            return Some(bctx.emit_op1(Op::StackAlloc(ty_arg), count, result_ty));
        },
        _ => {},
    }

    let (lookup_name, unchecked) = split_unchecked(name.as_str());
    let entry = TABLE.iter().find(|e| e.name == lookup_name)?;
    let op = if unchecked {
        match entry.op {
            Op::Div(b, s, _) => Op::Div(b, s, DivGuard::Unchecked),
            Op::Rem(b, s, _) => Op::Rem(b, s, DivGuard::Unchecked),
            other => other,
        }
    } else {
        entry.op
    };
    let result_ty = bctx.resolve_expr_type(expr_id);

    match entry.arity {
        1 => {
            let arg = bctx.lower_expr(args.first()?.value);
            Some(bctx.emit_op1(op, arg, result_ty))
        },
        2 => {
            let lhs = bctx.lower_expr(args.first()?.value);
            let rhs = bctx.lower_expr(args.get(1)?.value);
            Some(bctx.emit_op2(op, lhs, rhs, result_ty))
        },
        3 => {
            let a = bctx.lower_expr(args.first()?.value);
            let b = bctx.lower_expr(args.get(1)?.value);
            let c = bctx.lower_expr(args.get(2)?.value);
            Some(bctx.emit_op3(op, a, b, c, result_ty))
        },
        _ => None,
    }
}
