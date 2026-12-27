use kestrel_hecs::Entity;
use kestrel_span::Span;
use smallvec::SmallVec;

use crate::callee::Callee;
use crate::immediate::Immediate;
use crate::op::Op;
use crate::ty::{FnKind, ParamConvention};
use crate::{FieldIdx, TyId, ValueId, VariantIdx};

#[derive(Debug, Clone, PartialEq)]
pub struct CallArg {
    pub value: ValueId,
    pub convention: ParamConvention,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CalleeSite {
    Call,
    ApplyPartialTarget,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Instruction {
    pub kind: InstKind,
    pub span: Option<Span>,
}

impl Instruction {
    pub fn new(kind: InstKind) -> Self {
        Self { kind, span: None }
    }

    pub fn with_span(kind: InstKind, span: Span) -> Self {
        Self {
            kind,
            span: Some(span),
        }
    }
}

/// Why a slot is destroyed, which decides what the verifier asks of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DestroyWhy {
    /// Compiler cleanup of a slot known to be filled.
    Cleanup,
    /// Cleanup behind a drop flag. The slot may be empty here on every path
    /// (`var x: T; loop { if done() { return } x = f(); g(x) }` never returns
    /// with `x` filled): the flag is then always false and this never runs.
    Guarded,
    /// A source-level `deinit x;`. Only these are checked against live refs
    /// (E498): a scope-exit destroy under a live ref is the escape E494
    /// already reports.
    User,
}

#[derive(Debug, Clone, PartialEq)]
pub enum InstKind {
    // -- Value lifecycle --
    CopyValue {
        result: ValueId,
        operand: ValueId,
    },
    MoveValue {
        result: ValueId,
        operand: ValueId,
    },
    DestroyValue {
        operand: ValueId,
    },
    /// Relabel a frame-view closure at another view tier (`Normal ->
    /// Mutating`, or a bare function adopting its destination's tier). Both
    /// tiers share the 2-word layout; the operand is only read and remains the
    /// adapted value's backing owner.
    CoerceFnKind {
        result: ValueId,
        operand: ValueId,
        from: FnKind,
        to: FnKind,
    },

    // -- Borrowing --
    BeginBorrow {
        result: ValueId,
        operand: ValueId,
    },
    EndBorrow {
        operand: ValueId,
    },
    BeginMutBorrow {
        result: ValueId,
        operand: ValueId,
    },
    EndMutBorrow {
        operand: ValueId,
    },

    // -- Memory access --
    Load {
        result: ValueId,
        address: ValueId,
    },
    CopyAddr {
        result: ValueId,
        address: ValueId,
        ty: TyId,
    },
    Take {
        result: ValueId,
        address: ValueId,
        ty: TyId,
        /// Whether the moved-out value needs *independent* storage. `true`
        /// (the safe default) makes codegen memcpy an aggregate into a fresh
        /// slot; `false` lets it alias the source slot (zero-copy). Only the
        /// `mark_independent_takes` pass flips this to `false`, and only when
        /// the source slot is provably not re-initialized while the result is
        /// live (see passes/copy_propagation.rs). Scalars never alias.
        independent: bool,
    },
    BeginBorrowAddr {
        result: ValueId,
        address: ValueId,
        ty: TyId,
    },
    BeginMutBorrowAddr {
        result: ValueId,
        address: ValueId,
        ty: TyId,
    },
    StoreInit {
        address: ValueId,
        value: ValueId,
    },
    StoreAssign {
        address: ValueId,
        value: ValueId,
    },
    DestroyAddr {
        address: ValueId,
        ty: TyId,
        why: DestroyWhy,
    },

    // -- Enum discriminant --
    Discriminant {
        result: ValueId,
        operand: ValueId,
    },

    // -- Computation --
    Op1 {
        result: ValueId,
        op: Op,
        arg: ValueId,
    },
    Op2 {
        result: ValueId,
        op: Op,
        lhs: ValueId,
        rhs: ValueId,
    },
    Op3 {
        result: ValueId,
        op: Op,
        a: ValueId,
        b: ValueId,
        c: ValueId,
    },

    // -- Constants --
    Literal {
        result: ValueId,
        value: Immediate,
    },
    GlobalRef {
        result: ValueId,
        entity: Entity,
    },

    // -- Aggregates: construction --
    Struct {
        result: ValueId,
        ty: TyId,
        fields: Vec<(FieldIdx, ValueId)>,
    },
    Tuple {
        result: ValueId,
        elements: Vec<ValueId>,
    },
    Enum {
        result: ValueId,
        enum_ty: TyId,
        variant: VariantIdx,
        payload: Vec<ValueId>,
    },
    Array {
        result: ValueId,
        element_ty: TyId,
        elements: Vec<ValueId>,
    },

    // -- Aggregates: destructuring --
    StructExtract {
        result: ValueId,
        operand: ValueId,
        field: FieldIdx,
    },
    TupleExtract {
        result: ValueId,
        operand: ValueId,
        index: u32,
    },
    EnumPayload {
        result: ValueId,
        operand: ValueId,
        variant: VariantIdx,
        field: FieldIdx,
    },
    DestructureStruct {
        results: Vec<ValueId>,
        operand: ValueId,
    },
    DestructureTuple {
        results: Vec<ValueId>,
        operand: ValueId,
    },
    DestructureEnum {
        results: Vec<ValueId>,
        operand: ValueId,
        variant: VariantIdx,
    },

    // -- Calls --
    Call {
        result: Option<ValueId>,
        callee: Callee,
        args: Vec<CallArg>,
    },
    ApplyPartial {
        result: ValueId,
        /// The closure/thunk being partially applied. Pre-mono this is a
        /// `Callee::Direct` carrying the (generic) entity + type args; mono
        /// rewrites it to `Callee::Resolved(MonoFuncId)` exactly like a `Call`.
        /// Storing a bare `Entity` here is what let codegen bind every
        /// instantiation to the first thunk — see the mono `rewrite_callees`
        /// and `compile_apply_partial` handling.
        callee: Callee,
        /// The values packed into a freshly allocated stack environment
        /// (codegen owns the packing).
        captures: Vec<ValueId>,
    },

    // -- Address projection --
    FieldAddr {
        result: ValueId,
        base: ValueId,
        ty: TyId,
        field: FieldIdx,
    },

    // -- Special --
    Uninit {
        result: ValueId,
        ty: TyId,
    },
}

impl InstKind {
    /// Returns every callable referenced by this instruction.
    pub fn callees(&self) -> SmallVec<[(CalleeSite, &Callee); 1]> {
        let mut callees = SmallVec::new();
        match self {
            InstKind::Call { callee, .. } => callees.push((CalleeSite::Call, callee)),
            InstKind::ApplyPartial { callee, .. } => {
                callees.push((CalleeSite::ApplyPartialTarget, callee));
            },
            _ => {},
        }
        callees
    }

    /// Returns every callable referenced by this instruction for mutation.
    pub fn callees_mut(&mut self) -> SmallVec<[(CalleeSite, &mut Callee); 1]> {
        let mut callees = SmallVec::new();
        match self {
            InstKind::Call { callee, .. } => callees.push((CalleeSite::Call, callee)),
            InstKind::ApplyPartial { callee, .. } => {
                callees.push((CalleeSite::ApplyPartialTarget, callee));
            },
            _ => {},
        }
        callees
    }

    /// Returns the single result ValueId, if this instruction produces exactly one.
    pub fn result(&self) -> Option<ValueId> {
        match self {
            InstKind::CopyValue { result, .. }
            | InstKind::MoveValue { result, .. }
            | InstKind::CoerceFnKind { result, .. }
            | InstKind::BeginBorrow { result, .. }
            | InstKind::BeginMutBorrow { result, .. }
            | InstKind::Load { result, .. }
            | InstKind::CopyAddr { result, .. }
            | InstKind::Take { result, .. }
            | InstKind::BeginBorrowAddr { result, .. }
            | InstKind::BeginMutBorrowAddr { result, .. }
            | InstKind::Discriminant { result, .. }
            | InstKind::Op1 { result, .. }
            | InstKind::Op2 { result, .. }
            | InstKind::Op3 { result, .. }
            | InstKind::Literal { result, .. }
            | InstKind::GlobalRef { result, .. }
            | InstKind::Struct { result, .. }
            | InstKind::Tuple { result, .. }
            | InstKind::Enum { result, .. }
            | InstKind::Array { result, .. }
            | InstKind::StructExtract { result, .. }
            | InstKind::TupleExtract { result, .. }
            | InstKind::EnumPayload { result, .. }
            | InstKind::ApplyPartial { result, .. }
            | InstKind::FieldAddr { result, .. }
            | InstKind::Uninit { result, .. } => Some(*result),
            InstKind::Call { result, .. } => *result,
            InstKind::DestroyValue { .. }
            | InstKind::EndBorrow { .. }
            | InstKind::EndMutBorrow { .. }
            | InstKind::StoreInit { .. }
            | InstKind::StoreAssign { .. }
            | InstKind::DestroyAddr { .. }
            | InstKind::DestructureStruct { .. }
            | InstKind::DestructureTuple { .. }
            | InstKind::DestructureEnum { .. } => None,
        }
    }

    /// Returns all result ValueIds (handles multi-result destructure variants).
    pub fn results(&self) -> SmallVec<[ValueId; 4]> {
        match self {
            InstKind::DestructureStruct { results, .. }
            | InstKind::DestructureTuple { results, .. }
            | InstKind::DestructureEnum { results, .. } => results.iter().copied().collect(),
            other => {
                if let Some(r) = other.result() {
                    SmallVec::from_elem(r, 1)
                } else {
                    SmallVec::new()
                }
            },
        }
    }

    /// Returns all operand ValueIds read by this instruction.
    pub fn operands(&self) -> SmallVec<[ValueId; 4]> {
        match self {
            InstKind::CopyValue { operand, .. }
            | InstKind::MoveValue { operand, .. }
            | InstKind::CoerceFnKind { operand, .. }
            | InstKind::DestroyValue { operand }
            | InstKind::BeginBorrow { operand, .. }
            | InstKind::EndBorrow { operand }
            | InstKind::BeginMutBorrow { operand, .. }
            | InstKind::EndMutBorrow { operand }
            | InstKind::Discriminant { operand, .. }
            | InstKind::StructExtract { operand, .. }
            | InstKind::TupleExtract { operand, .. }
            | InstKind::EnumPayload { operand, .. }
            | InstKind::DestructureStruct { operand, .. }
            | InstKind::DestructureTuple { operand, .. }
            | InstKind::DestructureEnum { operand, .. } => SmallVec::from_elem(*operand, 1),
            InstKind::Load { address, .. } => SmallVec::from_elem(*address, 1),
            InstKind::CopyAddr { address, .. }
            | InstKind::Take { address, .. }
            | InstKind::BeginBorrowAddr { address, .. }
            | InstKind::BeginMutBorrowAddr { address, .. }
            | InstKind::DestroyAddr { address, .. } => SmallVec::from_elem(*address, 1),
            InstKind::StoreInit { address, value } | InstKind::StoreAssign { address, value } => {
                smallvec::smallvec![*address, *value]
            },
            InstKind::Op1 { arg, .. } => SmallVec::from_elem(*arg, 1),
            InstKind::Op2 { lhs, rhs, .. } => smallvec::smallvec![*lhs, *rhs],
            InstKind::Op3 { a, b, c, .. } => smallvec::smallvec![*a, *b, *c],
            InstKind::Literal { .. } | InstKind::GlobalRef { .. } => SmallVec::new(),
            InstKind::Struct { fields, .. } => fields.iter().map(|(_, v)| *v).collect(),
            InstKind::Tuple { elements, .. } | InstKind::Array { elements, .. } => {
                elements.iter().copied().collect()
            },
            InstKind::Enum { payload, .. } => payload.iter().copied().collect(),
            // The callee is read too when it is a value (`call @thick %f`):
            // a pass that misses it can delete the closure the call invokes.
            InstKind::Call { callee, args, .. } => callee
                .value()
                .into_iter()
                .chain(args.iter().map(|a| a.value))
                .collect(),
            InstKind::ApplyPartial { captures, .. } => captures.iter().copied().collect(),
            InstKind::FieldAddr { base, .. } => SmallVec::from_elem(*base, 1),
            InstKind::Uninit { .. } => SmallVec::new(),
        }
    }
}
