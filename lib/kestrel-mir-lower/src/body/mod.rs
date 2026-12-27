pub mod box_member;
pub mod call;
pub mod closure;
pub(crate) mod closure_type;
pub mod control;
pub(crate) mod erased_view;
mod existential;
pub mod expr;
pub(crate) mod indirect;
pub mod literal;
pub mod partial_move;
pub mod pattern;
pub mod place;
pub mod stmt;

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use kestrel_hecs::Entity;
use kestrel_hir::body::{HirBlock, HirBody, HirExpr, HirExprId, HirStmt};
use kestrel_hir::res::LocalId as HirLocalId;
use kestrel_mir::block::BlockParam;
use kestrel_mir::body::OssaBody;
use kestrel_mir::callee::Callee;
use kestrel_mir::inst::{CallArg, InstKind, Instruction};
use kestrel_mir::terminator::{SwitchArm, Terminator, TerminatorKind};
use kestrel_mir::value::{Ownership, RootProvenance, ValueDef};
use kestrel_mir::{
    BlockId, CopyBehavior, FieldIdx, Immediate, MirTy, Op, ParamConvention, TyId, ValueId,
    VariantIdx,
};
use kestrel_reporting::{Diagnostic, Label};
use kestrel_span::Span;
use kestrel_type_infer::captures::{ClosureCaptureMap, PlaceKey};
use kestrel_type_infer::result::TypedBody;

use crate::context::LowerCtx;
use crate::ty::{lower_resolved_ty, lower_resolved_ty_preserving, lower_type};

pub(crate) struct LoopInfo {
    pub header_block: BlockId,
    pub exit_block: BlockId,
    pub label: Option<String>,
    pub scope_depth: usize,
    /// Number of slots in the loop's tracker. Break takes the first
    /// N values from the active tracker to thread to the exit block.
    pub tracker_len: usize,
    /// `var` init-states at each `break` (the loop's only exits), joined at
    /// the exit block: a var moved before a break is uninit after the loop.
    pub break_var_inits: Vec<Vec<(HirLocalId, VarState)>>,
}

pub(crate) enum HirRef<'a> {
    Borrowed(&'a HirBody),
    // Arc, not a deep copy: queries hand out shared HirBody allocations.
    Owned(Arc<HirBody>),
}

impl std::ops::Deref for HirRef<'_> {
    type Target = HirBody;
    fn deref(&self) -> &HirBody {
        match self {
            HirRef::Borrowed(r) => r,
            HirRef::Owned(o) => o,
        }
    }
}

pub(crate) enum TypedRef<'a> {
    Borrowed(&'a TypedBody),
    // Arc, not a deep copy: queries hand out shared TypedBody allocations.
    Owned(Arc<TypedBody>),
}

impl std::ops::Deref for TypedRef<'_> {
    type Target = TypedBody;
    fn deref(&self) -> &TypedBody {
        match self {
            TypedRef::Borrowed(r) => r,
            TypedRef::Owned(o) => o,
        }
    }
}

/// How a local variable is bound: directly as an SSA value, or
/// indirectly through a stack address (for mutable vars/mutating params).
#[derive(Clone, Copy)]
pub(crate) enum LocalBinding {
    Ssa(ValueId),
    Var(ValueId),
}

/// How a captured *projected place* (`self.cap`) is presented inside a closure
/// body — the place-capture twin of [`LocalBinding`].
///
/// - `Value`: the env field holds the place's VALUE (a snapshot taken at
///   creation). Owning tiers, and the historical single tier.
/// - `Addr`: the env field holds a `Pointer[T]` INTO the enclosing frame — the
///   view tier. Reads load through it at each use (so a write between calls,
///   or reentrantly during one, is observed) and writes store back through it.
#[derive(Clone, Copy)]
pub(crate) enum PlaceCapture {
    Value(ValueId),
    Addr(ValueId),
}

impl LocalBinding {
    pub fn value(self) -> ValueId {
        match self {
            LocalBinding::Ssa(v) | LocalBinding::Var(v) => v,
        }
    }
}

/// What kind of function body we're lowering — determines receiver type
/// resolution and field store semantics.
#[derive(Clone)]
pub(crate) enum BodyContext {
    Normal,
    ProtocolExtension,
    Initializer { self_addr: ValueId },
    ProtocolExtensionInit { self_addr: ValueId },
}

impl BodyContext {
    pub fn is_protocol_extension(&self) -> bool {
        matches!(
            self,
            BodyContext::ProtocolExtension | BodyContext::ProtocolExtensionInit { .. }
        )
    }

    pub fn init_self_addr(&self) -> Option<ValueId> {
        match self {
            BodyContext::Initializer { self_addr }
            | BodyContext::ProtocolExtensionInit { self_addr } => Some(*self_addr),
            _ => None,
        }
    }
}

/// Static initialization state of a `var` (address) slot — whether the slot
/// still owns a value at a given program point. Mirrors Swift's Definite
/// Initialization availability: `DefInit` (owns a value), `DefUninit` (moved out /
/// `load [take]`'d), and `MaybeUninit` (consumed on some control-flow paths only),
/// which is reconciled with a runtime drop flag (Swift's `dynamic_lifetime`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum VarInit {
    DefInit,
    MaybeUninit,
    DefUninit,
}

impl VarInit {
    /// Lattice join over reaching control-flow edges.
    pub fn join(self, other: VarInit) -> VarInit {
        use VarInit::*;
        match (self, other) {
            (DefInit, DefInit) => DefInit,
            (DefUninit, DefUninit) => DefUninit,
            _ => MaybeUninit,
        }
    }
}

/// One field path of a `var` that this body may move out on its own
/// (`plan_partial_moves`). Its state and flag mirror the whole var's until the
/// path itself is moved or reinitialized.
#[derive(Clone, Debug)]
pub(crate) struct PathState {
    pub path: Vec<FieldIdx>,
    pub init: VarInit,
    /// In-memory presence flag (`true` = the field holds a value), allocated
    /// where the var is declared so it dominates every exit.
    pub flag: ValueId,
}

/// Static init-state of a `var`: the whole slot, plus each tracked field path
/// (index-aligned with its `ScopeEntry::Var::paths`). Joined at merges.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct VarState {
    pub whole: VarInit,
    pub paths: Vec<VarInit>,
}

impl VarState {
    pub fn join(&self, other: &VarState) -> VarState {
        VarState {
            whole: self.whole.join(other.whole),
            paths: self
                .paths
                .iter()
                .zip(&other.paths)
                .map(|(a, b)| a.join(*b))
                .collect(),
        }
    }
}

#[derive(Clone)]
pub(crate) enum ScopeEntry {
    Owned(ValueId),
    Var {
        addr: ValueId,
        ty: TyId,
        /// Whether the slot currently owns a value (drives scope-exit destroy).
        init: VarInit,
        /// In-memory `Bool` drop-flag slot (original pointer) for a
        /// conditionally-moved var; `None` for vars that are never conditionally
        /// moved. `true` in memory = slot owns a value (must drop).
        flag: Option<ValueId>,
        /// Stable identity of the slot across block-merge rebinds (`addr` itself is
        /// stable today, but reads key by the HIR local). `None` for self/params.
        local: Option<HirLocalId>,
        /// `true` for an inout-borrow slot (a `mutating self`/`mutating arg`
        /// param): the address is a @guaranteed pointer into the *caller's*
        /// storage, so it participates in init-state tracking (so whole-slot
        /// stores drop-vs-StoreInit correctly) but must NOT be DestroyAddr'd at
        /// scope exit — the caller owns and drops the value.
        borrowed: bool,
        /// Field paths this body may move out (partial moves). Empty for
        /// nearly every var; non-empty paths make scope exit drop per field
        /// once any path's state differs from the whole slot's.
        paths: Vec<PathState>,
    },
    /// @guaranteed borrow needing EndBorrow at scope exit.
    Borrow(ValueId),
}

pub(crate) struct ScopeFrame {
    pub entries: Vec<ScopeEntry>,
}

#[derive(Clone)]
pub(crate) struct ScopeSnapshot {
    pub scopes: Vec<Vec<ScopeEntry>>,
    pub local_map: HashMap<HirLocalId, LocalBinding>,
    pub tracker: LiveTracker,
    /// Init-body `self`-field definite-init states (see `field_inits`). Saved/
    /// restored with the scope so each branch arm re-derives from the pre-branch
    /// state; the merge then joins the arms via `fold_field_inits`. Without this
    /// a then-arm's `DefInit` would leak into the else-arm and turn its first
    /// `store_init` into a `store_assign` over uninitialized memory (#154).
    pub field_inits: Vec<(FieldIdx, VarInit)>,
}

/// Tracks a fixed set of @owned values across control flow merges.
///
/// Created at the entry of an if/match with the current live @owned values.
/// The slot count never changes — only the current ValueId per slot updates
/// when values are rebound at block boundaries. This ensures the merge block
/// always receives the correct number of arguments, regardless of what values
/// are created or consumed during arm execution.
#[derive(Clone)]
struct TrackerSlot {
    value: ValueId,
    ty: TyId,
    ownership: Ownership,
    /// False once the value has been moved/consumed. Dead slots keep their
    /// position so callers can reason about liveness positionally across
    /// nested control flow (which rebinds slots in place), but are excluded
    /// from `values()` / `descs()` so they are no longer forwarded.
    alive: bool,
}

#[derive(Clone)]
pub(crate) struct LiveTracker {
    slots: Vec<TrackerSlot>,
}

impl LiveTracker {
    pub fn from_live(live: &[(ValueId, TyId, Ownership)]) -> Self {
        Self {
            slots: live
                .iter()
                .map(|&(value, ty, ownership)| TrackerSlot {
                    value,
                    ty,
                    ownership,
                    alive: true,
                })
                .collect(),
        }
    }

    /// Current values to forward as block args (alive slots only).
    pub fn values(&self) -> Vec<ValueId> {
        self.slots
            .iter()
            .filter(|s| s.alive)
            .map(|s| s.value)
            .collect()
    }

    /// Type descriptors for creating block params (alive slots only).
    pub fn descs(&self) -> Vec<(TyId, Ownership)> {
        self.slots
            .iter()
            .filter(|s| s.alive)
            .map(|s| (s.ty, s.ownership))
            .collect()
    }

    /// Update slots when entering a new block whose params replace old values.
    pub fn rebind(&mut self, old: &[ValueId], new: &[ValueId]) {
        for slot in &mut self.slots {
            if let Some(pos) = old.iter().position(|&v| v == slot.value) {
                slot.value = new[pos];
            }
        }
    }

    /// Number of values currently forwarded (alive slots).
    pub fn len(&self) -> usize {
        self.slots.iter().filter(|s| s.alive).count()
    }

    /// Positional view over all slots (alive and dead) as `(current value,
    /// alive)`, used to reconcile divergent liveness at a branch merge.
    pub fn slot_states(&self) -> Vec<(ValueId, bool)> {
        self.slots.iter().map(|s| (s.value, s.alive)).collect()
    }

    /// Mark a value dead (e.g. when it has been moved) so it is no longer
    /// forwarded. The slot keeps its position for positional liveness checks.
    pub fn remove(&mut self, value: ValueId) {
        for slot in &mut self.slots {
            if slot.value == value {
                slot.alive = false;
            }
        }
    }

    /// Whether `value` is still alive in the forwarded set.
    #[allow(dead_code)]
    pub fn contains(&self, value: ValueId) -> bool {
        self.slots.iter().any(|s| s.alive && s.value == value)
    }
}

/// Exit state of one branch/arm that reaches a merge. `slots[i]` is the
/// `(current value, alive)` of the i-th pre-branch live value at the exit —
/// `alive == false` means the value was moved/consumed on this edge. Shared by
/// `lower_if` (control.rs) and `lower_match` (pattern.rs).
pub(crate) struct ArmExit {
    pub block: BlockId,
    pub result: ValueId,
    pub slots: Vec<(ValueId, bool)>,
    /// Static init-state of each in-scope `var` (by HIR local) at this arm's exit,
    /// for drop-flag reconciliation at the merge.
    pub var_inits: Vec<(HirLocalId, VarState)>,
    /// Static init-state of each tracked `self` field (init bodies only) at this
    /// arm's exit, joined by `fold_field_inits` at the merge (#154).
    pub field_inits: Vec<(FieldIdx, VarInit)>,
}

pub(crate) struct OssaBodyCtx<'a, 'w> {
    pub ctx: &'a mut LowerCtx<'w>,
    pub hir: HirRef<'a>,
    pub typed: Option<TypedRef<'a>>,
    pub func_entity: Entity,
    pub body_context: BodyContext,
    pub body: OssaBody,
    pub current_block: Option<BlockId>,
    pub local_map: HashMap<HirLocalId, LocalBinding>,
    pub loop_stack: Vec<LoopInfo>,
    pub scope_stack: Vec<ScopeFrame>,
    pub tracker: LiveTracker,
    pub deferred_end_borrows: Vec<ValueId>,
    pub temp_counter: u32,
    pub current_span: Option<Span>,
    /// Remaining use count per SSA local — decremented on each lower_expr.
    /// When the count hits zero, the local is moved instead of copied.
    local_use_counts: HashMap<HirLocalId, usize>,
    /// Like `local_use_counts`, but a whole-local assignment target
    /// (`self = .None`) is a write, not a read — the move-or-copy decision
    /// in `is_single_use` asks about reads only.
    local_read_counts: HashMap<HirLocalId, usize>,
    /// Place-based closure capture plan for this body, keyed by closure
    /// `HirExprId`. Computed once (post-inference) and consumed by
    /// `lower_closure_expr`. Arc-shared with the query memo cache.
    pub(crate) captures: Arc<ClosureCaptureMap>,
    /// Which field paths of which locals this body moves out on their own
    /// (`plan_partial_moves`), computed once at `lower_body` entry.
    pub(crate) partial: Arc<partial_move::PartialMovePlan>,
    /// Inside a closure body: how each captured *place* (e.g. `self.cap`) is
    /// presented. Consulted when lowering reads/borrows so projected captures
    /// go through the env instead of projecting from a (non-captured)
    /// receiver. Whole-local captures use `local_map` instead. Saved/restored
    /// across nested closure bodies like `local_map`.
    pub(crate) place_capture_map: HashMap<PlaceKey, PlaceCapture>,
    /// Inside a closure body: whole locals captured by VIEW. They are bound
    /// to the defining frame's slot address (`LocalBinding::Var`), but this
    /// frame does not own that slot — it may alias a caller's borrow, and the
    /// closure may run again — so a consuming read copies, never moves out.
    /// Saved/restored across nested closure bodies like `local_map`.
    pub(crate) view_captured_locals: HashSet<HirLocalId>,
    /// Closure-literal call arguments whose read captures overlap a
    /// `mutating` argument of the same call: closure expr → (captured local,
    /// address of its call-time copy). Filled by
    /// `prepare_closure_arg_snapshots`, consumed by `lower_closure_expr`.
    pub(crate) closure_arg_snapshots: HashMap<HirExprId, Vec<(HirLocalId, ValueId)>>,
    /// While lowering a match that moves only its bound parts: the
    /// scrutinee's root local and each moving binding's full field path.
    pub(crate) active_match_moves: Option<(HirLocalId, Vec<(HirLocalId, Vec<FieldIdx>)>)>,
    /// Per-droppable-`self`-field drop-flag tracking in an init body: one entry
    /// per droppable stored field, as `(field index, substituted field type,
    /// drop-flag pointer)`. Populated for EVERY init with droppable fields (see
    /// `setup_init_field_flags`). The flag is set `true` when `self.f = v` runs;
    /// it is consulted both to flag-guard-drop the field at a failable-init
    /// failure `return` AND to drop the old value on a `MaybeUninit`
    /// reassignment. Empty in non-init bodies.
    pub(crate) init_field_flags: Vec<(FieldIdx, TyId, ValueId)>,
    /// Compile-time definite-initialization state of each droppable `self` field
    /// in an init body (the `VarInit` lattice, mirroring `var` slots): `DefUninit`
    /// until first assigned, `DefInit` after a definite assignment, `MaybeUninit`
    /// where reaching edges disagree (joined by `fold_field_inits` at merges).
    /// Drives the `self.f = v` store: `DefUninit` → `store_init`; `DefInit` →
    /// `store_assign` (drops the old value, #154); `MaybeUninit` → flag-guarded
    /// drop + `store_init`. Empty outside init bodies / for non-droppable fields.
    pub(crate) field_inits: Vec<(FieldIdx, VarInit)>,
    /// Maps an original ValueId to its current SSA representative after a
    /// block-boundary rebind. A call-argument value materialized *before* a
    /// control-flow sibling arg (`if`/`try`/`match`) is threaded through the
    /// new blocks and renamed at the merge; the held `CallArg` still names the
    /// pre-merge value. `emit_call_inner` resolves each arg (and indirect
    /// callee) value through this map so the emitted `Call` references the
    /// merged value rather than one stranded at a predecessor block's exit.
    /// Single source of truth: every cross-block rename funnels through
    /// `rebind_scope_values`, which records the mapping here.
    pub(crate) value_forwarding: HashMap<ValueId, ValueId>,
    /// Whether this body returns a borrowed reference (`-> &T`, the
    /// ret_borrow ABI). Gates `prepare_return_value` and the
    /// `set_terminator` carve-out. Saved/restored across closure bodies
    /// (closures can never ret_borrow — E491 rejects the function type).
    pub(crate) ret_borrow: bool,
    /// Set by `lower_expr_for_return` just before lowering an `if`/`match`/
    /// block whose value leaves the function, and taken (reset) by the
    /// first `lower_if`/`lower_match`/`lower_hir_block` entered. Their arm
    /// tails are then return positions too, so a bare `var` there is moved
    /// out, not copied. One-shot: anything nested reads it as false.
    pub(crate) return_tail: bool,
    /// The current `lower_match`'s arms are return positions (taken from
    /// `return_tail`). Saved/restored per match, read by its arm leaves.
    pub(crate) match_arms_return: bool,
    /// Locals named as a bare value in a return position reached through
    /// `if`/`match`/block arms (`if c { o } else { … }` as the function's
    /// tail or a `return` value). Such a local may be moved out on one path
    /// only, so it gets a drop flag at its declaration
    /// (see [`collect_return_tail_locals`]).
    pub(crate) return_tail_locals: HashSet<HirLocalId>,
    /// @guaranteed results of ret_borrow calls in this body. A ref is
    /// intra-block in stage 1: force-ending one at a non-Return terminator
    /// is the E497 "ref across a control-flow merge" error, not a silent
    /// EndBorrow. Per-body value ids — saved/restored across closures.
    pub(crate) ref_results: std::collections::HashSet<ValueId>,
    /// Named ref bindings (`let r = &expr;`, stage 1.5 item 2): the
    /// binding's @guaranteed value → its HIR local. Members are ALSO in
    /// `ref_results`; this map marks them MULTI-USE — value-context reads
    /// copy WITHOUT ending the borrow (`end_ref_if_single_use`), statement
    /// sweeps spare them, and lexical scope exit / terminators own their
    /// end. Saved/restored across closures.
    pub(crate) ref_binding_vals: HashMap<ValueId, HirLocalId>,
    /// Arg borrows a ret_borrow call left open for its result: ref → the
    /// call's @guaranteed args. They exist only to keep the ref's possible
    /// roots alive, so they end with the ref (`end_ref`) instead of at
    /// scope exit — otherwise `let x = xs(0); xs` would take `xs` while
    /// the subscript's receiver borrow is still open. Saved/restored
    /// across closures.
    pub(crate) ref_arg_borrows: HashMap<ValueId, Vec<ValueId>>,
    /// Remaining HIR reads per ref-binding local — decremented once per
    /// read expr (`note_binding_read`). A binding live at an inside-fn
    /// terminator with remaining > 0 is the E497 binding error (bindings
    /// never cross blocks); remaining == 0 ends silently.
    pub(crate) ref_binding_remaining: HashMap<HirLocalId, usize>,
    /// Scope depth each ref binding was declared at: a shared-ref `var` may
    /// only be rebound there (a nested rebind would cross a merge, E497).
    pub(crate) ref_binding_depth: HashMap<HirLocalId, usize>,
    /// Read exprs already counted against `ref_binding_remaining` — a
    /// re-lowered expr (desugar duplication) must not double-decrement.
    ref_binding_reads: std::collections::HashSet<kestrel_hir::body::HirExprId>,
    /// Stage 1.5 get→op→set writebacks pending after the owning call.
    /// Pushed by `try_lower_accessor_place_mut`'s fallback (the receiver of
    /// a mutating operation is a get/set member: the element was copied out
    /// through `get` into a temp slot); drained WATERMARK-SCOPED by the call
    /// emitters right after their call, so a nested call in a sibling
    /// argument can't steal an outer writeback. A statement-boundary
    /// drain(0) is the safety net — a dropped writeback is a lost write.
    pub(crate) pending_writebacks: Vec<PendingWriteback>,
    /// Derived address → its storage anchor (the chain's base: a param
    /// address or var slot). A `FieldAddr` result is an owned TEMP that is
    /// destroyed at scope exit; a borrow through it semantically borrows the
    /// underlying STORAGE, so `emit_begin_(mut_)borrow_addr` records the
    /// anchor as `borrow_source` — otherwise destroying the temp while a
    /// returned borrow still chains to it is a verify consume-while-borrowed
    /// ICE (and E498 would blame the temp instead of the real storage).
    pub(crate) addr_anchors: HashMap<ValueId, ValueId>,
    /// Borrowed arguments that peeled through `Indirection`: the final view
    /// → the wrapper receiver it was lent from, its type, and the read
    /// chain. `snapshot_overlapping_borrows` re-peels from a copy of the
    /// wrapper when it overlaps a `mutating` argument.
    pub(crate) peeled_arg_views: HashMap<
        ValueId,
        (
            ValueId,
            TyId,
            Vec<kestrel_type_infer::result::IndirectionPeel>,
        ),
    >,
    /// Active while inline-lowering a default-argument expression (#148): maps
    /// the callee's type params to the call site's concrete type args. The
    /// default body was inferred against the callee's *generic* params, so every
    /// type it produces (`resolve_expr_type`/`resolve_type_args`/
    /// `resolve_local_type`) is substituted through this map — otherwise the
    /// callee's `TypeParam` leaks into the (possibly non-generic) caller's body
    /// and survives to the mangler. `None` outside default-arg lowering.
    pub(crate) default_arg_subst: Option<kestrel_mir::SubstMap>,
}

/// Receiver of an accessor-backed member expression (`accessor_member_prelude`).
/// Usually a real HIR expression; a dotted subscript on a stored field
/// (`x.field(i)`, HIR MethodCall) has no expression for `x.field` itself, so
/// the field is carried as base + name and its place fabricated on demand (#129).
pub(crate) enum AccessorReceiver {
    Expr(HirExprId),
    FieldOf { base: HirExprId, name: String },
}

impl AccessorReceiver {
    /// The receiver expression the place is rooted in.
    pub(crate) fn root_expr(&self) -> HirExprId {
        match self {
            Self::Expr(e) | Self::FieldOf { base: e, .. } => *e,
        }
    }
}

/// One deferred get→op→set writeback (see `pending_writebacks`).
pub(crate) struct PendingWriteback {
    /// The member's setter child (concrete) — witness-dispatched when the
    /// member is a protocol-extension subscript (e.g. Slice's).
    setter: Entity,
    /// Receiver type — witness `self_type` / direct-callee prepend.
    receiver_ty: TyId,
    /// Raw method type args (un-prepended).
    type_args: Vec<TyId>,
    /// The receiver PLACE, evaluated once (@guaranteed mut place). The get
    /// call used a sub-borrow of it; the setter consumes it as its MutBorrow
    /// receiver. `None` for a static member (`S.calc += 1`): its accessors
    /// take no receiver.
    recv_place: Option<ValueId>,
    /// Index values, lowered once; re-borrowed per call.
    index_vals: Vec<ValueId>,
    /// Temp slot holding the element during the mutating operation.
    slot_addr: ValueId,
    elem_ty: TyId,
    /// A mut-borrow of the slot lent out as a receiver (an observed field
    /// under a subscript, `o.items(at: 0) += 1`): it, and the refs born
    /// from it, must end before the slot is taken back.
    lent: Option<ValueId>,
    /// The ref results of calls that took `lent` as an argument (a
    /// `mutating ref` element place), recorded when each call is emitted.
    lent_refs: Vec<ValueId>,
}

impl<'a, 'w> OssaBodyCtx<'a, 'w> {
    pub fn new(
        ctx: &'a mut LowerCtx<'w>,
        hir: &'a HirBody,
        typed: Option<&'a TypedBody>,
        captures: Arc<ClosureCaptureMap>,
        func_entity: Entity,
        in_protocol_extension: bool,
    ) -> Self {
        Self {
            ctx,
            hir: HirRef::Borrowed(hir),
            typed: typed.map(TypedRef::Borrowed),
            captures,
            partial: Arc::default(),
            place_capture_map: HashMap::new(),
            view_captured_locals: HashSet::new(),
            closure_arg_snapshots: HashMap::new(),
            active_match_moves: None,
            func_entity,
            body_context: if in_protocol_extension {
                BodyContext::ProtocolExtension
            } else {
                BodyContext::Normal
            },
            body: OssaBody::new(),
            current_block: None,
            local_map: HashMap::new(),
            loop_stack: Vec::new(),
            scope_stack: Vec::new(),
            tracker: LiveTracker::from_live(&[]),
            deferred_end_borrows: Vec::new(),
            temp_counter: 0,
            current_span: None,
            local_use_counts: HashMap::new(),
            local_read_counts: HashMap::new(),
            init_field_flags: Vec::new(),
            field_inits: Vec::new(),
            value_forwarding: HashMap::new(),
            ret_borrow: false,
            return_tail: false,
            match_arms_return: false,
            return_tail_locals: collect_return_tail_locals(hir),
            ref_results: std::collections::HashSet::new(),
            ref_arg_borrows: HashMap::new(),
            ref_binding_vals: HashMap::new(),
            ref_binding_remaining: HashMap::new(),
            ref_binding_depth: HashMap::new(),
            ref_binding_reads: std::collections::HashSet::new(),
            pending_writebacks: Vec::new(),
            addr_anchors: HashMap::new(),
            peeled_arg_views: HashMap::new(),
            default_arg_subst: None,
        }
    }

    /// Apply the active default-argument type substitution (#148) to a lowered
    /// type, if any. A no-op outside default-arg inline lowering.
    fn subst_default_arg_ty(&mut self, ty: TyId) -> TyId {
        let Some(subst) = self.default_arg_subst.clone() else {
            return ty;
        };
        if subst.type_params.is_empty() {
            return ty;
        }
        kestrel_mir::substitute(&mut self.ctx.module.ty_arena, ty, &subst)
    }

    // ================================================================
    // Main entry
    // ================================================================

    pub fn lower_body(&mut self) {
        self.partial = Arc::new(self.plan_partial_moves());
        // Build use counts for SSA locals — enables move-on-last-use.
        self.local_use_counts = self.count_local_uses();
        self.local_read_counts = self.count_local_reads();

        let locals: Vec<_> = self
            .hir
            .locals
            .iter()
            .map(|(id, l)| (id, l.clone()))
            .collect();
        let params_len = self.hir.params.len();
        let statements: Vec<_> = self.hir.statements.clone();

        let entry = self.new_block();
        self.body.entry = entry;
        self.current_block = Some(entry);
        self.push_scope();

        // Only pre-allocate function parameters. Non-param locals get their
        // ValueId when their let-statement or pattern binding fires.
        // This prevents orphan ValueIds (with no defining instruction) from
        // leaking through scope snapshots across match/if-let boundaries.
        // Check param conventions from the MIR function def.
        // MutBorrow params (mutating self, mutating args) receive an address
        // and are bound as LocalBinding::Var — reads go through Load, field
        // assignments use the address directly.
        let param_conventions: Vec<ParamConvention> = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .map(|f| f.params.iter().map(|p| p.convention).collect())
            .unwrap_or_default();
        let param_sig_tys: Vec<TyId> = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .map(|f| f.params.iter().map(|p| p.ty).collect())
            .unwrap_or_default();
        self.ret_borrow = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .is_some_and(|f| {
                matches!(
                    kestrel_mir::item::function::ret_convention(&self.ctx.module.ty_arena, f.ret),
                    kestrel_mir::item::function::RetConvention::RefBorrow { .. }
                )
            });
        let is_init_body = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .map(|f| {
                matches!(
                    f.kind,
                    kestrel_mir::item::function::FunctionKind::Initializer { .. }
                )
            })
            .unwrap_or(false);
        let mut pending_ref_param_views: Vec<(ValueId, TyId, HirLocalId)> = Vec::new();
        for (i, (hir_id, local)) in locals.iter().enumerate() {
            if i >= params_len {
                break;
            }
            let ty = self.resolve_local_type(*hir_id);
            let convention = param_conventions
                .get(i)
                .copied()
                .unwrap_or(ParamConvention::Borrow);
            // All params stamp Param(i) — Consuming included, so a borrow of
            // a consuming param carries it to the escape check (E496 there).
            let root = RootProvenance::Param(i as u32);
            // A REF-typed signature param, borrowed or `mutating` (an
            // `extend &T` / `extend &mutating T` method's self): the ABI
            // value is the ref SLOT either way. A ref is never rebound, so
            // a `mutating` one reads like a borrowed one: peel the slot into
            // the let-ref view below, and calls on `self` reach the pointee
            // instead of the slot holding the address.
            let sig_ref = matches!(
                convention,
                ParamConvention::Borrow | ParamConvention::MutBorrow
            )
            .then(|| param_sig_tys.get(i))
            .flatten()
            .and_then(|&t| match self.ctx.module.ty_arena.get(t) {
                MirTy::Ref { pointee, .. } => Some((t, *pointee)),
                _ => None,
            });
            let val = match (convention, sig_ref) {
                (_, Some((ref_ty, pointee))) => {
                    let val = self.body.alloc_value(ValueDef {
                        ty: ref_ty,
                        ownership: Ownership::Guaranteed,
                        borrow_source: None,
                        root,
                        span: None,
                    });
                    pending_ref_param_views.push((val, pointee, *hir_id));
                    val
                },
                (ParamConvention::MutBorrow, None) => {
                    let val = self.body.alloc_value(ValueDef {
                        ty,
                        ownership: Ownership::Guaranteed,
                        borrow_source: None,
                        root,
                        span: None,
                    });
                    self.local_map.insert(*hir_id, LocalBinding::Var(val));
                    if is_init_body && i == 0 {
                        self.body_context = match self.body_context {
                            BodyContext::ProtocolExtension => {
                                BodyContext::ProtocolExtensionInit { self_addr: val }
                            },
                            _ => BodyContext::Initializer { self_addr: val },
                        };
                    } else {
                        // Enroll the inout-borrow slot in the SAME init-state
                        // machinery a regular `var` uses, so a whole-slot store
                        // (`self = new`) consults its tracked init state: drop
                        // the old value when the slot is live (DefInit), but
                        // StoreInit (no drop) after a move-out (`let old = self;
                        // self = n` — the Optional.take/replace shape). Without
                        // this the slot is untracked, `var_init` returns `None`,
                        // and the store always took the drop arm — double-freeing
                        // the moved-out slot (#141). NOT enrolled for init bodies:
                        // their self is uninitialized and driven by BodyContext.
                        self.track_borrowed_var(val, ty, *hir_id);
                    }
                    val
                },
                (ParamConvention::Borrow, None) => {
                    // (Ref-typed signature params took the arm above:
                    // resolve_local_type peels to the pointee — the expr
                    // seam — so it can't type them. The entry peel into the
                    // let-ref VIEW is deferred below the loop — the first
                    // `params_len` ValueIds must be exactly the params.)
                    let val = self.body.alloc_value(ValueDef {
                        ty,
                        ownership: Ownership::Guaranteed,
                        borrow_source: None,
                        root,
                        span: None,
                    });
                    self.local_map.insert(*hir_id, LocalBinding::Ssa(val));
                    val
                },
                (ParamConvention::Consuming, None) => {
                    let ownership = self.ownership_for(ty);
                    let val = self.alloc_value(ty, ownership);
                    self.body.values[val.index()].root = root;
                    self.local_map.insert(*hir_id, LocalBinding::Ssa(val));
                    self.track_owned(val);
                    val
                },
            };
            self.body.value_names.insert(val, local.name.clone());
        }
        self.body.param_count = params_len;

        // Entry peels for ref-typed params: one fused begin_borrow each
        // (codegen loads the stored address out of the param's ref slot),
        // registered as named ref bindings so all existing let-ref use
        // paths (receiver View, arg decay, packaging) apply unchanged.
        for (param_val, pointee, hir_id) in pending_ref_param_views {
            let view = self.extract_ref_slot(param_val, pointee, |s, result, operand| {
                s.push_inst(InstKind::BeginBorrow { result, operand });
            });
            self.register_ref_binding(view, hir_id);
        }

        // Failable-init partial drop: allocate drop flags for `self`'s droppable
        // stored fields in the entry block (so they dominate every failure
        // `return`). Must run after the param loop established `self_addr`.
        self.setup_init_field_flags();
        self.init_field_defaults();

        // Consuming params stay as SSA @owned values — no var_local
        // promotion — and last-use forwarding avoids unnecessary clones.
        // Exceptions get a slot: a param whose fields this body moves out
        // (`consuming self` returning `self.inner`), so its other fields
        // stay in place with per-field drop tracking, and a param the body
        // mutates in place (`s.bump()`, `s.n += 1`), so the write lands in
        // storage later reads see.
        self.spill_partially_moved_params(params_len);

        // Lower top-level statements
        for &stmt_id in &statements {
            self.lower_stmt(stmt_id);
            if self.is_terminated() {
                break;
            }
        }

        // Lower tail expression and return
        if !self.is_terminated() {
            if let Some(tail) = self.hir.tail_expr {
                let tail_span = expr_span(&self.hir, tail);
                // ret_borrow returns a PLACE: lower for borrow so projections
                // stay @guaranteed and carry their provenance root — the
                // owned-copy path would re-root at a fresh Local and always
                // escape-fail (E494 instead of the precise E496 etc.).
                // The tail is not a statement, so nothing else gives its
                // diagnostics (e.g. the E503 backstop) a location.
                let prev_span = self.current_span.replace(tail_span);
                let value = if self.ret_borrow {
                    self.lower_expr_for_ref_return(tail)
                } else {
                    self.lower_expr_for_return(tail)
                };
                if !self.is_terminated() {
                    let value = self.prepare_return_value(value);

                    self.drain_deferred_borrows();
                    self.destroy_scopes_to_depth(0, &[value]);
                    // A guarded destroy in the exit renames threaded values.
                    let value = self.resolve_value(value);
                    self.set_terminator(TerminatorKind::Return(value));
                }
                self.current_span = prev_span;
            } else {
                let unit = self.emit_literal(Immediate::unit());
                self.destroy_scopes_to_depth(0, &[unit]);
                let unit = self.resolve_value(unit);
                self.set_terminator(TerminatorKind::Return(unit));
            }
        }
        self.pop_scope();
    }

    // ================================================================
    // Block management
    // ================================================================

    pub fn new_block(&mut self) -> BlockId {
        self.body.alloc_block()
    }

    pub fn new_block_with_params(
        &mut self,
        params: &[(TyId, Ownership)],
    ) -> (BlockId, Vec<ValueId>) {
        let block = self.body.alloc_block();
        let mut values = Vec::new();
        for &(ty, ownership) in params {
            let val = match ownership {
                Ownership::Owned => self.alloc_value(ty, ownership),
                // A THREADED binding borrow continuing across the block
                // boundary (verify Check 4's forwarded form). borrow_source
                // and the provenance root are stamped from the forwarded
                // value when the block is entered (rebind_scope_values).
                Ownership::Guaranteed => self.body.alloc_value(
                    ValueDef {
                        ty,
                        ownership,
                        borrow_source: None,
                        root: RootProvenance::derived(),
                        span: None,
                    }
                    .with_span(self.current_span.clone()),
                ),
            };
            self.body.block_mut(block).params.push(BlockParam {
                value: val,
                ty,
                ownership,
            });
            values.push(val);
        }
        (block, values)
    }

    pub fn switch_to(&mut self, block: BlockId) {
        self.current_block = Some(block);
    }

    pub fn is_terminated(&self) -> bool {
        self.current_block
            .map(|b| {
                !matches!(
                    self.body.block(b).terminator.kind,
                    TerminatorKind::Unreachable
                )
            })
            .unwrap_or(true)
    }

    // ================================================================
    // Type queries
    // ================================================================

    pub fn resolve_expr_type(&mut self, expr_id: HirExprId) -> TyId {
        if let Some(typed) = self.typed.as_ref()
            && let Some(resolved) = typed.expr_types.get(&expr_id)
        {
            let ty = lower_resolved_ty(self.ctx, resolved);
            return self.subst_default_arg_ty(ty);
        }
        self.ctx.module.ty_arena.error()
    }

    /// `Some(mutating)` when inference typed `expr_id` as a reference
    /// (`&T` / `&mutating T`). [`Self::resolve_expr_type`] peels the ref,
    /// since MIR carries a borrow as a `@guaranteed` pointee value.
    pub(crate) fn expr_ref_mutability(&self, expr_id: HirExprId) -> Option<bool> {
        match self.typed.as_ref()?.expr_types.get(&expr_id)? {
            kestrel_type_infer::result::ResolvedTy::Ref { mutating, .. } => Some(*mutating),
            _ => None,
        }
    }

    /// Lower an implicit condition value to the raw `lang.i1` that a `branch`
    /// terminator (and both backends) actually read.
    ///
    /// Every condition position — `if`, `else if`, desugared `while` and
    /// `guard … else`, the non-binding link of `if let p = e, cond` and of
    /// multi-condition `while let p = e, cond`, and a `match` arm guard —
    /// accepts any `BooleanConditional` value in source, but the
    /// terminator branches on the value's scalar bits: LLVM does
    /// `resolve_scalar(cond) != 0`, cranelift `icmp_imm(NotEqual, cond, 0)`.
    /// Without this coercion the witness is never called, so a conformer whose
    /// `boolValue()` is not the identity on its payload silently branches the
    /// wrong way (G18).
    ///
    /// Returns the value to branch on. When a witness call is emitted the
    /// result is a fresh scalar the caller owns and must retire; see `lower_if`
    /// and the `DecisionTree::Guard` arm.
    ///
    /// `kind` is only the E101 backstop's wording ("if" / "while" / "guard").
    pub(crate) fn coerce_condition_to_i1(&mut self, cond_val: ValueId, kind: &str) -> ValueId {
        let cond_ty = self.body.value(cond_val).ty;
        // Copy out of the arena before touching `self.ctx` mutably again.
        let named_entity = match self.ctx.module.ty_arena.get(cond_ty) {
            // Already the raw i1 a branch wants: `lang.*` intrinsic conditions
            // and compiler-synthesized drop-flag guards.
            MirTy::Bool => return cond_val,
            // Don't cascade off an already-broken or diverging condition —
            // `condition_check.rs` skips `Error` and `Never` for the same
            // reason, and the two must admit exactly the same set.
            MirTy::Error | MirTy::Never => return cond_val,
            MirTy::Named { entity, .. } => Some(*entity),
            // Still-generic `T: BooleanConditional` / `Self.Assoc`. Conformance
            // was proved by the where clause; monomorphization resolves the
            // witness. Fall through to the call.
            MirTy::TypeParam(_) | MirTy::AssociatedProjection { .. } => None,
            // Tuples, functions, pointers, … can never conform.
            _ => {
                self.emit_condition_not_bool_backstop(cond_ty, kind);
                return cond_val;
            },
        };

        // `std.core.Bool` is a nominal struct, NOT `MirTy::Bool`, and it is the
        // condition type of essentially every `if` ever written. Its
        // `boolValue()` is by construction `{ self.value }` over its single
        // `lang.i1` field and both backends already scalarize `Bool` to i1, so
        // branching on it directly computes exactly what the witness would.
        // There is no MIR inliner, so without this gate every condition in the
        // language would grow a real call in cranelift and debug builds.
        // Gated on the resolved `@builtin(.Bool)` ENTITY, never structurally: a
        // "single-field struct wrapping `lang.i1`" test would also swallow a
        // user's own `struct MyFlag { var value: lang.i1 }`, whose
        // `boolValue()` need not be the identity.
        if let Some(entity) = named_entity
            && kestrel_mir::ty_query::is_bool_struct(&self.ctx.module, entity)
        {
            return cond_val;
        }

        // No stdlib (or a hand-built unit-test module): branch raw, exactly as
        // before. Mirrors `emit_array_match_length`'s stdlib fallback.
        let Some(protocol) = self.ctx.module.boolean_conditional_protocol else {
            return cond_val;
        };

        // A non-conforming condition is normally rejected by the analyzer
        // (E101), but `lower_to_mir_raw` / `lower_to_mir_stage` are reachable
        // from the LSP and `kestrel dump mir` with no guarantee the analyzer
        // ran. Re-raise the front-end's own diagnostic (same conformance
        // definition as `condition_check.rs`, so the two always agree) and fall
        // back to the raw branch rather than emitting a call to nothing.
        if let Some(entity) = named_entity {
            let conforming = self.ctx.query.query(kestrel_name_res::ConformingProtocols {
                entity,
                root: self.ctx.root,
            });
            if !conforming.contains(&protocol) {
                self.emit_condition_not_bool_backstop(cond_ty, kind);
                return cond_val;
            }
        }

        let Some(method) = self
            .ctx
            .builtin_witness_key(kestrel_hir::Builtin::BooleanConditionalBoolValue)
        else {
            return cond_val;
        };
        self.ctx.register_name(protocol);
        let bool_ty = self.ctx.module.ty_arena.bool();
        let callee = Callee::Witness {
            protocol,
            method,
            self_type: cond_ty,
            method_type_args: vec![],
        };
        let arg = self.prepare_call_arg(cond_val, ParamConvention::Borrow);
        self.emit_call_returning(callee, vec![arg], bool_ty)
    }

    /// Backstop for a condition whose type doesn't conform to
    /// `BooleanConditional`. Reuses the analyzer's E101 with the same
    /// user-facing wording — this is a real source error the analyzer would
    /// have caught, not an internal inconsistency.
    fn emit_condition_not_bool_backstop(&mut self, cond_ty: TyId, kind: &str) {
        let span = self
            .current_span
            .clone()
            .unwrap_or_else(|| Span::synthetic(0));
        let ty_str = kestrel_mir::display::ty_to_string(cond_ty, &self.ctx.module);
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E101")
                .with_message(format!("{kind} condition must be Bool"))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message(format!("expected Bool, found {ty_str}")),
                ]),
        );
    }

    pub fn resolve_local_type(&mut self, hir_id: HirLocalId) -> TyId {
        if let Some(typed) = self.typed.as_ref()
            && let Some(resolved) = typed.local_types.get(&hir_id)
        {
            let ty = lower_resolved_ty(self.ctx, resolved);
            return self.subst_default_arg_ty(ty);
        }
        self.ctx.module.ty_arena.error()
    }

    pub fn is_var_local(&self, hir_id: &HirLocalId) -> bool {
        matches!(self.local_map.get(hir_id), Some(LocalBinding::Var(_)))
    }

    /// Count how many times each local appears as `HirExpr::Local` in the body.
    fn count_local_uses(&self) -> HashMap<HirLocalId, usize> {
        let mut counts = HashMap::new();
        for (_, expr) in self.hir.exprs.iter() {
            if let HirExpr::Local(id, _) = expr {
                *counts.entry(*id).or_default() += 1;
            }
        }
        counts
    }

    /// `count_local_uses` minus whole-local assignment targets.
    fn count_local_reads(&self) -> HashMap<HirLocalId, usize> {
        let mut counts = self.count_local_uses();
        for (_, expr) in self.hir.exprs.iter() {
            if let HirExpr::Assign { target, .. } = expr
                && let HirExpr::Local(id, _) = &self.hir.exprs[*target]
                && let Some(n) = counts.get_mut(id)
            {
                *n -= 1;
            }
        }
        counts
    }

    /// Returns true if this local is READ exactly once in the HIR, so that
    /// read can move the value out. Writes (`self = .None` in
    /// `Optional.take`) do not count: they reinitialize the slot.
    fn is_single_use(&self, hir_id: HirLocalId) -> bool {
        self.local_read_counts.get(&hir_id).copied().unwrap_or(0) == 1
    }

    /// Total HIR read count for a local (0 if never read). Seeds a ref
    /// binding's remaining-use budget.
    pub(crate) fn local_use_count(&self, hir_id: HirLocalId) -> usize {
        self.local_use_counts.get(&hir_id).copied().unwrap_or(0)
    }

    pub fn map_local(&mut self, hir_id: HirLocalId) -> ValueId {
        if let Some(&binding) = self.local_map.get(&hir_id) {
            return binding.value();
        }
        // Lazy allocation for locals referenced before their let-statement
        // (e.g. deinit of an uninitialized local, closure captures).
        let ty = self.resolve_local_type(hir_id);
        let ownership = self.ownership_for(ty);
        let val = self.alloc_value(ty, ownership);
        self.local_map.insert(hir_id, LocalBinding::Ssa(val));
        val
    }

    /// Normalize a whole-slot var address to the canonical `Pointer[T]` form.
    ///
    /// A regular `var` slot's address is already `Pointer[T]` @owned. A
    /// `mutating self`/`mutating arg` (MutBorrow) param, however, is bound as a
    /// `LocalBinding::Var` whose value has type `T` @guaranteed (the inout
    /// pointer presented as a value of the pointee type). Whole-slot reads
    /// (`Take`) and stores (`StoreInit`/`StoreAssign`) need a `Pointer[T]`
    /// address: codegen's `resolve_scalar` would otherwise *load through* a
    /// @guaranteed scalar-repr value, treating the inout pointer as a
    /// pointer-to-the-address and yielding the pointee bits instead of the
    /// address (SIGSEGV / LLVM "expected PointerValue"). Materialise `Pointer[T]`
    /// via `PtrTo` so both backends see the canonical form. Identity for an
    /// already-@owned `Pointer[T]` slot. Single source of truth for the
    /// inout-self address seam — used by every whole-self read/store site.
    pub fn whole_slot_addr(&mut self, addr: ValueId) -> ValueId {
        if self.body.value(addr).ownership != Ownership::Guaranteed {
            return addr;
        }
        let pointee_ty = self.body.value(addr).ty;
        let ptr_ty = self.ctx.module.ty_arena.pointer(pointee_ty);
        self.emit_op1(Op::PtrTo(pointee_ty), addr, ptr_ty)
    }

    fn copy_behavior_of(&self, ty: TyId) -> CopyBehavior {
        let wc = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .and_then(|f| f.where_clause.as_ref());
        kestrel_mir::ty_query::copy_behavior(&self.ctx.module.ty_arena, &self.ctx.module, ty, wc)
    }

    #[allow(dead_code)]
    pub fn is_copy_type(&self, ty: TyId) -> bool {
        matches!(self.copy_behavior_of(ty), CopyBehavior::Bitwise)
    }

    /// A `not Copyable` type has no clone shim — duplicating it is illegal, so
    /// an @owned transfer of such a value must be a move, never a copy.
    pub fn is_non_copyable(&self, ty: TyId) -> bool {
        matches!(self.copy_behavior_of(ty), CopyBehavior::None)
    }

    /// True when a type's copy behavior is only knowable *after*
    /// monomorphization — a bare type parameter, an associated projection, or a
    /// conditionally-Copyable container gated on one of those. Pre-mono these
    /// can report `Bitwise`, but they may resolve to a `not Copyable` type, at
    /// which point a bitwise copy is an illegal alias. Such an @owned value must
    /// be moved (consumed), never copied. See `ty_query::copy_is_mono_dependent`.
    pub fn copy_behavior_is_mono_dependent(&self, ty: TyId) -> bool {
        let wc = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .and_then(|f| f.where_clause.as_ref());
        // Gating positions come from the front-end query, not the module:
        // the container's def may not be lowered yet (see
        // `copy_is_mono_dependent_by`).
        let query = &self.ctx.query;
        let root = self.ctx.root;
        let gating = |entity: kestrel_hecs::Entity| {
            Some(query.query(kestrel_semantics::ConditionalCopyableParams { entity, root }))
        };
        kestrel_mir::ty_query::copy_is_mono_dependent_by(
            &self.ctx.module.ty_arena,
            &self.ctx.module,
            ty,
            wc,
            &gating,
        )
    }

    pub fn ownership_for(&self, _ty: TyId) -> Ownership {
        Ownership::Owned
    }

    // ================================================================
    // Value allocation
    // ================================================================

    pub fn alloc_value(&mut self, ty: TyId, ownership: Ownership) -> ValueId {
        let def = match ownership {
            Ownership::Owned => ValueDef::owned(ty),
            Ownership::Guaranteed => panic!("use alloc_guaranteed for @guaranteed"),
        };
        // Stamp the value with the current expr/stmt span, mirroring push_inst —
        // gives verifier ICEs a precise location for this value's definition.
        self.body
            .alloc_value(def.with_span(self.current_span.clone()))
    }

    pub fn alloc_value_auto(&mut self, ty: TyId) -> ValueId {
        let ownership = self.ownership_for(ty);
        self.alloc_value(ty, ownership)
    }

    pub fn alloc_guaranteed(&mut self, ty: TyId, source: ValueId) -> ValueId {
        self.body
            .alloc_value(ValueDef::guaranteed(ty, source).with_span(self.current_span.clone()))
    }

    /// A @guaranteed value with NO borrow_source and an explicit provenance
    /// root — the shape of a ref extracted from a ref-bearing aggregate
    /// (stage 2b): consuming the aggregate does not invalidate the ref (the
    /// pointer was loaded out, it borrows nothing), but the ref still
    /// carries the aggregate's escape provenance.
    pub fn alloc_guaranteed_rooted(&mut self, ty: TyId, root: RootProvenance) -> ValueId {
        self.body.alloc_value(
            ValueDef {
                ty,
                ownership: Ownership::Guaranteed,
                borrow_source: None,
                root,
                span: None,
            }
            .with_span(self.current_span.clone()),
        )
    }

    /// Shared shape of a ref-slot extraction (struct field / tuple element /
    /// enum payload whose declared slot type is `&T`): the instruction LOADS
    /// the stored address; the result is the ref itself — @guaranteed
    /// pointee-typed, rooted at the aggregate's root. An @owned aggregate is
    /// viewed through a transient borrow (ended immediately: the result
    /// doesn't depend on it). The result registers like a ref-returning call
    /// result (per-use decay; named-binding registration is the caller's).
    pub(crate) fn extract_ref_slot(
        &mut self,
        operand: ValueId,
        pointee: TyId,
        push: impl FnOnce(&mut Self, ValueId, ValueId),
    ) -> ValueId {
        let agg_root = self.body.value(operand).root;
        let owned_op = self.body.value(operand).ownership == Ownership::Owned;
        let view = if owned_op {
            self.emit_begin_borrow(operand)
        } else {
            operand
        };
        let result = self.alloc_guaranteed_rooted(pointee, agg_root);
        push(self, result, view);
        if owned_op {
            self.emit_end_borrow(view);
        }
        self.ref_results.insert(result);
        self.track_borrow(result);
        result
    }

    /// Register an extracted ref value as a NAMED ref binding (multi-use,
    /// scope-tracked, threads through control flow). The pattern-binding
    /// analog of `lower_borrow_init`'s registration.
    pub(crate) fn register_ref_binding(&mut self, v: ValueId, local: HirLocalId) {
        self.ref_binding_depth
            .entry(local)
            .or_insert(self.scope_stack.len());
        self.ref_binding_vals.insert(v, local);
        let uses = self.local_use_count(local);
        self.ref_binding_remaining.insert(local, uses);
        let name = self.hir.locals[local].name.clone();
        self.body.value_names.insert(v, name);
        self.local_map.insert(local, LocalBinding::Ssa(v));
    }

    /// The CURRENT function's entry-param conventions — `RootProvenance::join`
    /// ranks `Param(i)` roots by convention (roots are caller-frame
    /// provenance). Empty when the def isn't lowered yet (join then ranks
    /// params conservatively).
    pub(crate) fn current_param_convs(&self) -> Vec<ParamConvention> {
        self.ctx
            .module
            .functions
            .get(&self.func_entity)
            .map(|f| f.params.iter().map(|p| p.convention).collect())
            .unwrap_or_default()
    }

    // ================================================================
    // Scope tracking
    // ================================================================

    pub fn push_scope(&mut self) {
        self.scope_stack.push(ScopeFrame {
            entries: Vec::new(),
        });
    }

    pub fn track_var(
        &mut self,
        address: ValueId,
        content_ty: TyId,
        local: Option<HirLocalId>,
        flag: Option<ValueId>,
    ) {
        self.track_var_inner(address, content_ty, local, flag, false);
    }

    /// Track an inout-borrow slot (`mutating self`/`mutating arg` param): it
    /// participates in init-state tracking like a normal `var` (so whole-slot
    /// stores correctly choose drop-vs-StoreInit after a move-out) but is never
    /// DestroyAddr'd at scope exit — the caller owns the storage.
    pub fn track_borrowed_var(&mut self, address: ValueId, content_ty: TyId, local: HirLocalId) {
        self.track_var_inner(address, content_ty, Some(local), None, true);
    }

    fn track_var_inner(
        &mut self,
        address: ValueId,
        content_ty: TyId,
        local: Option<HirLocalId>,
        flag: Option<ValueId>,
        borrowed: bool,
    ) {
        // A var whose fields this body moves gets a presence flag per path,
        // allocated here (the declaration) so it dominates every exit.
        let planned: Vec<Vec<FieldIdx>> = match (local, borrowed) {
            (Some(l), false) => self.partial.paths_of(l).to_vec(),
            _ => Vec::new(),
        };
        let paths = planned
            .into_iter()
            .map(|path| PathState {
                path,
                init: VarInit::DefInit,
                flag: self.alloc_var_flag(),
            })
            .collect();
        if let Some(frame) = self.scope_stack.last_mut() {
            frame.entries.push(ScopeEntry::Var {
                addr: address,
                ty: content_ty,
                init: VarInit::DefInit,
                flag,
                local,
                borrowed,
                paths,
            });
        }
    }

    /// Current static init-state of the `var` slot for HIR `local`, searching
    /// inner scopes first. Keyed by `HirLocalId` (stable across block-merge
    /// rebinds), not address. `None` if not a tracked var local.
    pub fn var_init(&self, local: HirLocalId) -> Option<VarInit> {
        for scope in self.scope_stack.iter().rev() {
            for entry in scope.entries.iter().rev() {
                if let ScopeEntry::Var {
                    local: Some(l),
                    init,
                    ..
                } = entry
                    && *l == local
                {
                    return Some(*init);
                }
            }
        }
        None
    }

    /// Set the whole-and-paths static state of `local` (a merge join).
    pub fn set_var_state(&mut self, local: HirLocalId, state: &VarState) {
        if let Some(ScopeEntry::Var { init, paths, .. }) = self.var_entry_mut(local) {
            *init = state.whole;
            for (p, st) in paths.iter_mut().zip(&state.paths) {
                p.init = *st;
            }
        }
    }

    /// The innermost scope entry tracking `local`.
    fn var_entry_mut(&mut self, local: HirLocalId) -> Option<&mut ScopeEntry> {
        self.scope_stack
            .iter_mut()
            .rev()
            .flat_map(|scope| scope.entries.iter_mut().rev())
            .find(|e| matches!(e, ScopeEntry::Var { local: Some(l), .. } if *l == local))
    }

    /// May `local` be moved out at this point without leaking it on other
    /// paths? Yes when it has a drop flag, or when it lives in the innermost
    /// scope frame (no arm boundary between its declaration and here, so the
    /// move happens on every path through that frame).
    pub(crate) fn var_movable_here(&self, local: HirLocalId) -> bool {
        let in_top = self.scope_stack.last().is_some_and(|f| {
            f.entries
                .iter()
                .any(|e| matches!(e, ScopeEntry::Var { local: Some(l), .. } if *l == local))
        });
        in_top
            || matches!(
                self.var_entry(local),
                Some(ScopeEntry::Var { flag: Some(_), .. })
            )
    }

    pub(crate) fn var_entry(&self, local: HirLocalId) -> Option<&ScopeEntry> {
        self.scope_stack
            .iter()
            .rev()
            .flat_map(|scope| scope.entries.iter().rev())
            .find(|e| matches!(e, ScopeEntry::Var { local: Some(l), .. } if *l == local))
    }

    /// The whole var was moved out (`DefUninit`) or (re)initialized
    /// (`DefInit`): update its static state and drop flag, and every tracked
    /// field path with it — a field is present exactly when the slot is.
    /// Single funnel for whole-var transitions, so field paths never drift.
    pub fn record_var_whole(&mut self, local: HirLocalId, st: VarInit) {
        let full = match st {
            VarInit::DefInit => true,
            VarInit::DefUninit => false,
            VarInit::MaybeUninit => unreachable!("a single program point is never Maybe"),
        };
        let mut flags = Vec::new();
        if let Some(ScopeEntry::Var {
            init, flag, paths, ..
        }) = self.var_entry_mut(local)
        {
            *init = st;
            flags.extend(*flag);
            for p in paths.iter_mut() {
                p.init = st;
                flags.push(p.flag);
            }
        }
        for f in flags {
            self.store_drop_flag(f, full);
        }
    }

    /// Set one tracked field path (and every tracked path under it) of
    /// `local` to `st`, with their presence flags.
    pub fn record_var_path(&mut self, local: HirLocalId, path: &[FieldIdx], st: VarInit) {
        let full = st == VarInit::DefInit;
        let mut flags = Vec::new();
        if let Some(ScopeEntry::Var { paths, .. }) = self.var_entry_mut(local) {
            for p in paths.iter_mut().filter(|p| p.path.starts_with(path)) {
                p.init = st;
                flags.push(p.flag);
            }
        }
        for f in flags {
            self.store_drop_flag(f, full);
        }
    }

    /// Whether any tracked field path of `local` at or under `prefix` is not
    /// fully initialized — the place is partially moved.
    pub fn var_partially_moved(&self, local: HirLocalId, prefix: &[FieldIdx]) -> bool {
        match self.var_entry(local) {
            Some(ScopeEntry::Var { paths, .. }) => paths
                .iter()
                .any(|p| p.path.starts_with(prefix) && p.init != VarInit::DefInit),
            _ => false,
        }
    }

    /// The MIR `Bool` type id.
    pub fn bool_ty(&mut self) -> TyId {
        Immediate::bool(false).ty(&mut self.ctx.module.ty_arena)
    }

    /// Allocate an in-memory drop flag (Swift's `dynamic_lifetime` control
    /// variable) initialized to `true` (= slot owns a value). Returns the flag
    /// slot pointer; store/load it via this original pointer in any later block
    /// (the verifier permits it — see Phase 3 design note). The pointer is
    /// tracked like the var address: threaded through merges and `DestroyValue`'d
    /// (a no-op on a trivial `Bool` slot) at scope exit.
    pub fn alloc_var_flag(&mut self) -> ValueId {
        self.alloc_drop_flag(true)
    }

    /// Allocate an in-memory Bool drop flag initialized to `initial` (`true` =
    /// slot owns a value). Like [`Self::alloc_var_flag`] but lets the caller pick
    /// the initial state — failable-init field flags start `false` (the field is
    /// uninitialized until `self.f = v` runs and stores `true`).
    pub fn alloc_drop_flag(&mut self, initial: bool) -> ValueId {
        let bty = self.bool_ty();
        let flag = self.emit_uninit(bty);
        let init = self.emit_literal(Immediate::bool(initial));
        self.emit_store_init(flag, init);
        flag
    }

    /// Allocate a drop flag for a var that may be conditionally moved:
    /// non-Copyable, or mono-dependent (a bare type param / conditionally-
    /// Copyable container — the consuming read path takes those out of the
    /// slot too, and the scope-exit guarded destroy needs the flag). `None`
    /// for definitely-Copyable vars (never moved, never need a flag).
    /// [`Self::maybe_alloc_var_flag`] for a declared local: a local that a
    /// return-position arm may move out (`return_tail_locals`) gets a flag
    /// even when Copyable, since it's moved on some paths only.
    pub fn maybe_alloc_local_flag(&mut self, local: HirLocalId, ty: TyId) -> Option<ValueId> {
        if self.return_tail_locals.contains(&local) {
            return Some(self.alloc_var_flag());
        }
        self.maybe_alloc_var_flag(ty)
    }

    pub fn maybe_alloc_var_flag(&mut self, ty: TyId) -> Option<ValueId> {
        if self.is_non_copyable(ty) || self.copy_behavior_is_mono_dependent(ty) {
            Some(self.alloc_var_flag())
        } else {
            None
        }
    }

    /// Store `full` into a drop-flag slot (`true` = slot owns a value).
    pub fn store_drop_flag(&mut self, flag: ValueId, full: bool) {
        let v = self.emit_literal(Immediate::bool(full));
        self.emit_store_assign(flag, v);
    }

    // ----------------------------------------------------------------
    // Failable-init partial drop (drop already-initialized self fields
    // on a `return null` / `throw` exit). See `init_field_flags`.
    // ----------------------------------------------------------------

    /// In an init body, allocate a `false`-initialized drop flag in the entry
    /// block for each droppable stored field of `self`, record
    /// `(field_idx, substituted field type, flag)` in `init_field_flags`, and
    /// seed its `field_inits` state to `DefUninit`. The flag serves two roles:
    /// flag-guarded partial-drop at a failable-init failure `return`, and
    /// dropping the old value on a `MaybeUninit` reassignment (#154). No-op for
    /// every non-init body (no `init_self_addr`), so both vecs stay empty.
    fn setup_init_field_flags(&mut self) {
        let Some(self_addr) = self.body_context.init_self_addr() else {
            return;
        };
        let self_ty = self.body.value(self_addr).ty;
        let (entity, type_args) = match self.ctx.module.ty_arena.get(self_ty) {
            MirTy::Named { entity, type_args } => (*entity, type_args.clone()),
            _ => return,
        };
        // Snapshot (field_idx, raw field type) + generic params, then release the
        // module borrow before mutating the arena (substitute) / allocating flags.
        let (raw_fields, type_params): (Vec<(FieldIdx, TyId)>, Vec<Entity>) = {
            let Some(def) = self.ctx.module.structs.get(&entity) else {
                return;
            };
            let fields = (0..def.fields.len())
                .map(FieldIdx::new)
                .filter_map(|idx| self.ctx.resolve_field_ty(entity, idx).map(|ft| (idx, ft)))
                .collect();
            let params = def.type_params.iter().map(|tp| tp.entity).collect();
            (fields, params)
        };
        for (field_idx, raw_ft) in raw_fields {
            // Substitute generic params (identity for non-generic self), exactly
            // as `emit_field_addr` does, so the recorded type matches the
            // `field_addr`'s pointee at the failure-return site.
            let field_ty = if type_args.is_empty() {
                raw_ft
            } else {
                let mut subst = kestrel_mir::SubstMap::new();
                for (&tp, &ta) in type_params.iter().zip(type_args.iter()) {
                    subst.type_params.insert(tp, ta);
                }
                kestrel_mir::substitute(&mut self.ctx.module.ty_arena, raw_ft, &subst)
            };
            // `needs_drop` reads `type_info.drop`, which `lower_items` now
            // finalizes with `fix_drop_behaviors` BEFORE any body is lowered —
            // so it already answers `true` for a struct droppable only through
            // a field (audit G1; before that ordering fix this arm was blind to
            // exactly that case and leaked). The `is_non_copyable` disjunct is
            // kept as defense in depth, not as coverage for the ordering: a
            // `Cloneable` or default-`Copyable` wrapper is droppable yet
            // reports copyable, so it never covered the bug. A trivial
            // `destroy_addr` (e.g. an Int64 field) would no-op in expand anyway,
            // but skipping them avoids a useless flag + guard diamond.
            let droppable = kestrel_mir::ty_query::needs_drop(
                &self.ctx.module.ty_arena,
                &self.ctx.module,
                field_ty,
            ) || self.is_non_copyable(field_ty);
            if droppable {
                let flag = self.alloc_drop_flag(false);
                self.init_field_flags.push((field_idx, field_ty, flag));
                self.field_inits.push((field_idx, VarInit::DefUninit));
            }
        }
    }

    /// Before an initializer's body runs, store what every init owes `self`
    /// regardless of its body (Swift's rule for property initializers):
    /// each `lazy var` cache starts empty, and each stored field with an
    /// `= expr` default gets that default. The analyzer accepts a defaulted
    /// field as initialized, so a body that never assigns it still leaves it
    /// set; one that does assigns over the default.
    fn init_field_defaults(&mut self) {
        let Some(self_addr) = self.body_context.init_self_addr() else {
            return;
        };
        let self_ty = self.body.value(self_addr).ty;
        let mut stores = self.empty_lazy_caches(self_ty);
        stores.extend(self.field_default_values(self_ty));
        for (idx, value) in stores {
            let field_addr = self.emit_field_addr(self_addr, self_ty, idx);
            self.store_init_self_field(idx, field_addr, value);
        }
    }

    /// The `= expr` default of each declared stored field of struct type
    /// `struct_ty` that has one, lowered inline (the same lowering a
    /// memberwise init's omitted argument gets), with its `FieldIdx`.
    fn field_default_values(&mut self, struct_ty: TyId) -> Vec<(FieldIdx, ValueId)> {
        self.field_default_values_except(struct_ty, &[])
    }

    /// [`Self::field_default_values`] for the defaulted fields not already in
    /// `given` (a memberwise construction's explicit arguments): a given
    /// field's default is never evaluated.
    pub(crate) fn field_default_values_except(
        &mut self,
        struct_ty: TyId,
        given: &[(FieldIdx, ValueId)],
    ) -> Vec<(FieldIdx, ValueId)> {
        let MirTy::Named {
            entity, type_args, ..
        } = self.ctx.module.ty_arena.get(struct_ty).clone()
        else {
            return Vec::new();
        };
        let world = self.ctx.world;
        let defaulted: Vec<(Entity, FieldIdx)> = world
            .children_of(entity)
            .iter()
            .filter(|&&c| {
                world.get::<kestrel_ast_builder::Valued>(c).is_some()
                    && world
                        .get::<kestrel_ast_builder::FieldClass>(c)
                        .is_some_and(|fc| fc.is_declared_storage())
            })
            .filter_map(|&c| Some((c, self.ctx.field_idx_of(c)?)))
            .filter(|(_, idx)| !given.iter().any(|(g, _)| g == idx))
            .collect();
        let field_tys = self.struct_field_tys(struct_ty);
        defaulted
            .into_iter()
            .filter_map(|(field, idx)| {
                let ty = *field_tys.get(idx.index())?;
                // A field default is stored, never a borrowed view.
                let (value, _) = self.lower_default_arg_inline(
                    field,
                    ty,
                    &type_args,
                    ParamConvention::Consuming,
                );
                Some((idx, value))
            })
            .collect()
    }

    /// An empty (`.None`) value for each `lazy var` cache field of struct
    /// type `struct_ty`, with its `FieldIdx` (see `FieldClass::lazy_cache`).
    pub(crate) fn empty_lazy_caches(&mut self, struct_ty: TyId) -> Vec<(FieldIdx, ValueId)> {
        let MirTy::Named { entity, .. } = self.ctx.module.ty_arena.get(struct_ty) else {
            return Vec::new();
        };
        let caches: Vec<FieldIdx> = self
            .ctx
            .world
            .children_of(*entity)
            .iter()
            .filter(|&&c| {
                self.ctx
                    .world
                    .get::<kestrel_ast_builder::FieldClass>(c)
                    .is_some_and(|fc| fc.lazy_cache)
            })
            .filter_map(|&c| self.ctx.field_idx_of(c))
            .collect();
        if caches.is_empty() {
            return Vec::new();
        }
        let field_tys = self.struct_field_tys(struct_ty);
        let mut out = Vec::new();
        for idx in caches {
            let Some(&opt_ty) = field_tys.get(idx.index()) else {
                continue;
            };
            let MirTy::Named { .. } = self.ctx.module.ty_arena.get(opt_ty) else {
                continue;
            };
            let Some(none) = self
                .ctx
                .builtin_variant_idx(kestrel_hir::Builtin::OptionalNoneCase)
            else {
                continue;
            };
            out.push((idx, self.emit_enum_variant(opt_ty, none, Vec::new())));
        }
        out
    }

    /// Compile-time init state of a droppable `self` field in an init body, or
    /// `None` for a non-droppable / untracked field (→ plain `store_init`).
    pub fn field_init(&self, field: FieldIdx) -> Option<VarInit> {
        self.field_inits
            .iter()
            .find(|(idx, _)| *idx == field)
            .map(|(_, state)| *state)
    }

    /// Set the compile-time init state of a tracked `self` field (no-op if the
    /// field isn't tracked).
    pub fn set_field_init(&mut self, field: FieldIdx, new_state: VarInit) {
        if let Some((_, state)) = self.field_inits.iter_mut().find(|(idx, _)| *idx == field) {
            *state = new_state;
        }
    }

    /// Snapshot the current `field_inits` (for save/restore around loops).
    pub fn snapshot_field_inits(&self) -> Vec<(FieldIdx, VarInit)> {
        self.field_inits.clone()
    }

    /// Store `rhs` into a `self` field inside an init body, dropping the old
    /// value when the field is already initialized (definite-initialization
    /// driven, mirroring `var`-slot assignment — #154):
    /// - untracked / non-droppable → plain `store_init`;
    /// - `DefUninit` → `store_init` (first assignment, nothing to drop);
    /// - `DefInit` → `store_assign` (straight-line reassignment drops the old
    ///   value via expand — no runtime flag needed);
    /// - `MaybeUninit` → flag-guarded drop + `store_init` (reaching edges
    ///   disagree, or inside a loop where the store re-executes).
    ///
    /// Afterwards the field is `DefInit` and its drop flag is set.
    fn store_init_self_field(&mut self, field_idx: FieldIdx, field_addr: ValueId, rhs: ValueId) {
        let Some(state) = self.field_init(field_idx) else {
            // Non-droppable / untracked field: no prior value to drop.
            self.emit_store_init(field_addr, rhs);
            return;
        };
        // Inside a loop, a `DefUninit` field's store re-executes on later
        // iterations where the field IS initialized — promote to the
        // flag-guarded path so the prior iteration's value is dropped, sound
        // regardless of trip count. `DefInit`/`MaybeUninit` already drop.
        let effective = if state == VarInit::DefUninit && !self.loop_stack.is_empty() {
            VarInit::MaybeUninit
        } else {
            state
        };
        match effective {
            VarInit::DefUninit => self.emit_store_init(field_addr, rhs),
            VarInit::DefInit => self.emit_store_assign(field_addr, rhs),
            VarInit::MaybeUninit => {
                let (field_ty, flag) = self
                    .init_field_flags
                    .iter()
                    .find(|(idx, _, _)| *idx == field_idx)
                    .map(|(_, ty, f)| (*ty, *f))
                    .expect("tracked field has a drop flag");
                // Guard threads `rhs` + `field_addr` through the diamond.
                let remapped =
                    self.emit_guarded_destroy(flag, field_addr, field_ty, &[rhs, field_addr]);
                self.emit_store_init(remapped[1], remapped[0]);
            },
        }
        self.set_field_init(field_idx, VarInit::DefInit);
        if let Some(flag) = self.init_field_flag(field_idx) {
            self.store_drop_flag(flag, true);
        }
    }

    /// True if `local` is the receiver of the current init body and `self` is
    /// still FULLY uninitialized — no tracked droppable field has been stored.
    /// A whole-self store (`self = expr`) at this point is the first
    /// initialization of `self` and must lower to `StoreInit`: a `StoreAssign`
    /// would drop the uninitialized `self` (garbage field pointers → heap
    /// corruption → SIGBUS on the next read). Init `self` is bound as a
    /// `LocalBinding::Var` but deliberately not enrolled in `var_init` tracking
    /// (its fields are tracked individually), so the whole-self store path would
    /// otherwise fall to the `StoreAssign` arm.
    pub fn is_uninit_whole_self(&self, local: HirLocalId) -> bool {
        let Some(self_addr) = self.body_context.init_self_addr() else {
            return false;
        };
        if self.local_map.get(&local).map(|b| b.value()) != Some(self_addr) {
            return false;
        }
        self.field_inits
            .iter()
            .all(|(_, s)| *s == VarInit::DefUninit)
    }

    /// Mark every tracked `self` field initialized after a whole-self store
    /// (`self = expr` initializes them all at once): set `field_inits` to
    /// `DefInit` and raise each drop flag, so a later field reassignment drops
    /// the old value and a failable-init failure return drops the now-live
    /// fields. Mirrors the per-field bookkeeping in `store_init_self_field`.
    pub fn mark_whole_self_init(&mut self) {
        let fields: Vec<FieldIdx> = self.field_inits.iter().map(|(idx, _)| *idx).collect();
        for idx in fields {
            self.set_field_init(idx, VarInit::DefInit);
            if let Some(flag) = self.init_field_flag(idx) {
                self.store_drop_flag(flag, true);
            }
        }
    }

    /// The drop flag for a stored `self` field, if this is a failable init and
    /// the field is droppable. Used by field-assign to mark the field live.
    pub fn init_field_flag(&self, field: FieldIdx) -> Option<ValueId> {
        self.init_field_flags
            .iter()
            .find(|(idx, _, _)| *idx == field)
            .map(|(_, _, flag)| *flag)
    }

    /// Is the current body a failable/throwing init (one that can fail partway
    /// and abandon a partially-initialized `self`)? Only such inits run the
    /// failure-return partial-drop. Distinguishes them from plain inits now that
    /// `init_field_flags` is populated for ALL inits (reassignment tracking) —
    /// without this gate a plain init's `return ()` would be misclassified as a
    /// failure and wrongly drop its initialized fields (double-free).
    pub fn is_failable_init(&self) -> bool {
        self.ctx
            .world
            .get::<kestrel_ast_builder::InitEffect>(self.func_entity)
            .is_some()
    }

    /// Classify a failable-init `return` value as a FAILURE exit (must drop the
    /// initialized fields) vs an early SUCCESS exit. An explicit/bare success
    /// `return` in an effectful init is lowered to `.Some(())` / `.Ok(())`
    /// (`ImplicitMember`); failure is anything else (`return null`, `throw` →
    /// `.Err`, `try` → `fromResidual`). A void return (`None`) is not a failure.
    pub fn is_init_failure_return(&self, value: &Option<HirExprId>) -> bool {
        let Some(v) = value else {
            return false;
        };
        if !matches!(&self.hir.exprs[*v], HirExpr::ImplicitMember { .. }) {
            return true;
        }
        // The success case, by the tag on the case it resolved to.
        let resolved = self.typed.as_ref().and_then(|t| t.resolutions.get(v));
        let is_case = |b| {
            self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
                builtin: b,
                root: self.ctx.root,
            }) == resolved.copied()
        };
        !(is_case(kestrel_hir::Builtin::OptionalSomeCase)
            || is_case(kestrel_hir::Builtin::ResultOkCase))
    }

    /// At a failure `return` in a failable init, flag-guard-drop each
    /// initialized `self` field (reverse declaration order). Threads `ret_val`
    /// through the guard diamonds; returns its continuation-block value.
    pub fn emit_init_partial_drops(&mut self, mut ret_val: ValueId) -> ValueId {
        let Some(self_addr) = self.body_context.init_self_addr() else {
            return ret_val;
        };
        let self_ty = self.body.value(self_addr).ty;
        for (field_idx, field_ty, flag) in self.init_field_flags.clone().into_iter().rev() {
            let field_addr = self.emit_field_addr(self_addr, self_ty, field_idx);
            let remapped = self.emit_guarded_destroy(flag, field_addr, field_ty, &[ret_val]);
            ret_val = remapped[0];
        }
        ret_val
    }

    pub fn emit_destroy_addr(&mut self, address: ValueId, ty: TyId) {
        self.push_inst(InstKind::DestroyAddr {
            address,
            ty,
            user_deinit: false,
        });
    }

    /// Emit `if load(flag) { destroy_addr(slot) }` — Swift's drop-flag-guarded
    /// cleanup of a conditionally-moved var. Threads all live owned values
    /// through the diamond and returns `thread` remapped to the continuation
    /// block (where `current_block` is left). The `DestroyAddr` consumes no owned
    /// SSA value, so both edges carry the same live set and the merge is trivial.
    pub fn emit_guarded_destroy(
        &mut self,
        flag: ValueId,
        slot: ValueId,
        ty: TyId,
        thread: &[ValueId],
    ) -> Vec<ValueId> {
        let bty = self.bool_ty();
        let cond = self.emit_load(flag, bty);

        let saved_tracker = self.tracker.clone();
        self.tracker = LiveTracker::from_live(&self.all_live_tracked());
        let live = self.tracker.values();
        let descs = self.tracker.descs();

        let (then_block, then_params) = self.new_block_with_params(&descs);
        let (else_block, else_params) = self.new_block_with_params(&descs);
        let (merge_block, merge_params) = self.new_block_with_params(&descs);
        self.emit_branch(cond, then_block, live.clone(), else_block, live.clone());

        // then arm: run the deinit on the slot, then forward the live set.
        self.switch_to(then_block);
        self.emit_destroy_addr(slot, ty);
        self.emit_jump(merge_block, then_params.clone());

        // else arm: forward unchanged.
        self.switch_to(else_block);
        self.emit_jump(merge_block, else_params);

        // continuation: rebind scope/tracker to the merge params.
        self.switch_to(merge_block);
        self.rebind_scope_values(&live, &merge_params);
        self.tracker = saved_tracker;
        self.tracker.rebind(&live, &merge_params);

        thread
            .iter()
            .map(|&t| match live.iter().position(|&v| v == t) {
                Some(pos) => merge_params[pos],
                None => t,
            })
            .collect()
    }

    /// Drop-flag slot (original pointer) of the `var` for HIR `local`, if any.
    pub fn var_flag(&self, local: HirLocalId) -> Option<ValueId> {
        for scope in self.scope_stack.iter().rev() {
            for entry in scope.entries.iter().rev() {
                if let ScopeEntry::Var {
                    local: Some(l),
                    flag,
                    ..
                } = entry
                    && *l == local
                {
                    return *flag;
                }
            }
        }
        None
    }

    pub fn track_owned(&mut self, value: ValueId) {
        if self.is_terminated() {
            return;
        }
        if let Some(frame) = self.scope_stack.last_mut() {
            let already = frame
                .entries
                .iter()
                .any(|e| matches!(e, ScopeEntry::Owned(v) if *v == value));
            if !already {
                frame.entries.push(ScopeEntry::Owned(value));
            }
        }
    }

    /// Destroy the owned temporaries an expression statement introduced
    /// (tracked in the innermost scope at or after `mark`) once it ends: its
    /// discarded result and any argument temporaries (`peek(mk(1))` borrows
    /// `mk(1)` only for the call). Only unbound values an instruction of the
    /// current block defined count: a statement-level `if` re-tracks the
    /// function's live locals as its merge block's params, and those live on. A
    /// temporary something still borrows is left for scope exit. Innermost
    /// first, like scope exit.
    pub(crate) fn drop_statement_temporaries(&mut self, mark: usize, result: ValueId) {
        if self.is_terminated() {
            return;
        }
        let (Some(frame), Some(block)) = (self.scope_stack.last(), self.current_block) else {
            return;
        };
        // A desugared `let (a, b) = ...` is an expression statement that
        // binds locals: those values are variables, not temporaries.
        let bound: std::collections::HashSet<ValueId> = self
            .local_map
            .values()
            .map(|b| match b {
                LocalBinding::Ssa(v) | LocalBinding::Var(v) => *v,
            })
            .collect();
        let defined_here: std::collections::HashSet<ValueId> = self.body.blocks[block.index()]
            .insts
            .iter()
            .flat_map(|i| i.kind.results())
            // The statement's own result counts even when it is a merge
            // param (`if c { a() } else { b() };`).
            .chain(std::iter::once(self.resolve_value(result)))
            .filter(|v| !bound.contains(v))
            .collect();
        let since = &frame.entries[mark.min(frame.entries.len())..];
        let owned: Vec<ValueId> = since
            .iter()
            .rev()
            .filter_map(|e| match e {
                ScopeEntry::Owned(v) if defined_here.contains(v) => Some(*v),
                _ => None,
            })
            .collect();
        for v in owned {
            let borrowed = self.scope_stack.iter().any(|f| {
                f.entries.iter().any(|e| {
                    matches!(e, ScopeEntry::Borrow(b) if self.body.value(*b).borrow_source == Some(v))
                })
            });
            if !borrowed {
                self.emit_destroy_value(v);
            }
        }
    }

    pub fn consume(&mut self, value: ValueId) {
        // A genuinely consumed (moved) value must no longer be forwarded
        // through a branch merge.
        self.tracker.remove(value);
        self.pop_owned_from_scope(value);
    }

    /// Remove an owned value from scope tracking WITHOUT marking it dead in the
    /// `tracker`. Used for re-threading bookkeeping (e.g. loop block params),
    /// where the value lives on as a block parameter rather than being moved.
    pub fn pop_owned_from_scope(&mut self, value: ValueId) {
        for scope in self.scope_stack.iter_mut().rev() {
            if let Some(pos) = scope
                .entries
                .iter()
                .position(|e| matches!(e, ScopeEntry::Owned(v) if *v == value))
            {
                scope.entries.remove(pos);
                return;
            }
        }
    }

    pub fn track_borrow(&mut self, value: ValueId) {
        if let Some(scope) = self.scope_stack.last_mut() {
            scope.entries.push(ScopeEntry::Borrow(value));
        }
    }

    pub(crate) fn untrack_borrow(&mut self, value: ValueId) {
        for scope in self.scope_stack.iter_mut().rev() {
            if let Some(pos) = scope
                .entries
                .iter()
                .position(|e| matches!(e, ScopeEntry::Borrow(v) if *v == value))
            {
                scope.entries.remove(pos);
                return;
            }
        }
    }

    pub fn pop_scope(&mut self) {
        self.scope_stack.pop();
    }

    /// Emit `if flag { destroy_addr(slot) }` for every conditionally-moved
    /// (`MaybeUninit`, flagged) var slot in scopes `[target_depth..]`,
    /// innermost first. This is the scope-exit half of the drop-flag design
    /// (#107): a slot moved out on only some paths can't be destroyed
    /// statically — before this, terminating exits destroyed it
    /// unconditionally (double-free on the moved path) and fallthrough exits
    /// skipped it (leak on the kept path), so nothing can depend on the old
    /// behavior. Runs before the callers' destroy snapshots: each diamond
    /// threads the still-live owned set through block params, renaming it.
    /// Scope entries are NOT marked `DefUninit` here — exits don't pop
    /// scopes, and sibling paths still need the pre-exit state.
    fn emit_guarded_destroys_from_depth(&mut self, target_depth: usize) {
        if self.is_terminated() {
            return;
        }
        // Partially moved vars drop field by field (guarded where needed).
        // Same pass as the flag-guarded destroys: both rename threaded values,
        // so both must precede the callers' destroy snapshots.
        let split: Vec<ScopeEntry> = self.scope_stack[target_depth..]
            .iter()
            .rev()
            .flat_map(|scope| scope.entries.iter().rev())
            .filter(|e| Self::var_entry_is_split(e))
            .cloned()
            .collect();
        for entry in split {
            if let ScopeEntry::Var {
                addr,
                ty,
                init,
                flag,
                paths,
                ..
            } = entry
            {
                self.drop_var_parts(addr, ty, &[], (init, flag), &paths);
            }
        }
        let pending: Vec<(ValueId, ValueId, TyId)> = self.scope_stack[target_depth..]
            .iter()
            .rev()
            .flat_map(|scope| scope.entries.iter().rev())
            .filter(|e| !Self::var_entry_is_split(e))
            .filter_map(|e| match e {
                ScopeEntry::Var {
                    init: VarInit::MaybeUninit,
                    flag: Some(flag),
                    addr,
                    ty,
                    borrowed: false,
                    ..
                } => Some((*flag, *addr, *ty)),
                _ => None,
            })
            .collect();
        for (flag, addr, ty) in pending {
            // Flag and slot are read through their original pointers — valid
            // in any later block (see `alloc_var_flag`'s design note).
            self.emit_guarded_destroy(flag, addr, ty, &[]);
        }
    }

    pub fn destroy_scope_except(&mut self, keep: &[ValueId]) {
        // End borrows first — they may reference values we're about to
        // destroy — and drop their entries so the guarded-destroy diamonds
        // below don't thread an already-ended borrow through block params.
        if let Some(scope) = self.scope_stack.last_mut() {
            let borrows: Vec<ValueId> = scope
                .entries
                .iter()
                .rev()
                .filter_map(|e| match e {
                    ScopeEntry::Borrow(v) => Some(*v),
                    _ => None,
                })
                .collect();
            scope
                .entries
                .retain(|e| !matches!(e, ScopeEntry::Borrow(_)));
            for v in borrows {
                self.push_inst(InstKind::EndBorrow { operand: v });
            }
        }
        // Flag-guarded destroys for this scope's conditionally-moved slots.
        // Must precede the snapshot below: each diamond threads the live
        // owned set through block params, renaming it.
        let last_frame = self.scope_stack.len().saturating_sub(1);
        self.emit_guarded_destroys_from_depth(last_frame);
        let keep: Vec<ValueId> = keep.iter().map(|k| self.resolve_value(*k)).collect();
        if let Some(scope) = self.scope_stack.last_mut() {
            // Snapshot in reverse declaration order before mutating the scope, so
            // owned temporaries and scope-local vars are dropped innermost-first.
            let entries: Vec<ScopeEntry> = scope.entries.iter().rev().cloned().collect();
            scope.entries.retain(|e| match e {
                ScopeEntry::Owned(v) => keep.contains(v),
                ScopeEntry::Var { .. } => true,
                ScopeEntry::Borrow(_) => false,
            });
            for entry in &entries {
                if Self::var_entry_is_split(entry) {
                    continue; // dropped per field above
                }
                match entry {
                    ScopeEntry::Owned(v) if !keep.contains(v) => {
                        self.push_inst(InstKind::DestroyValue { operand: *v });
                    },
                    // A `var` declared in this scope (an if/match arm, loop body, or
                    // closure body) that wasn't moved out must be destroyed here:
                    // this is the only cleanup the normal arm-exit / loop-back-edge
                    // fallthrough runs (terminating exits go through
                    // `destroy_scopes_to_depth`). DefInit → drop. DefUninit → moved
                    // out, nothing to drop. MaybeUninit (conditional move) → its
                    // flag-guarded destroy was emitted above (flagless slots stay
                    // a possible leak — never a double-free).
                    ScopeEntry::Var {
                        init: VarInit::DefInit,
                        addr,
                        ty,
                        borrowed: false,
                        ..
                    } => {
                        self.push_inst(InstKind::DestroyAddr {
                            address: *addr,
                            ty: *ty,
                            user_deinit: false,
                        });
                    },
                    _ => {},
                }
            }
        }
    }

    pub fn destroy_scopes_to_depth(&mut self, target_depth: usize, keep: &[ValueId]) {
        // End borrows first — they may reference values we're about to
        // destroy. `emit_end_borrow` also removes the scope entry, so the
        // terminator that follows every destroy site doesn't end the same
        // borrow a second time (and the guarded-destroy diamonds below don't
        // thread an already-ended borrow). References are deliberately left
        // tracked: `set_terminator` owns their endgame (the E497 check on
        // inside-fn jumps and the ret_borrow return carve-out) — EXCEPT named
        // binding borrows at a FUNCTION exit (depth 0): their lexical scope
        // ends right here, and the end must precede the destroys below (the
        // borrowed var slot dies in the same exit; a slot consume under an
        // open borrow is the verify error the machinery exists to catch).
        // `keep` exempts a returned borrow (ret_borrow of the binding).
        let borrow_entries: Vec<ValueId> = self.scope_stack[target_depth..]
            .iter()
            .rev()
            .flat_map(|scope| scope.entries.iter().rev())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v) => Some(*v),
                _ => None,
            })
            .collect();
        for v in borrow_entries {
            let binding_at_exit =
                target_depth == 0 && self.ref_binding_vals.contains_key(&v) && !keep.contains(&v);
            if !self.ref_results.contains(&v) || binding_at_exit {
                self.emit_end_borrow(v);
            }
        }
        // Flag-guarded destroys for conditionally-moved slots in the exited
        // scopes. Must precede the snapshot below: each diamond threads the
        // live owned set through block params, renaming it — the snapshot
        // has to read the post-diamond names.
        self.emit_guarded_destroys_from_depth(target_depth);
        let keep: Vec<ValueId> = keep.iter().map(|k| self.resolve_value(*k)).collect();
        let entries: Vec<ScopeEntry> = self.scope_stack[target_depth..]
            .iter()
            .rev()
            .flat_map(|scope| scope.entries.iter().rev().cloned())
            .collect();
        for entry in &entries {
            if Self::var_entry_is_split(entry) {
                continue; // dropped per field above
            }
            match entry {
                ScopeEntry::Owned(v) if !keep.contains(v) => {
                    self.push_inst(InstKind::DestroyValue { operand: *v });
                },
                // DefUninit: the slot was moved out (Swift `load [take]`) and owns
                // nothing — emitting DestroyAddr would double-free. Skip it.
                // MaybeUninit: the flag-guarded destroy was emitted above
                // (flagless slots stay a possible leak — never a double-free).
                // borrowed: inout self/arg — the caller owns the storage. Skip it.
                ScopeEntry::Var {
                    init: VarInit::DefUninit,
                    ..
                }
                | ScopeEntry::Var {
                    init: VarInit::MaybeUninit,
                    ..
                }
                | ScopeEntry::Var { borrowed: true, .. } => {},
                ScopeEntry::Var { addr, ty, .. } => {
                    self.push_inst(InstKind::DestroyAddr {
                        address: *addr,
                        ty: *ty,
                        user_deinit: false,
                    });
                },
                _ => {},
            }
        }
    }

    pub fn all_live_tracked(&self) -> Vec<(ValueId, TyId, Ownership)> {
        self.scope_stack
            .iter()
            .flat_map(|s| {
                s.entries.iter().filter_map(|e| match e {
                    ScopeEntry::Owned(v) => Some((*v, self.body.value(*v).ty, Ownership::Owned)),
                    // NAMED ref bindings thread through control flow as
                    // @guaranteed block args (references "1.75"): the borrow
                    // stays live across merges/loops and ends at its lexical
                    // scope exit. Single-use expression refs (ref_results)
                    // deliberately stay block-local (E497).
                    ScopeEntry::Borrow(v) if self.ref_binding_vals.contains_key(v) => {
                        Some((*v, self.body.value(*v).ty, Ownership::Guaranteed))
                    },
                    _ => None,
                })
            })
            .collect()
    }

    /// The single-use expression refs (`ref_results`, not named bindings)
    /// tracked in scope right now, in creation order.
    pub(crate) fn tracked_expr_refs(&self) -> Vec<ValueId> {
        self.scope_stack
            .iter()
            .flat_map(|s| s.entries.iter())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v)
                    if self.ref_results.contains(v) && !self.ref_binding_vals.contains_key(v) =>
                {
                    Some(*v)
                },
                _ => None,
            })
            .collect()
    }

    pub fn snapshot_scope(&self) -> ScopeSnapshot {
        ScopeSnapshot {
            scopes: self.scope_stack.iter().map(|s| s.entries.clone()).collect(),
            local_map: self.local_map.clone(),
            tracker: self.tracker.clone(),
            field_inits: self.field_inits.clone(),
        }
    }

    pub fn restore_scope(&mut self, snapshot: &ScopeSnapshot) {
        // Single-use borrows can't cross block boundaries — strip on
        // restore. NAMED ref bindings survive: they thread through control
        // flow as @guaranteed block args, and the next rebind_scope_values
        // maps the restored (pre-branch) value to the entered block's param.
        let bindings: std::collections::HashSet<ValueId> =
            self.ref_binding_vals.keys().copied().collect();
        self.scope_stack.truncate(snapshot.scopes.len());
        for (i, frame) in self.scope_stack.iter_mut().enumerate() {
            frame.entries = snapshot.scopes[i]
                .iter()
                .filter(|e| match e {
                    ScopeEntry::Borrow(v) => bindings.contains(v),
                    _ => true,
                })
                .cloned()
                .collect();
        }
        self.local_map = snapshot.local_map.clone();
        self.tracker = snapshot.tracker.clone();
        self.field_inits = snapshot.field_inits.clone();
    }

    /// Replace scope-tracked values when entering a new block.
    /// Updates scope stack, local_map, AND the shared LiveTracker.
    pub fn rebind_scope_values(&mut self, old_vals: &[ValueId], new_vals: &[ValueId]) {
        // Threaded binding borrows: the new block's @guaranteed param IS the
        // same borrow continued. Stamp it with the original's borrow_source
        // (verify tracks it as an open borrow so the scope-exit EndBorrow
        // lands and Check 4 holds) and provenance root (the escape checker
        // still sees the original root through merges — `return r` after an
        // `if` stays E494). Register it as the binding's current name.
        for (&old, &new) in old_vals.iter().zip(new_vals.iter()) {
            if old == new {
                continue;
            }
            if let Some(&local) = self.ref_binding_vals.get(&old) {
                let (src, root, span) = {
                    let d = self.body.value(old);
                    (d.borrow_source, d.root, d.span.clone())
                };
                // Remap the borrow's source through the SAME rebinding: when
                // the borrowed var slot is itself threaded (old→new in this
                // call), the continued borrow must point at the slot's new
                // name or the next block's consume-protection goes stale.
                let remap = |x: ValueId| {
                    old_vals
                        .iter()
                        .position(|&o| o == x)
                        .map(|p| new_vals[p])
                        .unwrap_or(x)
                };
                let nd = &mut self.body.values[new.index()];
                nd.borrow_source = src.map(remap).or(Some(old));
                nd.root = root;
                if nd.span.is_none() {
                    nd.span = span;
                }
                self.ref_binding_vals.insert(new, local);
                continue;
            }
            // Stage 2b: an OWNED ref-bearing value keeps its escape taint
            // through threading — a stamped root (≠ its own self-root) is
            // copied onto the continued value, Local roots remapped through
            // the same rebinding. Untainted values keep their fresh
            // self-root (the param's own id), so the owned-return check's
            // "root == self" discriminator stays sound across merges.
            // Tainted VAR SLOTS (the G1 closure: Pointer-of-ref-bearing)
            // thread their taint the same way.
            let (ownership, root, ty) = {
                let d = self.body.value(old);
                (d.ownership, d.root, d.ty)
            };
            // Refs AND frame-borrowing closures carry escape taint (#174):
            // `escape_carry`, not `contains_ref` (a closure has no ref type).
            // Any ADDRESS keeps its stamped root too: a derived address
            // (`FieldAddr`, a pinned match scrutinee) names the storage it
            // points into, and borrows taken through it after the merge must
            // still root there (`match self { .Some(&mutating v) => .Some(v) }`
            // threads the scrutinee address into each arm).
            let carries_taint = self.ctx.module.escape_carry(ty).any()
                || matches!(self.ctx.module.ty_arena.get(ty), MirTy::Pointer(_));
            if ownership == Ownership::Owned && root != RootProvenance::Local(old) && carries_taint
            {
                let remapped = match root {
                    RootProvenance::Local(w) => RootProvenance::Local(
                        old_vals
                            .iter()
                            .position(|&o| o == w)
                            .map(|p| new_vals[p])
                            .unwrap_or(w),
                    ),
                    r => r,
                };
                self.body.values[new.index()].root = remapped;
            }
        }
        for scope in self.scope_stack.iter_mut() {
            for entry in scope.entries.iter_mut() {
                match entry {
                    ScopeEntry::Owned(v) | ScopeEntry::Borrow(v) => {
                        if let Some(pos) = old_vals.iter().position(|&old| old == *v) {
                            *v = new_vals[pos];
                        }
                    },
                    _ => {},
                }
            }
        }
        for (_, binding) in self.local_map.iter_mut() {
            let v = binding.value();
            if let Some(pos) = old_vals.iter().position(|&old| old == v) {
                match binding {
                    LocalBinding::Ssa(val) => *val = new_vals[pos],
                    LocalBinding::Var(val) => *val = new_vals[pos],
                }
            }
        }
        self.tracker.rebind(old_vals, new_vals);
        // Record the rename so a held value (e.g. a call argument materialized
        // before this block boundary) can be resolved to its current SSA name.
        // Overwrite semantics keep the map at the latest binding, which is the
        // one valid in the block we're about to lower into.
        for (&old, &new) in old_vals.iter().zip(new_vals.iter()) {
            if old != new {
                self.value_forwarding.insert(old, new);
            }
        }
    }

    /// Chase `value_forwarding` to the current SSA representative of `value`.
    /// Returns `value` unchanged when it was never rebound across a block
    /// boundary. Bounded to guard against any accidental cycle.
    pub fn resolve_value(&self, value: ValueId) -> ValueId {
        let mut v = value;
        for _ in 0..10_000 {
            match self.value_forwarding.get(&v) {
                Some(&next) if next != v => v = next,
                _ => break,
            }
        }
        v
    }

    /// Finish a branch/arm: materialize an @owned result, drop arm-local owned
    /// values (keeping the result + threaded tracker values), and capture the
    /// arm's exit state. Returns `None` if the arm diverged (already terminated).
    /// Shared by `lower_if` and the match decision-tree walk.
    pub fn capture_arm_exit(&mut self, result: ValueId) -> Option<ArmExit> {
        if self.is_terminated() {
            return None;
        }
        // A merge param can't carry a borrow — materialize an @owned result.
        // An unsized one (`if c { s.trimmed() } else { … }`, a `StringSlice`)
        // has no value to copy out: it is a ref crossing the merge (E497).
        // Moving the borrow keeps the IR well-formed; the error aborts.
        let guaranteed = self.body.value(result).ownership == Ownership::Guaranteed;
        let ty = self.body.value(result).ty;
        let unsized_ref = guaranteed && self.ctx.module.is_unsized(ty);
        if unsized_ref {
            self.emit_ref_across_merge_error(result);
        }
        let result = if guaranteed {
            let owned = if unsized_ref {
                self.emit_move_value(result)
            } else {
                self.emit_copy_value(result)
            };
            // Arm-value decay: when the arm value is a tracked ref (ret_borrow
            // call result), the copy-out above was its single use — end its
            // borrow before the jump to the merge, or `set_terminator`'s sweep
            // reports a false E497. Mirrors binding decay in `lower_stmt`.
            // (A named binding's borrow is multi-use — left for the
            // terminator policy.)
            if self.ref_results.contains(&result) {
                self.end_ref_if_single_use(result);
            }
            owned
        } else {
            result
        };
        // Drop owned values local to this arm; keep the result + threaded values.
        let mut keep = vec![result];
        keep.extend(self.tracker.values());
        self.destroy_scope_except(&keep);
        // A guarded destroy in the arm exit renames threaded values; the
        // tracker was rebound in place, but `result` is ours to chase.
        let result = self.resolve_value(result);
        let block = self.current_block.expect("arm has a current block");
        Some(ArmExit {
            block,
            result,
            slots: self.tracker.slot_states(),
            var_inits: self.scope_var_inits(),
            field_inits: self.field_inits.clone(),
        })
    }

    /// Per-`var` static init-state (keyed by HIR local) across all in-scope
    /// frames, innermost wins. Used to reconcile conditional moves at merges.
    pub fn scope_var_inits(&self) -> Vec<(HirLocalId, VarState)> {
        let mut out: Vec<(HirLocalId, VarState)> = Vec::new();
        for scope in self.scope_stack.iter().rev() {
            for entry in scope.entries.iter().rev() {
                if let ScopeEntry::Var {
                    local: Some(l),
                    init,
                    paths,
                    ..
                } = entry
                    && !out.iter().any(|(k, _)| k == l)
                {
                    let state = VarState {
                        whole: *init,
                        paths: paths.iter().map(|p| p.init).collect(),
                    };
                    out.push((*l, state));
                }
            }
        }
        out
    }

    // ================================================================
    // Emit instructions
    // ================================================================

    pub fn push_inst(&mut self, kind: InstKind) {
        if self.is_terminated() {
            return;
        }
        let inst = match &self.current_span {
            Some(s) => Instruction::with_span(kind, s.clone()),
            None => Instruction::new(kind),
        };
        if let Some(block_id) = self.current_block {
            self.body.block_mut(block_id).insts.push(inst);
        }
    }

    pub fn emit_literal(&mut self, imm: Immediate) -> ValueId {
        let ty = imm.ty(&mut self.ctx.module.ty_arena);
        let result = self.alloc_value(ty, Ownership::Owned);
        self.push_inst(InstKind::Literal { result, value: imm });
        self.track_owned(result);
        result
    }

    pub fn emit_copy_value(&mut self, operand: ValueId) -> ValueId {
        let v = self.body.value(operand);
        let ty = v.ty;
        let ownership = v.ownership;
        // A copy of a non-Copyable @owned value is illegal (no clone shim). Such
        // a transfer is a move: consume the operand instead of duplicating it.
        if ownership == Ownership::Owned && self.is_non_copyable(ty) {
            return self.emit_move_value(operand);
        }
        // A copy of a non-Copyable @guaranteed value is a move-out-of-borrow:
        // there's no clone shim to duplicate it and we don't own it to move it.
        // The front-end move checker should reject this (E503); this is the
        // lowering backstop so it can never reach OSSA verify as an ICE-shaped
        // "copy of non-Copyable" failure. Diagnose with a span, then move the
        // borrow (the accumulated error aborts the build before codegen).
        if self.is_non_copyable(ty) {
            self.emit_move_out_of_borrow_backstop(ty);
            return self.emit_move_value(operand);
        }
        let result = self.alloc_value(ty, Ownership::Owned);
        self.push_inst(InstKind::CopyValue { result, operand });
        // Stage 2b: a copy of a ref-BEARING value aliases the same refs —
        // the escape taint travels with it (a stamped root ≠ the operand's
        // own self-root). Gated on contains_ref so nothing else changes.
        self.carry_ref_taint(result, operand);
        self.track_owned(result);
        result
    }

    /// Copy the operand's provenance root onto `result` when the operand is
    /// a TAINTED escape-carrying value (root differs from its own self-root).
    /// Covers ref-bearing aggregates AND closures: a bit-copy of a capturing
    /// closure (`let f = {..}; f`) still points at the same stack env, so the
    /// copy inherits the env taint — otherwise the laundered escape (#174) slips
    /// past the return check as a fresh self-rooted value.
    fn carry_ref_taint(&mut self, result: ValueId, operand: ValueId) {
        let (ty, root) = {
            let d = self.body.value(operand);
            (d.ty, d.root)
        };
        // Deep carry (through nominal fields) so copying an escape-bearing
        // struct (`let h = Holder(r: &local); let h2 = h`) keeps the field taint.
        if root != RootProvenance::Local(operand) && self.ctx.module.escape_carry(ty).any() {
            self.stamp_root(result, root);
        }
    }

    /// Join a by-value aggregate ELEMENT's escape taint into the aggregate's
    /// running taint, for the non-ref-slot path of `emit_struct`/`emit_tuple`.
    /// A field/element that carries an escape root (a captured closure, or a
    /// nested ref-bearing aggregate) and is itself TAINTED (its root is not its
    /// own self-root) makes the whole aggregate frame-bound — returning it would
    /// let the element's frame-bound storage escape (#174). Ref *slots* are
    /// handled separately by `prep_ref_slot_element`; this covers everything a
    /// ref slot is not (closures, nested structs/tuples carrying refs/closures).
    fn collect_by_value_escape_taint(
        &mut self,
        v: ValueId,
        slot_ty: Option<TyId>,
        taint: &mut Option<RootProvenance>,
    ) {
        let (vroot, vty) = {
            let d = self.body.value(v);
            (d.root, d.ty)
        };
        if vroot == RootProvenance::Local(v) || vroot.is_derived_placeholder() {
            return; // untainted (self-rooted) — nothing to carry
        }
        // Use the slot's declared type when known (the field type), else the
        // value's own type. Only carry when that type actually carries an escape.
        let ty = slot_ty.unwrap_or(vty);
        let carry = self.ctx.module.escape_carry(ty);
        if carry.any() {
            let convs = self.current_param_convs();
            // A consuming parameter's owning closure MOVED into the aggregate
            // (`View(slice: s, predicate: predicate)`) is owned by it, not
            // borrowed from the dying parameter: it carries no frame-bound
            // storage, so it must not taint a sibling ref field with E496.
            let moved_consuming = matches!(vroot, RootProvenance::Param(i)
                if convs.get(i as usize) == Some(&kestrel_mir::ParamConvention::Consuming))
                && self.body.value(v).ownership == Ownership::Owned;
            if moved_consuming && !carry.any_ref && !carry.view_closure {
                return;
            }
            *taint = Some(match *taint {
                None => vroot,
                Some(t) => t.join(vroot, &convs),
            });
        }
    }

    /// Backstop diagnostic for the lowering of a move-out-of-borrow (duplicating
    /// a non-Copyable value held only by borrow). Normally the HIR move checker
    /// rejects this first (E503); this fires only for shapes it can't see, so
    /// the build fails with a real error instead of an OSSA-verify ICE.
    fn emit_move_out_of_borrow_backstop(&mut self, ty: TyId) {
        let span = self
            .current_span
            .clone()
            .unwrap_or_else(|| Span::synthetic(0));
        let ty_str = kestrel_mir::display::ty_to_string(ty, &self.ctx.module);
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E503")
                .with_message(format!(
                    "cannot move non-copyable value of type `{ty_str}` out of a borrow"
                ))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range()).with_message(
                        "a non-copyable value cannot be moved out of a borrowed place",
                    ),
                ]),
        );
    }

    /// Reject a named function used as a value when it consumes a non-Copyable
    /// param: a call through a function value only lends its args, and the
    /// thunk can't copy this one for the function to take.
    /// Returns whether it is allowed.
    pub(super) fn check_function_value_params(&mut self, func: Entity, value_ty: TyId) -> bool {
        let MirTy::FuncThick { params, .. } = self.ctx.module.ty_arena.get(value_ty) else {
            return true;
        };
        let consumed = params
            .clone()
            .into_iter()
            .zip(self.collect_conventions(func))
            .find(|&((ty, _), conv)| {
                conv == ParamConvention::Consuming && self.is_non_copyable(ty)
            });
        let Some(((ty, _), _)) = consumed else {
            return true;
        };
        let span = self
            .current_span
            .clone()
            .unwrap_or_else(|| Span::synthetic(0));
        let ty_str = kestrel_mir::display::ty_to_string(ty, &self.ctx.module);
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E503")
                .with_message(format!(
                    "a function that consumes a non-copyable `{ty_str}` cannot be used as a function value"
                ))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message("a function value only borrows its arguments"),
                ])
                .with_notes(vec!["call the function directly".to_string()]),
        );
        false
    }

    /// Move an @owned value: produces a fresh @owned result and consumes the
    /// operand (removing it from scope + tracker so it isn't dropped or
    /// forwarded again). Used for non-Copyable transfers.
    pub fn emit_move_value(&mut self, operand: ValueId) -> ValueId {
        let ty = self.body.value(operand).ty;
        let result = self.alloc_value(ty, Ownership::Owned);
        self.push_inst(InstKind::MoveValue { result, operand });
        self.carry_ref_taint(result, operand);
        self.consume(operand);
        self.track_owned(result);
        result
    }

    pub fn emit_destroy_value(&mut self, operand: ValueId) {
        self.push_inst(InstKind::DestroyValue { operand });
        self.consume(operand);
    }

    pub fn emit_begin_borrow(&mut self, operand: ValueId) -> ValueId {
        let ty = self.body.value(operand).ty;
        let result = self.alloc_guaranteed(ty, operand);
        self.push_inst(InstKind::BeginBorrow { result, operand });
        self.track_borrow(result);
        result
    }

    /// Borrow directly from an address (e.g. a mutable self parameter).
    /// Avoids the copy_addr + begin_borrow pattern which creates an @owned
    /// copy whose destruction runs drop shims (breaking refcount for RcBox etc.)
    /// The borrow's source is the address's storage ANCHOR (the chain base),
    /// not an intermediate `FieldAddr` temp — the temp is destroyed at scope
    /// exit, and a returned borrow must not chain to it (see `addr_anchors`).
    pub fn emit_begin_borrow_addr(&mut self, address: ValueId, ty: TyId) -> ValueId {
        let anchor = self.addr_anchors.get(&address).copied().unwrap_or(address);
        let result = self.alloc_guaranteed(ty, anchor);
        self.push_inst(InstKind::BeginBorrowAddr {
            result,
            address,
            ty,
        });
        self.track_borrow(result);
        result
    }

    pub fn emit_end_borrow(&mut self, operand: ValueId) {
        self.deferred_end_borrows.retain(|&v| v != operand);
        self.untrack_borrow(operand);
        self.push_inst(InstKind::EndBorrow { operand });
    }

    /// The function-exit ownership gate, shared by the block-tail and
    /// explicit-`return` paths. Non-ret_borrow functions must return @owned —
    /// a @guaranteed tail is copied out (the historical copy guard, verbatim).
    /// A ret_borrow function returns the borrow itself: @guaranteed passes
    /// through; an @owned result is borrowed in place — its provenance root
    /// decides escape legality downstream (an owned temporary roots `Local`
    /// and is rejected by E494; verify's Return hardening backstops both
    /// directions). The returned borrow is untracked: it deliberately
    /// outlives the body (Check 4's ret_borrow carve-out forwards it).
    pub fn prepare_return_value(&mut self, value: ValueId) -> ValueId {
        let guaranteed = self.body.value(value).ownership == Ownership::Guaranteed;
        if self.ret_borrow {
            let v = if guaranteed {
                value
            } else {
                self.emit_begin_borrow(value)
            };
            self.deferred_end_borrows.retain(|&x| x != v);
            self.untrack_borrow(v);
            return v;
        }
        if guaranteed {
            let owned = self.emit_copy_value(value);
            self.emit_end_borrow(value);
            return owned;
        }
        value
    }

    pub fn drain_deferred_borrows(&mut self) {
        let borrows: Vec<ValueId> = self.deferred_end_borrows.drain(..).collect();
        for v in borrows {
            self.untrack_borrow(v);
            self.push_inst(InstKind::EndBorrow { operand: v });
        }
    }

    /// End still-tracked refs (ret_borrow call results) allocated at or
    /// after `mark`. Refs are single-use: at an expression boundary (a
    /// lowered `if` condition, the end of a statement) a ref born inside
    /// that expression and still scope-tracked has been fully used — its
    /// copy-out just didn't flow through a path that ends it (e.g. a
    /// @guaranteed field projection consumed downstream). Ending it here
    /// keeps it out of the next terminator, where it would be a false E497.
    /// The watermark spares refs born EARLIER that are legitimately pending
    /// (`add(h.peek(), if c { .. })` — the peek ref must survive to the
    /// `add` call so the arm terminator correctly reports E497).
    pub fn end_stale_refs_since(&mut self, mark: usize) {
        let stale: Vec<ValueId> = self
            .scope_stack
            .iter()
            .flat_map(|s| s.entries.iter())
            .filter_map(|e| match e {
                // Named bindings are multi-use — they survive statement/
                // condition sweeps and end at scope exit or a terminator.
                ScopeEntry::Borrow(v)
                    if v.index() >= mark
                        && self.ref_results.contains(v)
                        && !self.ref_binding_vals.contains_key(v) =>
                {
                    Some(*v)
                },
                _ => None,
            })
            .collect();
        // Newest first; a ref ended as an earlier one's kept arg is skipped.
        for v in stale.into_iter().rev() {
            if self.is_borrow_tracked(v) {
                self.end_ref(v);
            }
        }
    }

    /// Next value index — the watermark for `end_stale_refs_since`.
    pub fn ref_watermark(&self) -> usize {
        self.body.values.len()
    }

    pub fn emit_begin_mut_borrow(&mut self, operand: ValueId) -> ValueId {
        let ty = self.body.value(operand).ty;
        let result = self.alloc_guaranteed(ty, operand);
        self.push_inst(InstKind::BeginMutBorrow { result, operand });
        self.track_borrow(result);
        result
    }

    pub fn emit_begin_mut_borrow_addr(&mut self, address: ValueId, ty: TyId) -> ValueId {
        // Anchored like `emit_begin_borrow_addr` — see that doc comment.
        let anchor = self.addr_anchors.get(&address).copied().unwrap_or(address);
        let result = self.alloc_guaranteed(ty, anchor);
        self.push_inst(InstKind::BeginMutBorrowAddr {
            result,
            address,
            ty,
        });
        self.track_borrow(result);
        result
    }

    pub fn emit_end_mut_borrow(&mut self, operand: ValueId) {
        self.untrack_borrow(operand);
        self.push_inst(InstKind::EndMutBorrow { operand });
    }

    pub fn emit_op1(&mut self, op: Op, arg: ValueId, result_ty: TyId) -> ValueId {
        let result = self.alloc_value(result_ty, Ownership::Owned);
        self.push_inst(InstKind::Op1 { result, op, arg });
        self.track_owned(result);
        result
    }

    pub fn emit_op2(&mut self, op: Op, lhs: ValueId, rhs: ValueId, result_ty: TyId) -> ValueId {
        let result = self.alloc_value(result_ty, Ownership::Owned);
        self.push_inst(InstKind::Op2 {
            result,
            op,
            lhs,
            rhs,
        });
        self.track_owned(result);
        result
    }

    pub fn emit_op3(
        &mut self,
        op: Op,
        a: ValueId,
        b: ValueId,
        c: ValueId,
        result_ty: TyId,
    ) -> ValueId {
        let result = self.alloc_value(result_ty, Ownership::Owned);
        self.push_inst(InstKind::Op3 {
            result,
            op,
            a,
            b,
            c,
        });
        self.track_owned(result);
        result
    }

    /// Coerce a value destined for an @owned aggregate slot (tuple element,
    /// struct field, enum payload) to @owned. A @guaranteed element is a
    /// *borrow*; packing it into an @owned aggregate (which then `consume`s it)
    /// would make the aggregate alias the borrow, so once the borrow's source
    /// drops the aggregate dangles — and double-frees when the aggregate drops.
    /// Clone borrows to @owned. (Arises when a by-value — i.e. borrowed —
    /// param escapes into storage, e.g. `Headers.add` doing
    /// `self.entries.append((name, value))`.) Non-Copyable borrows are left
    /// alone: cloning them is illegal and the frontend rejects such escapes.
    pub(super) fn own_aggregate_element(&mut self, v: ValueId) -> ValueId {
        // Resolve any element value renamed by a block-boundary rebind since it
        // was prepared. When a *later* aggregate element expression splits the
        // current block (a `try`/`if`/`match` field), the values of the earlier
        // elements are threaded through the new blocks and renamed at the merge
        // (recorded in `value_forwarding`); the held element value still names
        // the stranded pre-split id. Without this, the aggregate would consume
        // the stale id while the live threaded twin stays tracked in scope and
        // is dropped at scope exit — an over-release that double-frees any
        // COW-shared element. Mirrors the same resolution in `emit_call_inner`.
        let v = self.resolve_value(v);
        let vd = self.body.value(v);
        let guaranteed = vd.ownership == Ownership::Guaranteed;
        let ty = vd.ty;
        if guaranteed && !self.is_non_copyable(ty) {
            self.emit_copy_value(v)
        } else {
            v
        }
    }

    /// Stage 2b packaging: prepare one element bound for a REF slot. The
    /// borrow itself is the operand — the address is the payload: no
    /// copy-to-owned (that would clone the POINTEE) and, for @guaranteed
    /// operands, no consume (a borrow isn't owned; consuming would also
    /// un-thread a named binding). The ref's provenance joins the
    /// aggregate's taint; a fresh single-use expression ref has done its
    /// job once packaged (collected in `end_after`, ended after the inst).
    fn prep_ref_slot_element(
        &mut self,
        v: ValueId,
        taint: &mut Option<RootProvenance>,
        end_after: &mut Vec<ValueId>,
    ) -> ValueId {
        let v = self.resolve_value(v);
        let (root, guaranteed) = {
            let d = self.body.value(v);
            (d.root, d.ownership == Ownership::Guaranteed)
        };
        let convs = self.current_param_convs();
        *taint = Some(match taint.take() {
            None => root,
            Some(j) => j.join(root, &convs),
        });
        if guaranteed && self.ref_results.contains(&v) && !self.ref_binding_vals.contains_key(&v) {
            end_after.push(v);
        }
        v
    }

    /// Is the declared (substituted) slot type at `slot` a `&T`?
    pub(crate) fn slot_is_ref(&self, slot_tys: &[TyId], slot: usize) -> bool {
        slot_tys
            .get(slot)
            .is_some_and(|&t| matches!(self.ctx.module.ty_arena.get(t), MirTy::Ref { .. }))
    }

    pub fn emit_struct(&mut self, ty: TyId, fields: Vec<(FieldIdx, ValueId)>) -> ValueId {
        let slot_tys = self.struct_field_tys(ty);
        let result = self.alloc_value(ty, Ownership::Owned);
        let mut taint: Option<RootProvenance> = None;
        let mut end_after: Vec<ValueId> = Vec::new();
        let fields: Vec<(FieldIdx, ValueId)> = fields
            .into_iter()
            .map(|(idx, v)| {
                if self.slot_is_ref(&slot_tys, idx.index()) {
                    (
                        idx,
                        self.prep_ref_slot_element(v, &mut taint, &mut end_after),
                    )
                } else {
                    // A by-value field carrying an escape root — a captured
                    // closure or a nested ref-bearing aggregate — taints the
                    // whole struct: returning it would let the field's
                    // frame-bound storage escape (#174 struct-field laundering).
                    self.collect_by_value_escape_taint(
                        v,
                        slot_tys.get(idx.index()).copied(),
                        &mut taint,
                    );
                    (idx, self.own_aggregate_element(v))
                }
            })
            .collect();
        for &(_, v) in &fields {
            // @guaranteed ref-slot operands are borrows — never consumed.
            if self.body.value(v).ownership == Ownership::Owned {
                self.consume(v);
            }
        }
        if let Some(root) = taint {
            self.stamp_root(result, root);
        }
        self.push_inst(InstKind::Struct { result, ty, fields });
        for v in end_after {
            self.end_ref_if_single_use(v);
        }
        self.track_owned(result);
        result
    }

    pub fn emit_tuple(&mut self, ty: TyId, elements: Vec<ValueId>) -> ValueId {
        let slot_tys = self.tuple_elem_tys(ty);
        let result = self.alloc_value(ty, Ownership::Owned);
        let mut taint: Option<RootProvenance> = None;
        let mut end_after: Vec<ValueId> = Vec::new();
        let elements: Vec<ValueId> = elements
            .into_iter()
            .enumerate()
            .map(|(i, v)| {
                if self.slot_is_ref(&slot_tys, i) {
                    self.prep_ref_slot_element(v, &mut taint, &mut end_after)
                } else {
                    // By-value escape-carrying element taints the tuple (#174).
                    self.collect_by_value_escape_taint(v, slot_tys.get(i).copied(), &mut taint);
                    self.own_aggregate_element(v)
                }
            })
            .collect();
        for &v in &elements {
            if self.body.value(v).ownership == Ownership::Owned {
                self.consume(v);
            }
        }
        if let Some(root) = taint {
            self.stamp_root(result, root);
        }
        self.push_inst(InstKind::Tuple { result, elements });
        for v in end_after {
            self.end_ref_if_single_use(v);
        }
        self.track_owned(result);
        result
    }

    /// A tuple that only lends its elements: a @guaranteed value holding their
    /// bits, for a call that borrows it (the `Args` of a calling protocol).
    /// Nothing is copied or consumed, so the caller must keep every element's
    /// borrow open until the call is done.
    pub(super) fn emit_lent_tuple(&mut self, ty: TyId, elements: Vec<ValueId>) -> ValueId {
        let slot_tys = self.tuple_elem_tys(ty);
        let convs = self.current_param_convs();
        let mut root: Option<RootProvenance> = None;
        let mut end_after: Vec<ValueId> = Vec::new();
        let mut lent = Vec::with_capacity(elements.len());
        for (i, v) in elements.into_iter().enumerate() {
            if self.slot_is_ref(&slot_tys, i) {
                lent.push(self.prep_ref_slot_element(v, &mut root, &mut end_after));
                continue;
            }
            let v = self.resolve_value(v);
            let from = self.body.value(v).root;
            root = Some(root.take().map_or(from, |r| r.join(from, &convs)));
            lent.push(v);
        }
        let root = root.unwrap_or(RootProvenance::PointerDerived { mutable: false });
        let result = self.alloc_guaranteed_rooted(ty, root);
        self.push_inst(InstKind::Tuple {
            result,
            elements: lent,
        });
        for v in end_after {
            self.end_ref_if_single_use(v);
        }
        result
    }

    pub fn emit_enum_variant(
        &mut self,
        enum_ty: TyId,
        variant: VariantIdx,
        payload: Vec<ValueId>,
    ) -> ValueId {
        // A boxed `indirect` case: `payload` is the declared fields; the
        // physical payload is their box (`body/indirect.rs`).
        let (payload, slot_tys) = match self.indirect_case(enum_ty, variant) {
            Some(case) => {
                let boxed = self.emit_indirect_box(&case, payload);
                (vec![boxed], vec![case.box_ty])
            },
            None => (payload, self.enum_variant_payload_tys(enum_ty, variant)),
        };
        let result = self.alloc_value(enum_ty, Ownership::Owned);
        let mut taint: Option<RootProvenance> = None;
        let mut end_after: Vec<ValueId> = Vec::new();
        let payload: Vec<ValueId> = payload
            .into_iter()
            .enumerate()
            .map(|(i, v)| {
                if self.slot_is_ref(&slot_tys, i) {
                    self.prep_ref_slot_element(v, &mut taint, &mut end_after)
                } else {
                    // By-value escape-carrying payload taints the case, as
                    // in structs and tuples (`.Some({ k })`).
                    self.collect_by_value_escape_taint(v, slot_tys.get(i).copied(), &mut taint);
                    self.own_aggregate_element(v)
                }
            })
            .collect();
        for &v in &payload {
            if self.body.value(v).ownership == Ownership::Owned {
                self.consume(v);
            }
        }
        if let Some(root) = taint {
            self.stamp_root(result, root);
        }
        self.push_inst(InstKind::Enum {
            result,
            enum_ty,
            variant,
            payload,
        });
        for v in end_after {
            self.end_ref_if_single_use(v);
        }
        self.track_owned(result);
        result
    }

    pub fn emit_struct_extract(
        &mut self,
        operand: ValueId,
        field: FieldIdx,
        result_ty: TyId,
    ) -> ValueId {
        // Stage 2b ref slot: the extraction loads the stored address — see
        // `extract_ref_slot`. Never the copy path (it would clone the
        // POINTEE).
        if let MirTy::Ref { pointee, .. } = self.ctx.module.ty_arena.get(result_ty) {
            let pointee = *pointee;
            return self.extract_ref_slot(operand, pointee, |s, result, view| {
                s.push_inst(InstKind::StructExtract {
                    result,
                    operand: view,
                    field,
                });
            });
        }
        let operand_ownership = self.body.value(operand).ownership;
        if operand_ownership == Ownership::Guaranteed {
            let result = self.alloc_guaranteed(result_ty, operand);
            self.push_inst(InstKind::StructExtract {
                result,
                operand,
                field,
            });
            result
        } else {
            // Borrow → extract (@guaranteed) → copy (@owned). Operand stays alive
            // for the tracker and further extractions.
            let borrow = self.emit_begin_borrow(operand);
            let field_ref = self.alloc_guaranteed(result_ty, borrow);
            self.push_inst(InstKind::StructExtract {
                result: field_ref,
                operand: borrow,
                field,
            });
            if self.is_non_copyable(result_ty) {
                // A non-Copyable field can't be duplicated — hand back the
                // @guaranteed view. The borrow is left open (ended at scope
                // exit via the tracker) so the field_ref stays valid for reads.
                return field_ref;
            }
            let result = self.emit_copy_value(field_ref);
            self.emit_end_borrow(borrow);
            result
        }
    }

    pub fn emit_tuple_extract(&mut self, operand: ValueId, index: u32, result_ty: TyId) -> ValueId {
        // Stage 2b ref slot — see `extract_ref_slot`.
        if let MirTy::Ref { pointee, .. } = self.ctx.module.ty_arena.get(result_ty) {
            let pointee = *pointee;
            return self.extract_ref_slot(operand, pointee, |s, result, view| {
                s.push_inst(InstKind::TupleExtract {
                    result,
                    operand: view,
                    index,
                });
            });
        }
        let operand_ownership = self.body.value(operand).ownership;
        if operand_ownership == Ownership::Guaranteed {
            let result = self.alloc_guaranteed(result_ty, operand);
            self.push_inst(InstKind::TupleExtract {
                result,
                operand,
                index,
            });
            result
        } else {
            // Borrow → extract (@guaranteed) → copy (@owned). Operand stays alive.
            let borrow = self.emit_begin_borrow(operand);
            let elem_ref = self.alloc_guaranteed(result_ty, borrow);
            self.push_inst(InstKind::TupleExtract {
                result: elem_ref,
                operand: borrow,
                index,
            });
            if self.is_non_copyable(result_ty) {
                // A non-Copyable element can't be duplicated — hand back the
                // @guaranteed view (the borrow stays open, ended at scope exit
                // via the tracker), exactly as `emit_struct_extract` does. This
                // makes `t.0.field` reading a Copyable field through a
                // non-Copyable tuple element a borrow, not a false
                // move-out-of-borrow (#164).
                return elem_ref;
            }
            let result = self.emit_copy_value(elem_ref);
            self.emit_end_borrow(borrow);
            result
        }
    }

    /// Consume an @owned enum value, moving ALL payload fields of `variant` out
    /// as @owned results (one per `field_tys`). Used by match move-out so a
    /// non-Copyable payload is moved rather than illegally copied.
    pub fn emit_destructure_enum(
        &mut self,
        operand: ValueId,
        variant: VariantIdx,
        field_tys: &[TyId],
    ) -> Vec<ValueId> {
        // A boxed `indirect` case: move the box out, then its payload.
        if let Some(case) = self.indirect_case(self.body.value(operand).ty, variant) {
            let boxed = self.alloc_value(case.box_ty, Ownership::Owned);
            self.push_inst(InstKind::DestructureEnum {
                results: vec![boxed],
                operand,
                variant,
            });
            self.consume(operand);
            self.track_owned(boxed);
            return self.emit_indirect_unbox(&case, boxed);
        }
        let results: Vec<ValueId> = field_tys
            .iter()
            .map(|&ty| self.alloc_value(ty, Ownership::Owned))
            .collect();
        self.push_inst(InstKind::DestructureEnum {
            results: results.clone(),
            operand,
            variant,
        });
        self.consume(operand);
        for &r in &results {
            self.track_owned(r);
        }
        results
    }

    /// Consume an @owned struct value, moving ALL fields out as @owned results.
    /// Each result is an INDEPENDENTLY tracked owner — which is what lets a
    /// `consuming` closure body move one capture out while the ordinary scope
    /// teardown drops the rest.
    pub fn emit_destructure_struct(
        &mut self,
        operand: ValueId,
        field_tys: &[TyId],
    ) -> Vec<ValueId> {
        let results: Vec<ValueId> = field_tys
            .iter()
            .map(|&ty| self.alloc_value(ty, Ownership::Owned))
            .collect();
        self.push_inst(InstKind::DestructureStruct {
            results: results.clone(),
            operand,
        });
        self.consume(operand);
        for &r in &results {
            self.track_owned(r);
        }
        results
    }

    /// Consume an @owned tuple value, moving ALL elements out as @owned results.
    pub fn emit_destructure_tuple(&mut self, operand: ValueId, elem_tys: &[TyId]) -> Vec<ValueId> {
        let results: Vec<ValueId> = elem_tys
            .iter()
            .map(|&ty| self.alloc_value(ty, Ownership::Owned))
            .collect();
        self.push_inst(InstKind::DestructureTuple {
            results: results.clone(),
            operand,
        });
        self.consume(operand);
        for &r in &results {
            self.track_owned(r);
        }
        results
    }

    /// The raw `bits`-wide integer of an integer scrutinee, for a switch.
    /// Codegen reads the value at the result type's width.
    pub fn emit_int_discriminant(&mut self, operand: ValueId, bits: u32) -> ValueId {
        let arena = &mut self.ctx.module.ty_arena;
        let ty = match bits {
            8 => arena.i8(),
            16 => arena.i16(),
            32 => arena.i32(),
            _ => arena.i64(),
        };
        let result = self.alloc_value(ty, Ownership::Owned);
        self.push_inst(InstKind::Discriminant { result, operand });
        self.track_owned(result);
        result
    }

    pub fn emit_discriminant(&mut self, operand: ValueId) -> ValueId {
        let i32_ty = self.ctx.module.ty_arena.i32();
        let result = self.alloc_value(i32_ty, Ownership::Owned);
        self.push_inst(InstKind::Discriminant { result, operand });
        self.track_owned(result);
        result
    }

    /// Is this `Def` entity a stored global — a module-level `var`/`let` or a
    /// `static var`/`let` member — whose storage is a GlobalRef? Both are
    /// `NodeKind::Field` with no `Callable` (a computed `get`/`set` member is
    /// `Callable`; an instance field is `Field`+`!Callable` too but never
    /// appears as a bare `Def`, only `self.x`). This is the criterion
    /// `lower_def` already uses to READ a global, and it is timing-independent:
    /// a forward-referenced global isn't yet in `module.statics` while an
    /// earlier body lowers, but codegen registers every static before it runs,
    /// so the GlobalRef resolves. Checking `module.statics` here silently
    /// missed forward refs (a lost write); the `Static` component alone is too
    /// broad (static methods carry it).
    ///
    /// A property REQUIREMENT (`static var size: Int64 { get }` in a protocol)
    /// is also bodyless, but it has no storage: `Self.size` dispatches its
    /// getter through the witness (`lower_def`), in every position.
    pub fn is_stored_global_def(&self, entity: Entity) -> bool {
        use kestrel_ast_builder::NodeKind;
        let world = self.ctx.world;
        world.get::<NodeKind>(entity) == Some(&NodeKind::Field)
            && world.get::<kestrel_ast_builder::Callable>(entity).is_none()
            && !world
                .parent_of(entity)
                .is_some_and(|p| world.get::<NodeKind>(p) == Some(&NodeKind::Protocol))
    }

    /// The storage address of a stored global of type `ty`. It is typed
    /// `Pointer[ty]` like every other address: `StoreAssign` finds the drop
    /// of the old value through the pointee.
    pub fn emit_global_ref(&mut self, entity: Entity, ty: TyId) -> ValueId {
        let ptr_ty = self.ctx.module.ty_arena.pointer(ty);
        let result = self.alloc_value(ptr_ty, Ownership::Owned);
        // Globals outlive every call — borrows rooted here may escape returns.
        self.stamp_root(result, RootProvenance::Static);
        self.push_inst(InstKind::GlobalRef { result, entity });
        self.track_owned(result);
        result
    }

    /// Override a value's provenance root after allocation. Used where the
    /// root is known better than the alloc-time default: globals (`Static`)
    /// and the `ptr_ref`/`ptr_mut_ref` intrinsics (`PointerDerived`).
    pub fn stamp_root(&mut self, value: ValueId, root: RootProvenance) {
        self.body.values[value.index()].root = root;
    }

    pub fn emit_uninit(&mut self, ty: TyId) -> ValueId {
        let ptr_ty = self.ctx.module.ty_arena.pointer(ty);
        let result = self.alloc_value(ptr_ty, Ownership::Owned);
        self.push_inst(InstKind::Uninit { result, ty });
        self.track_owned(result);
        result
    }

    pub fn emit_field_addr(&mut self, base: ValueId, ty: TyId, field: FieldIdx) -> ValueId {
        // Result type is Pointer[field_type], not Pointer[struct_type].
        // The expand pass uses the pointer's pointee type to decide which
        // drop shim to call for StoreAssign; using the struct type would
        // destroy the whole struct starting at the field's address.
        // Tuple container: the element type is the pointee directly (no
        // entity/field substitution). Mirrors the struct branch's result —
        // codegen's `struct_field_offset` likewise special-cases tuples.
        if let MirTy::Tuple(elems) = self.ctx.module.ty_arena.get(ty) {
            let field_ty = elems[field.index()];
            return self.finish_field_addr(base, ty, field, field_ty);
        }
        let field_ty = if let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(ty)
        {
            let entity = *entity;
            let type_args = type_args.clone();
            if let Some(raw_ft) = self.ctx.resolve_field_ty(entity, field) {
                if type_args.is_empty() {
                    raw_ft
                } else {
                    let mut subst = kestrel_mir::SubstMap::new();
                    if let Some(def) = self.ctx.module.structs.get(&entity) {
                        for (tp, &ta) in def.type_params.iter().zip(type_args.iter()) {
                            subst.type_params.insert(tp.entity, ta);
                        }
                    }
                    kestrel_mir::substitute(&mut self.ctx.module.ty_arena, raw_ft, &subst)
                }
            } else {
                ty
            }
        } else {
            ty
        };
        self.finish_field_addr(base, ty, field, field_ty)
    }

    /// Tail of `emit_field_addr`: allocate the `Pointer[field_ty]` result,
    /// inherit the base's provenance root + storage anchor, and push the
    /// FieldAddr inst. Shared by struct and tuple containers.
    fn finish_field_addr(
        &mut self,
        base: ValueId,
        ty: TyId,
        field: FieldIdx,
        field_ty: TyId,
    ) -> ValueId {
        let ptr_ty = self.ctx.module.ty_arena.pointer(field_ty);
        let result = self.alloc_value(ptr_ty, Ownership::Owned);
        // A field address lives exactly where its base lives: inherit the
        // base's provenance root. Without this the address self-roots
        // `Local` (the alloc_value funnel only chases borrow_source, and
        // addresses are owned), severing the Param(i) root of a `mutating`
        // receiver — every `-> &T { self.v }` projection then failed E494
        // "borrows local" even though the verifier accepts Param roots.
        // Chains (`self.a.b`) compose transitively; Begin(Mut)BorrowAddr
        // results inherit from the address via borrow_source as before.
        let base_root = self.body.value(base).root;
        self.stamp_root(result, base_root);
        // Thread the storage anchor: borrows through this derived address
        // record the chain's BASE as their source (see `addr_anchors`).
        let anchor = self.addr_anchors.get(&base).copied().unwrap_or(base);
        self.addr_anchors.insert(result, anchor);
        self.push_inst(InstKind::FieldAddr {
            result,
            base,
            ty,
            field,
        });
        self.track_owned(result);
        result
    }

    /// G1 closure (stage 2b): a TAINTED ref-bearing value stored into a
    /// var slot taints the SLOT's root (monotone join — reassignments only
    /// tighten), and loads inherit it — so
    /// `var o = .Some(&local); return o` stays E494 instead of laundering
    /// the taint through memory. Param-rooted stores keep slots (and their
    /// loads) returnable: the cursor-in-a-var flagship is unaffected.
    fn taint_slot_from_store(&mut self, address: ValueId, value: ValueId) {
        let v_root = self.body.value(value).root;
        // Any non-self root is provenance worth keeping: ref-bearing values
        // (the original G1 case) AND stack-env closures (root = join of
        // captures, #174). With lets living at addresses (#107), a tainted
        // value routinely round-trips through a slot — dropping the root
        // here would launder the escape (`let f = { closure }; f`).
        if v_root == RootProvenance::Local(value) {
            return;
        }
        let slot_root = self.body.value(address).root;
        let new_root = if slot_root == RootProvenance::Local(address) {
            v_root
        } else {
            let convs = self.current_param_convs();
            slot_root.join(v_root, &convs)
        };
        self.stamp_root(address, new_root);
    }

    /// Value semantics for a borrowed argument that overlaps a `mutating`
    /// argument of the same call (`xs.append(contentsOf: xs)`, `f(p, p)`,
    /// `g(arr, arr(at: 0))`): the borrowed one is the value AT the call, as in
    /// Swift. Without this the callee's writes through the `mutating` side
    /// show through the borrow, or free the storage it reads. The overlap is
    /// decided on storage roots (borrow-source chain, then the address
    /// anchor), and the borrowed argument is replaced by a borrow of a copy
    /// taken now — for COW storage a refcount bump, so the write that follows
    /// copies instead. Types whose copy is unknowable before mono (a bare
    /// type parameter) or impossible (`not Copyable`) keep the alias.
    fn snapshot_overlapping_borrows(&mut self, args: &mut [CallArg]) {
        let mut_roots: Vec<ValueId> = args
            .iter()
            .filter(|a| a.convention == ParamConvention::MutBorrow)
            .filter_map(|a| self.storage_root(a.value))
            .collect();
        if mut_roots.is_empty() {
            return;
        }
        for a in args.iter_mut() {
            if a.convention != ParamConvention::Borrow
                || self.body.value(a.value).ownership != Ownership::Guaranteed
            {
                continue;
            }
            let Some(root) = self.storage_root(a.value) else {
                continue;
            };
            if !mut_roots.contains(&root) {
                continue;
            }
            // A peeled view (`xs.append(contentsOf: xs)` lends `xs.value`)
            // snapshots its wrapper and peels again from the copy.
            if let Some((base, base_ty, peels)) = self.peeled_arg_views.get(&a.value).cloned() {
                if self.is_non_copyable(base_ty) || self.copy_behavior_is_mono_dependent(base_ty) {
                    continue;
                }
                let snapshot = self.emit_copy_value(base);
                let recv = CallArg {
                    value: self.emit_begin_borrow(snapshot),
                    convention: ParamConvention::Borrow,
                };
                a.value = self.apply_indirection_chain(recv, base_ty, &peels, false);
                continue;
            }
            let ty = self.body.value(a.value).ty;
            if self.is_non_copyable(ty) || self.copy_behavior_is_mono_dependent(ty) {
                continue;
            }
            let snapshot = self.emit_copy_value(a.value);
            a.value = self.emit_begin_borrow(snapshot);
        }
    }

    /// The storage a borrowed value reads: follow the borrow-source chain to
    /// its origin, then a field address to the slot it projects from.
    fn storage_root(&self, v: ValueId) -> Option<ValueId> {
        let mut cur = v;
        for _ in 0..64 {
            match self.body.value(cur).borrow_source {
                Some(src) if src != cur => cur = src,
                _ => break,
            }
        }
        if cur == v {
            return None;
        }
        Some(self.addr_anchors.get(&cur).copied().unwrap_or(cur))
    }

    /// A callee may store any view-closure-carrying argument into a
    /// `mutating` argument whose type can hold one (`func set(_ slot:
    /// mutating () -> (), f: () -> ()) { slot = f }`), so that argument's
    /// slot joins their taint, exactly as a direct store would. Only bare
    /// closures and tuples reach here: stored fields cannot hold a view
    /// closure (E626) and generic storage requires `Static`
    /// (docs/design/closure-fields.md).
    fn taint_mutating_destinations(&mut self, args: &[CallArg]) {
        let carries_view = |this: &Self, v: ValueId| {
            this.ctx
                .module
                .escape_carry(this.body.value(v).ty)
                .view_closure
        };
        let sources: Vec<ValueId> = args
            .iter()
            .filter(|a| a.convention != ParamConvention::MutBorrow && carries_view(self, a.value))
            .map(|a| a.value)
            .collect();
        if sources.is_empty() {
            return;
        }
        let slots: Vec<ValueId> = args
            .iter()
            .filter(|a| a.convention == ParamConvention::MutBorrow && carries_view(self, a.value))
            .filter_map(|a| self.body.value(a.value).borrow_source)
            .collect();
        for slot in slots {
            for &src in &sources {
                self.taint_slot_from_store(slot, src);
            }
        }
    }

    /// The load half of the G1 closure: a load/take from a tainted slot
    /// carries the slot's root. Not gated on `contains_ref` — the slot only
    /// carries a non-self root when `taint_slot_from_store` stamped one
    /// (refs AND stack-env closures), and both must survive the round-trip.
    fn inherit_slot_taint(&mut self, result: ValueId, address: ValueId, _ty: TyId) {
        let slot_root = self.body.value(address).root;
        if slot_root != RootProvenance::Local(address) {
            self.stamp_root(result, slot_root);
        }
    }

    pub fn emit_store_init(&mut self, address: ValueId, value: ValueId) {
        let value = if self.body.value(value).ownership == Ownership::Guaranteed {
            self.emit_copy_value(value)
        } else {
            value
        };
        self.taint_slot_from_store(address, value);
        self.push_inst(InstKind::StoreInit { address, value });
        self.consume(value);
    }

    /// Store a borrowed (`@guaranteed`) value's bits into freshly-`Uninit`
    /// storage without duplicating ownership — no `CopyValue`, no consume.
    /// Codegen lowers this to a bitwise `copy_aggregate`/store, so the slot
    /// ends up aliasing the borrow's underlying storage (for a non-copyable
    /// value, its `env_ptr`). Sound only when the destination never outlives
    /// the borrow and is never dropped — e.g. a non-escaping closure's
    /// capture env, which is caller-stack-allocated and not destroyed. Used to
    /// borrow-capture a called-not-stored closure (comparator/predicate)
    /// without the illegal copy of a non-Copyable `@thick` value.
    pub fn emit_store_init_borrowed(&mut self, address: ValueId, value: ValueId) {
        debug_assert_eq!(
            self.body.value(value).ownership,
            Ownership::Guaranteed,
            "emit_store_init_borrowed expects a @guaranteed value; use emit_store_init for @owned",
        );
        self.push_inst(InstKind::StoreInit { address, value });
    }

    pub fn emit_store_assign(&mut self, address: ValueId, value: ValueId) {
        let value = if self.body.value(value).ownership == Ownership::Guaranteed {
            self.emit_copy_value(value)
        } else {
            value
        };
        self.taint_slot_from_store(address, value);
        self.push_inst(InstKind::StoreAssign { address, value });
        self.consume(value);
    }

    pub fn emit_load(&mut self, address: ValueId, ty: TyId) -> ValueId {
        let result = self.alloc_value(ty, Ownership::Owned);
        self.inherit_slot_taint(result, address, ty);
        self.push_inst(InstKind::Load { result, address });
        self.track_owned(result);
        result
    }

    /// Whether this frame OWNS `local`'s var slot at `addr`, so a consuming
    /// read may move out of it. Not owned: a `mutating` param (its address is
    /// @guaranteed — the caller's storage) or a closure's view capture (the
    /// defining frame's slot, possibly aliasing a borrow; the closure may run
    /// again). Those reads copy instead.
    pub(crate) fn owns_var_slot(&self, local: HirLocalId, addr: ValueId) -> bool {
        self.body.value(addr).ownership == Ownership::Owned
            && !self.view_captured_locals.contains(&local)
    }

    pub fn emit_take(&mut self, address: ValueId, ty: TyId) -> ValueId {
        let result = self.alloc_value(ty, Ownership::Owned);
        self.inherit_slot_taint(result, address, ty);
        // Default to independent (memcpy); the post-mono mark_independent_takes
        // pass flips provably-safe moves to aliasing.
        self.push_inst(InstKind::Take {
            result,
            address,
            ty,
            independent: true,
        });
        self.track_owned(result);
        result
    }

    pub fn emit_copy_addr(&mut self, address: ValueId, ty: TyId) -> ValueId {
        // Borrow the address, then CopyValue to get an @owned clone.
        // CopyValue goes through the expand pass → proper clone for Named
        // types (e.g. RcBox refcount bump), balancing the later DestroyValue.
        let borrow = self.emit_begin_borrow_addr(address, ty);
        let result = self.emit_copy_value(borrow);
        self.emit_end_borrow(borrow);
        result
    }

    pub fn emit_apply_partial(
        &mut self,
        callee: Callee,
        captures: Vec<ValueId>,
        result_ty: TyId,
    ) -> ValueId {
        let result = self.alloc_value(result_ty, Ownership::Owned);

        // Escape provenance (#174): the environment holds addresses into THIS
        // frame, so the closure value cannot outlive it — exactly like a
        // `&local`. Root it at the join over `Local(cap)` for every capture; a
        // no-capture closure is a bare function pointer (`Static`,
        // returnable).
        let roots: Vec<RootProvenance> =
            captures.iter().map(|&c| RootProvenance::Local(c)).collect();
        match roots.split_first() {
            Some((&first, rest)) => {
                let convs = self.current_param_convs();
                let root = rest.iter().fold(first, |acc, &r| acc.join(r, &convs));
                self.stamp_root(result, root);
            },
            None => self.stamp_root(result, RootProvenance::Static),
        }

        for &v in &captures {
            self.consume(v);
        }
        self.push_inst(InstKind::ApplyPartial {
            result,
            callee,
            captures,
        });
        self.track_owned(result);
        result
    }

    // ================================================================
    // Emit calls
    // ================================================================

    /// `ret_ref_hint`: the call's instantiated return is a ref (`Some(mutating)`)
    /// per inference (`TypedBody.ref_return_calls`) — known only for calls
    /// lowered from a HIR call expression (`emit_call_for_expr`).
    fn emit_call_inner(
        &mut self,
        callee: Callee,
        mut args: Vec<CallArg>,
        result_ty: Option<TyId>,
        ret_ref_hint: Option<bool>,
    ) -> Option<ValueId> {
        // Resolve any arg / indirect-callee value that was renamed by a
        // block-boundary rebind since it was prepared (e.g. an @owned arg
        // materialized before a control-flow sibling arg, threaded through the
        // new blocks and renamed at the merge). Without this the Call would
        // reference a value stranded at a predecessor block's exit.
        for a in args.iter_mut() {
            a.value = self.resolve_value(a.value);
        }
        self.snapshot_overlapping_borrows(&mut args);
        let callee = match callee {
            Callee::Thin(v) => Callee::Thin(self.resolve_value(v)),
            Callee::Thick(v) => Callee::Thick(self.resolve_value(v)),
            Callee::C(v) => Callee::C(self.resolve_value(v)),
            other => other,
        };
        // ret_borrow callee? Only Direct callees can be: function values
        // (Thin/Thick) are rejected by E491 and witness ref-returns are out
        // of stage 1's scope. `result_ty` is already the PEELED pointee
        // (ResolvedTy lowering peels Ref), so the convention must come from
        // the callee's signature, not the result type.
        // THE single ret-convention source is the entity-keyed front-end
        // query (`CallableRefReturn`), NOT the callee's lowered FunctionDef:
        // `module.functions` fills incrementally as declarations lower, so a
        // FunctionDef lookup misses callees whose defining file lowers later
        // (array.ks lowers before pointer.ks — `Pointer.value` would fall
        // back to a value-convention result and break the returned ref).
        let ret_ref_mutating: Option<bool> = match &callee {
            Callee::Direct { func, .. } => self
                .ctx
                .query
                .query(kestrel_hir_lower::CallableRefReturn {
                    entity: *func,
                    root: self.ctx.root,
                })
                .map(|r| r.mutating),
            // Stage 2d: a witness call to a `-> &Self.Item`-shaped
            // requirement is a ret_borrow call too — derive from the
            // PROTOCOL method's declared return (the E458 exact-shape rule
            // guarantees every impl agrees). Without this arm the returned
            // raw pointer registered as an owned value and the pointer
            // BITS read as the pointee (generic-dispatch corruption).
            Callee::Witness {
                protocol, method, ..
            } => self
                .find_protocol_method_entity(*protocol, method)
                .or_else(|| self.find_protocol_extension_member(*protocol, method))
                .and_then(|entity| {
                    self.ctx.query.query(kestrel_hir_lower::CallableRefReturn {
                        entity,
                        root: self.ctx.root,
                    })
                })
                .map(|r| r.mutating),
            _ => None,
        };
        // A generic return that is a ref only once instantiated (`-> I.Ref`
        // at `I.Ref = &T`): the mono instance hands back the pointer, so the
        // caller must register it like a ret_borrow result.
        let ret_ref_mutating = ret_ref_mutating.or(ret_ref_hint);
        // Stage 2b: a generic `-> T` callee instantiated at `T = &U`
        // (unwrap()/or() on Optional[&U], `identity[&U]`) returns the REF
        // by value — the mono instance's ret IS `MirTy::Ref` while
        // ret_borrow stays false (derived from the DECLARED ret). The
        // caller registers the result exactly like a ret_borrow result:
        // @guaranteed pointee, rooted at the borrowable args (extraction
        // roots at the aggregate's root). Derivable here from the declared
        // return + instantiated type args — no expr context needed.
        let ret_ref_mutating = ret_ref_mutating.or_else(|| {
            let Callee::Direct {
                func, type_args, ..
            } = &callee
            else {
                return None;
            };
            let kestrel_hir::ty::HirTy::Param(p, _) =
                self.ctx
                    .query
                    .query(kestrel_hir_lower::LowerCallableReturnType {
                        entity: *func,
                        root: self.ctx.root,
                    })
            else {
                return None;
            };
            // `type_args` is [enclosing type/extension params] ++ [own
            // params] (prepend_receiver_type_args) — search both lists.
            let own: Vec<kestrel_hecs::Entity> = self
                .ctx
                .world
                .get::<kestrel_ast_builder::TypeParams>(*func)
                .map(|tp| tp.0.clone())
                .unwrap_or_default();
            let parent: Vec<kestrel_hecs::Entity> = self
                .ctx
                .world
                .parent_of(*func)
                .and_then(|par| {
                    self.ctx
                        .world
                        .get::<kestrel_ast_builder::TypeParams>(par)
                        .map(|tp| tp.0.clone())
                })
                .unwrap_or_default();
            let idx = parent
                .iter()
                .position(|&e| e == p)
                .or_else(|| own.iter().position(|&e| e == p).map(|i| parent.len() + i))?;
            match self.ctx.module.ty_arena.get(*type_args.get(idx)?) {
                MirTy::Ref { mutating, .. } => Some(*mutating),
                _ => None,
            }
        });
        // PointerDerived originates at the `ptr_ref`/`ptr_mut_ref` intrinsics:
        // a callee that is a thin intrinsic wrapper (Pointer.value /
        // .mutatingValue) returns a view inheriting the raw pointer's
        // contract, not its receiver temp's lifetime — re-rooting it at the
        // receiver would make `Array.at` a false E494.
        let ret_pointer_derived = ret_ref_mutating.is_some()
            && match &callee {
                Callee::Direct { func, .. } => {
                    self.ctx
                        .query
                        .query(kestrel_type_infer::RetRefPointerDerived {
                            entity: *func,
                            root: self.ctx.root,
                        })
                },
                _ => false,
            };
        let result = result_ty.map(|ty| {
            if let Some(mutating) = ret_ref_mutating {
                // Register the returned ref @guaranteed against the borrow it
                // travels from: the receiver / unique borrow-convention arg
                // (the E493 decl rule makes it unique; for methods that is
                // args[0]). With no borrowable arg the callee's root must be
                // Static/PointerDerived — inherit the pointer's contract.
                let source = args
                    .iter()
                    .find(|a| self.body.value(a.value).ownership == Ownership::Guaranteed)
                    .map(|a| a.value);
                match source {
                    Some(src) => {
                        let v = self.alloc_guaranteed(ty, src);
                        if ret_pointer_derived {
                            self.stamp_root(
                                v,
                                RootProvenance::PointerDerived { mutable: mutating },
                            );
                        }
                        v
                    },
                    None => self.body.alloc_value(
                        ValueDef {
                            ty,
                            ownership: Ownership::Guaranteed,
                            borrow_source: None,
                            root: RootProvenance::PointerDerived { mutable: mutating },
                            span: None,
                        }
                        .with_span(self.current_span.clone()),
                    ),
                }
            } else {
                let ownership = self.ownership_for(ty);
                let v = self.alloc_value(ty, ownership);
                // Stage 2b: an owned result that CARRIES refs (a ref-bearing
                // aggregate, e.g. `-> Optional[&T]`) roots at the join of
                // the borrowable args — the callee can only have rooted its
                // refs at its params (mirror of the ret_borrow source rule).
                // No candidate args ⇒ the callee used statics/pointers —
                // inherit the unverified pointer contract.
                if self.ctx.module.escape_carry(ty).any() {
                    let convs = self.current_param_convs();
                    let mut joined: Option<RootProvenance> = None;
                    let arg_tys: Vec<TyId> =
                        args.iter().map(|a| self.body.value(a.value).ty).collect();
                    let sources = kestrel_semantics::ref_source_mask(
                        &mut crate::ref_sources::MirRefSources(&mut self.ctx.module),
                        &ty,
                        &arg_tys,
                    );
                    for (i, a) in args.iter().enumerate() {
                        let (a_root, a_guaranteed, a_ty) = {
                            let d = self.body.value(a.value);
                            (d.root, d.ownership == Ownership::Guaranteed, d.ty)
                        };
                        let candidate = a_guaranteed
                            || (a.convention == ParamConvention::Consuming
                                && self.ctx.module.escape_carry(a_ty).any());
                        // Skip args that can't hold what the result points
                        // at: `xs.slice(0)` doesn't borrow the `0` temporary.
                        if candidate && sources[i] {
                            joined = Some(match joined {
                                None => a_root,
                                Some(j) => j.join(a_root, &convs),
                            });
                        }
                    }
                    let root = joined.unwrap_or(RootProvenance::PointerDerived { mutable: false });
                    self.stamp_root(v, root);
                }
                v
            }
        });
        let mut borrows: Vec<ValueId> = args
            .iter()
            .filter(|a| self.body.value(a.value).ownership == Ownership::Guaranteed)
            .map(|a| a.value)
            .collect();
        if let Some(cv) = callee.value()
            && self.body.value(cv).ownership == Ownership::Guaranteed
        {
            borrows.push(cv);
        }
        let consuming: Vec<ValueId> = args
            .iter()
            .filter(|a| a.convention == ParamConvention::Consuming)
            .map(|a| a.value)
            .collect();
        self.taint_mutating_destinations(&args);
        self.push_inst(InstKind::Call {
            result,
            callee,
            args,
        });
        for v in consuming {
            self.consume(v);
        }
        if ret_ref_mutating.is_none() {
            for &borrow_val in &borrows {
                self.end_arg_borrow(borrow_val);
            }
        }
        // else: the arg borrows stay open — every potential root must
        // outlive the returned ref (cheap under may-alias). They are
        // recorded in `ref_arg_borrows` below and end with the ref
        // (`end_ref`); scope exit / the next terminator is the fallback.
        self.drain_deferred_borrows();
        if let (Some(ty), Some(r)) = (result_ty, result) {
            if matches!(self.ctx.module.ty_arena.get(ty), MirTy::Never) {
                self.destroy_scopes_to_depth(0, &[]);
                self.set_terminator(TerminatorKind::Panic("noreturn".to_string()));
                return Some(r);
            }
            if ret_ref_mutating.is_some() {
                self.track_borrow(r);
                self.ref_results.insert(r);
                self.note_lent_ref(&borrows, r);
                self.ref_arg_borrows.insert(r, borrows);
            } else {
                self.track_owned(r);
            }
        }
        result
    }

    /// End the borrow a call argument was lent through, once the call is done.
    pub(super) fn end_arg_borrow(&mut self, borrow_val: ValueId) {
        let src = self.body.value(borrow_val).borrow_source;
        // An unnamed ref passed straight through (`xs(0).append(v)`'s
        // receiver) dies with this call: end it through `end_ref` so
        // the borrows it holds on its sources (`xs`, the index) end
        // too. A plain end_borrow left `xs` mut-borrowed to scope exit,
        // so a later closure capture of `xs` read under it (OSSA ICE).
        if self.ref_results.contains(&borrow_val)
            && !self.ref_binding_vals.contains_key(&borrow_val)
        {
            self.end_ref(borrow_val);
            return;
        }
        self.emit_end_borrow(borrow_val);
        // A sub-borrow of a ref (receiver/arg prep) was that ref's
        // single use — refs aren't nameable, so once the dependent
        // borrow ends the ref is dead. End it here so it never
        // reaches a later terminator (a stale ref at a Branch would
        // be an E497 false positive). Named bindings ARE nameable —
        // their borrow outlives any one call.
        if let Some(src) = src
            && self.ref_results.contains(&src)
        {
            self.end_ref_if_single_use(src);
        }
    }

    pub fn emit_call_returning(
        &mut self,
        callee: Callee,
        args: Vec<CallArg>,
        result_ty: TyId,
    ) -> ValueId {
        self.emit_call_inner(callee, args, Some(result_ty), None)
            .unwrap()
    }

    /// `emit_call_returning` for the call lowered from HIR expr `expr_id`:
    /// takes the return convention inference recorded for it.
    pub fn emit_call_for_expr(
        &mut self,
        expr_id: HirExprId,
        callee: Callee,
        args: Vec<CallArg>,
        result_ty: TyId,
    ) -> ValueId {
        let hint = self
            .typed
            .as_ref()
            .and_then(|t| t.ref_return_calls.get(&expr_id).copied());
        self.emit_call_inner(callee, args, Some(result_ty), hint)
            .unwrap()
    }

    pub fn emit_call_void(&mut self, callee: Callee, args: Vec<CallArg>) {
        self.emit_call_inner(callee, args, None, None);
    }

    // ================================================================
    // Emit terminators
    // ================================================================

    pub fn set_terminator(&mut self, kind: TerminatorKind) {
        // A block ends once. Code lowered at an exit (a call to a `-> !`
        // function) can end it first; the later terminator is dead, and
        // writing it would silently replace the real one.
        if self.is_terminated() {
            kestrel_debug::ktrace!(
                "mir-terminated",
                "skip {:?}: block already terminated",
                kind
            );
            return;
        }
        self.drain_deferred_borrows();
        // Values this terminator forwards as block args. A NAMED binding
        // borrow among them is THREADED (references "1.75"): verify Check 4
        // accepts forwarded @guaranteed block args, the scope entry survives,
        // and the entered block rebinds it to the matching @guaranteed param
        // (rebind_scope_values). All control-flow constructs forward the
        // live-tracked set — and bindings joined it via all_live_tracked —
        // so this is the normal path; the E497 below is the fallback for
        // any jump emitted outside the tracker pattern.
        let forwarded: std::collections::HashSet<ValueId> = match &kind {
            TerminatorKind::Jump { args, .. } => args.iter().copied().collect(),
            TerminatorKind::Branch {
                then_args,
                else_args,
                ..
            } => then_args.iter().chain(else_args.iter()).copied().collect(),
            TerminatorKind::Switch { cases, .. } => {
                cases.iter().flat_map(|c| c.args.iter()).copied().collect()
            },
            _ => Default::default(),
        };
        // Threading is keyed by the binding's LOCAL, not the ValueId: arms
        // are lowered sequentially but their exit jumps are emitted later
        // under whatever scope state lowering currently holds, so the scope
        // entry may name a SIBLING arm's param for the same binding. The
        // forwarded arg always names the exiting path's own value; a scope
        // borrow for the same local is the same logical binding.
        let threaded_locals: std::collections::HashSet<HirLocalId> = forwarded
            .iter()
            .filter_map(|v| self.ref_binding_vals.get(v).copied())
            .collect();
        let is_threaded = |vals: &HashMap<ValueId, HirLocalId>, v: &ValueId| {
            vals.get(v).is_some_and(|l| threaded_locals.contains(l))
        };
        // End all scope-tracked borrows EXCEPT threaded bindings before the
        // terminator — single-use borrows can't cross block boundaries.
        let all_borrows: Vec<ValueId> = self
            .scope_stack
            .iter()
            .flat_map(|s| s.entries.iter())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v) if !is_threaded(&self.ref_binding_vals, v) => Some(*v),
                _ => None,
            })
            .collect();
        let binding_vals = &self.ref_binding_vals;
        for scope in &mut self.scope_stack {
            scope.entries.retain(|e| match e {
                ScopeEntry::Borrow(v) => is_threaded(binding_vals, v),
                _ => true,
            });
        }
        // ret_borrow carve-out: the one returned borrow IS the function's
        // result — it outlives the body (belt-and-suspenders with
        // prepare_return_value's untrack; covers Returns routed elsewhere).
        let returned = match &kind {
            TerminatorKind::Return(v) if self.ret_borrow => Some(*v),
            _ => None,
        };
        let ends_block_inside_fn = !matches!(
            kind,
            TerminatorKind::Return(_) | TerminatorKind::Panic(_) | TerminatorKind::Unreachable
        );
        for v in all_borrows {
            if Some(v) == returned {
                continue;
            }
            // A ret_borrow call result crossing a Jump/Branch/Switch would
            // dangle past the merge — single-use refs stay intra-block
            // (E497). Still EndBorrow for IR sanity; the error aborts
            // compilation. A NAMED binding only lands here on a jump that
            // did NOT forward it (a non-tracker-pattern edge): silent end
            // when fully used, the binding E497 otherwise.
            if ends_block_inside_fn {
                if let Some(&local) = self.ref_binding_vals.get(&v) {
                    if self.ref_binding_remaining.get(&local).copied().unwrap_or(0) > 0 {
                        kestrel_debug::ktrace!(
                            "xblock",
                            "E497 fallback: v={:?} local={:?} forwarded={:?} kind={:?}",
                            v,
                            local,
                            forwarded,
                            kind
                        );
                        self.emit_binding_across_merge_error(v, local);
                    }
                } else if self.ref_results.contains(&v) {
                    kestrel_debug::ktrace!(
                        "xblock",
                        "E497 expression ref: v={v:?} def={:?} kind={kind:?}",
                        self.body.value(v)
                    );
                    self.emit_ref_across_merge_error(v);
                }
            }
            self.push_inst(InstKind::EndBorrow { operand: v });
        }
        let term = Terminator {
            kind,
            span: self.current_span.clone(),
        };
        if let Some(block_id) = self.current_block {
            self.body.block_mut(block_id).terminator = term;
        }
    }

    /// E497: a reference (ret_borrow call result) used as a place across a
    /// control-flow merge. Deliberate v1 limitation — suggest hoisting.
    fn emit_ref_across_merge_error(&mut self, v: ValueId) {
        let span = self
            .body
            .value(v)
            .span
            .clone()
            .or_else(|| self.current_span.clone())
            .unwrap_or_else(|| Span::synthetic(0));
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E497")
                .with_message(
                    "a reference cannot stay live across a control-flow merge in this version",
                )
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message("this reference would cross an `if`/`match`/loop boundary"),
                ])
                .with_notes(vec![
                    "bind the value first (`let x = ...;`) or hoist the branching expression \
                     into its own binding"
                        .into(),
                ]),
        );
    }

    pub fn emit_ret(&mut self, value: ValueId) {
        self.set_terminator(TerminatorKind::Return(value));
    }

    pub fn emit_jump(&mut self, target: BlockId, args: Vec<ValueId>) {
        self.set_terminator(TerminatorKind::Jump { target, args });
    }

    pub fn emit_branch(
        &mut self,
        cond: ValueId,
        then_block: BlockId,
        then_args: Vec<ValueId>,
        else_block: BlockId,
        else_args: Vec<ValueId>,
    ) {
        self.set_terminator(TerminatorKind::Branch {
            condition: cond,
            then_block,
            then_args,
            else_block,
            else_args,
        });
    }

    pub fn emit_switch(&mut self, discriminant: ValueId, cases: Vec<SwitchArm>) {
        self.set_terminator(TerminatorKind::Switch {
            discriminant,
            cases,
        });
    }

    pub fn emit_panic(&mut self, msg: &str) {
        // Drop all in-scope owned values before the diverging `Panic`
        // terminator so OSSA verification passes — owned intermediates (e.g.
        // a `fatalError` message's formatting temps, or a match scrutinee in
        // a non-exhaustive fallback) would otherwise be "live at block exit
        // but never consumed". Mirrors the Never-returning call path
        // (`emit_call_inner`), which already cleans up before `Panic`.
        self.destroy_scopes_to_depth(0, &[]);
        self.set_terminator(TerminatorKind::Panic(msg.to_string()));
    }

    // ================================================================
    // Var-local address access — the address walk lives in `place.rs`
    // (`field_addr_chain` / `write_place_addr`), the place resolver.
    // ================================================================

    /// Inside a closure body: if `expr_id` is a captured *projected* place
    /// (e.g. `self.cap`), return how it is presented (snapshot value, or a
    /// frame address for the view tier). Returns `None` when not in a closure,
    /// when the expr isn't a captured place, or for whole-local captures
    /// (those bind through `local_map`).
    pub(crate) fn captured_place_value(&self, expr_id: HirExprId) -> Option<PlaceCapture> {
        if self.place_capture_map.is_empty() {
            return None;
        }
        let typed = self.typed.as_ref()?;
        let key =
            kestrel_type_infer::captures::place_key_of(&self.ctx.query, typed, &self.hir, expr_id)?;
        self.place_capture_map.get(&key).copied()
    }

    /// The pointee type behind a `PlaceCapture::Addr` (`Pointer[T]` → `T`).
    pub(crate) fn place_capture_pointee(&self, addr: ValueId) -> TyId {
        match self.ctx.module.ty_arena.get(self.body.value(addr).ty) {
            MirTy::Pointer(inner) => *inner,
            _ => self.body.value(addr).ty,
        }
    }

    /// Read a captured projected place in VALUE position. A view capture loads
    /// through the env pointer AT THIS USE (never a per-call prologue
    /// snapshot); a snapshot capture reuses the env value.
    pub(crate) fn lower_captured_place_read(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        match self.captured_place_value(expr_id)? {
            PlaceCapture::Value(v) => Some(self.emit_value_use(v)),
            PlaceCapture::Addr(addr) => {
                let ty = self.place_capture_pointee(addr);
                Some(self.emit_copy_addr(addr, ty))
            },
        }
    }

    /// Lower a ret_borrow function's return expression as a PLACE: the
    /// resolver keeps the provenance root for the escape check — value-mode
    /// lowering's Copyable-field snapshot would re-root at a fresh Local and
    /// turn every `&self.field` return into E494. `FieldViews::Allow` makes
    /// resolution total for stored-field shapes (borrowing receivers project
    /// @guaranteed views); everything else falls back to the ordinary paths.
    /// Used ONLY at ret_borrow return sites.
    pub fn lower_expr_for_ref_return(&mut self, expr_id: HirExprId) -> ValueId {
        if let Some(place) =
            self.lower_place(expr_id, place::FieldViews::Allow, place::Access::Read)
        {
            return match place.repr {
                place::PlaceRepr::Addr(addr) => self.emit_begin_borrow_addr(addr, place.pointee),
                place::PlaceRepr::View(v) => v,
            };
        }
        self.lower_expr_for_borrow(expr_id)
    }

    pub fn lower_expr_for_borrow(&mut self, expr_id: HirExprId) -> ValueId {
        if self.has_value_conversion(expr_id) {
            return self.lower_expr(expr_id);
        }
        // Local/captured places resolve through the place resolver: var
        // locals borrow their address in place (value-mode would
        // `emit_copy_addr` — an illegal copy for a non-Copyable var); owned
        // SSA locals come back RAW (callers own the borrow decision —
        // borrowing here stranded Iterator.fold's receiver on a temp).
        // Field exprs deliberately fall to lower_expr: value-context reads
        // keep the Copyable-field snapshot and its clone counts.
        if !matches!(self.hir.exprs[expr_id], HirExpr::Field { .. })
            && let Some(place) =
                self.lower_place(expr_id, place::FieldViews::Forbid, place::Access::Read)
        {
            return match place.repr {
                place::PlaceRepr::Addr(addr) => self.emit_begin_borrow_addr(addr, place.pointee),
                place::PlaceRepr::View(v) => v,
            };
        }
        self.lower_expr(expr_id)
    }

    /// Lower an expression for a consuming context — moves ownership
    /// instead of copying. For SSA locals, returns the value directly
    /// and consumes it from scope (no bitwise copy_value). Var locals
    /// and complex expressions fall back to lower_expr.
    pub fn lower_expr_for_consuming(&mut self, expr_id: HirExprId) -> ValueId {
        if self.has_value_conversion(expr_id) {
            return self.lower_expr(expr_id);
        }
        let expr = self.hir.exprs[expr_id].clone();
        match &expr {
            HirExpr::Local(hir_local, _) if !self.is_var_local(hir_local) => {
                let val = self.map_local(*hir_local);
                self.consume(val);
                val
            },
            _ => self.lower_expr(expr_id),
        }
    }

    // ================================================================
    // Value transfer: the OSSA copy/move decision
    // ================================================================

    /// Stage-1.5 decay shape for ALWAYS-DECAY value positions (literal
    /// elements): a tracked ref result is copied out — the position owns a
    /// value, never the place — and the copy is the ref's single use, so
    /// its borrow ends here. Mirrors binding decay in `lower_stmt` and the
    /// arm decay in `capture_arm_exit`. Non-ref values pass through.
    ///
    /// A named binding counts too: its name in a block it was threaded
    /// into (a match arm, an `if` body) is a fresh param registered only in
    /// `ref_binding_vals`, and passing that borrow through wrote it into
    /// the buffer uncopied (`match m { .A(_) => f([m]) }`: OSSA ICE).
    pub fn decay_if_ref(&mut self, value: ValueId) -> ValueId {
        if self.ref_results.contains(&value) || self.ref_binding_vals.contains_key(&value) {
            let owned = self.emit_copy_value(value);
            self.end_ref_if_single_use(value);
            owned
        } else {
            value
        }
    }

    /// End a ref after a value-use ONLY when it is single-use. Stage-1
    /// expression refs are unnameable — their copy-out is their one use,
    /// so the borrow ends with it. A NAMED binding's value is multi-use:
    /// the borrow stays live until lexical scope exit / the next
    /// terminator. Every "the ref's single use — end it" site funnels here.
    pub fn end_ref_if_single_use(&mut self, v: ValueId) {
        if !self.ref_binding_vals.contains_key(&v) {
            self.end_ref(v);
        }
    }

    /// Every borrow currently scope-tracked, outermost scope first.
    fn tracked_borrows(&self) -> Vec<ValueId> {
        self.scope_stack
            .iter()
            .flat_map(|s| s.entries.iter())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(b) => Some(*b),
                _ => None,
            })
            .collect()
    }

    pub(crate) fn is_borrow_tracked(&self, v: ValueId) -> bool {
        self.scope_stack.iter().any(|s| {
            s.entries
                .iter()
                .any(|e| matches!(e, ScopeEntry::Borrow(b) if *b == v))
        })
    }

    /// End ref `v` and then the arg borrows its call kept open for it
    /// (`ref_arg_borrows`), newest first. An arg borrow is skipped when it
    /// is no longer scope-tracked (already ended, or a param / outer value
    /// the call borrowed directly), when it is a named ref binding (its own
    /// lifetime rules), or when another live borrow still derives from it.
    /// A kept arg that is itself a ref ends through this same path, so a
    /// chain (`xs(0)(1)`) unwinds fully.
    pub(crate) fn end_ref(&mut self, v: ValueId) {
        self.emit_end_borrow(v);
        let Some(args) = self.ref_arg_borrows.remove(&v) else {
            return;
        };
        for a in args.into_iter().rev() {
            let live = self.tracked_borrows();
            if !live.contains(&a)
                || self.ref_binding_vals.contains_key(&a)
                || live
                    .iter()
                    .any(|&b| b != a && self.borrow_derives_from(b, a))
            {
                continue;
            }
            if self.ref_results.contains(&a) {
                self.end_ref(a);
                continue;
            }
            self.emit_end_borrow(a);
            // A sub-borrow of an unnamed ref (`xs(i).toOwned()` peeling
            // through `xs(i)`'s `Indirection`) was that ref's single use:
            // end it too, as `emit_call_inner` does for a plain call, or it
            // reaches the next terminator as a false E497.
            if let Some(src) = self.body.value(a).borrow_source
                && self.ref_results.contains(&src)
                && self.is_borrow_tracked(src)
            {
                self.end_ref_if_single_use(src);
            }
        }
    }

    /// End a single-use ref and the borrows it was lent from. A ref result
    /// keeps its source borrow (an existential box's `value` place
    /// receiver, say) open until scope exit, so a later read of the same
    /// place in the same block (`a and box.method()` capturing `box`) would
    /// hit an active borrow. Stops at a named ref binding, which outlives
    /// any one use, and at anything not an open scope borrow.
    pub fn end_ref_and_sources(&mut self, v: ValueId) {
        let mut current = Some(v);
        while let Some(value) = current {
            if self.ref_binding_vals.contains_key(&value) || !self.is_open_scope_borrow(value) {
                return;
            }
            current = self.body.value(value).borrow_source;
            self.emit_end_borrow(value);
        }
    }

    /// True if `value` is a borrow the scope machinery still has to end.
    fn is_open_scope_borrow(&self, value: ValueId) -> bool {
        self.scope_stack.iter().any(|scope| {
            scope
                .entries
                .iter()
                .any(|e| matches!(e, ScopeEntry::Borrow(v) if *v == value))
        })
    }

    /// End every named ref binding declared in the current block whose last
    /// mention in the source is behind us (`stmt_end` is the end of the
    /// statement just lowered): a reference that is never used again no
    /// longer holds its referent, so a later move or `deinit` of the
    /// referent is fine (`let r = &x; take(x)` with `r` unused or already
    /// read). Source order is execution order within one block — a loop
    /// that uses `r` is a single statement of this block — and `r` cannot
    /// be mentioned outside the block that declares it.
    ///
    /// Kept alive while another live borrow derives from it (`let q =
    /// &r.f`), or when a closure captures it (the closure may run later).
    pub fn end_dead_ref_bindings(&mut self, stmt_end: &Span) {
        if self.is_terminated() {
            return;
        }
        let Some(frame) = self.scope_stack.last() else {
            return;
        };
        let here: Vec<ValueId> = frame
            .entries
            .iter()
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v) => Some(*v),
                _ => None,
            })
            .collect();
        let live_borrows: Vec<ValueId> = self
            .scope_stack
            .iter()
            .flat_map(|f| f.entries.iter())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v) => Some(*v),
                _ => None,
            })
            .collect();
        for v in here {
            let Some(&local) = self.ref_binding_vals.get(&v) else {
                continue;
            };
            if !self.mentions_end_by(local, stmt_end)
                || self.captured_by_closure(local)
                || live_borrows
                    .iter()
                    .any(|&b| b != v && self.borrow_derives_from(b, v))
            {
                continue;
            }
            self.ref_binding_vals.remove(&v);
            self.ref_results.remove(&v);
            self.ref_binding_remaining.remove(&local);
            self.end_ref(v);
        }
    }

    /// Every mention of `local` ends by `end` (same file).
    fn mentions_end_by(&self, local: HirLocalId, end: &Span) -> bool {
        self.hir.exprs.iter().all(|(_, e)| match e {
            HirExpr::Local(l, span) if *l == local => {
                span.file_id == end.file_id && span.end <= end.end
            },
            _ => true,
        })
    }

    /// Some closure in this body captures `local`.
    fn captured_by_closure(&self, local: HirLocalId) -> bool {
        self.hir.exprs.iter().any(|(id, e)| {
            matches!(e, HirExpr::Closure { .. })
                && self.captures.get(id).iter().any(|cp| cp.key.root == local)
        })
    }

    /// Whether `b`'s borrow-source chain passes through `root`.
    fn borrow_derives_from(&self, b: ValueId, root: ValueId) -> bool {
        let mut cur = b;
        for _ in 0..64 {
            match self.body.value(cur).borrow_source {
                Some(src) if src == root => return true,
                Some(src) if src != cur => cur = src,
                _ => return false,
            }
        }
        false
    }

    /// Count a read of a ref-binding local (once per HIR expr — desugar
    /// re-lowering must not double-decrement). Drives the terminator
    /// policy: remaining > 0 at an inside-fn terminator = E497.
    pub fn note_binding_read(&mut self, local: HirLocalId, expr_id: HirExprId) {
        if let Some(remaining) = self.ref_binding_remaining.get_mut(&local)
            && self.ref_binding_reads.insert(expr_id)
        {
            *remaining = remaining.saturating_sub(1);
        }
    }

    /// Lower a `let r = &expr;` initializer to the binding's @guaranteed
    /// value (stage 1.5 item 2). `&expr` is "evaluate `expr` as a place and
    /// borrow it" — exactly a borrow-convention argument, so the whole
    /// place matrix is delegated to `prepare_call_arg_for_expr`:
    /// var slots → `BeginBorrowAddr`/`BeginMutBorrowAddr` (writes through
    /// the var stay visible — may-alias), accessor-backed members → the
    /// `mutating ref` child (MutBorrow), SSA locals / @guaranteed values →
    /// in-place borrow (no spurious clone), ref-returning calls →
    /// pass-through. Rvalue borrows are rejected by analyze (E499) but
    /// lower soundly (scope exit ends the borrow before the temp dies).
    ///
    /// A `&mutating` of a get/set-only member falls to the WRITEBACK path,
    /// whose statement-boundary write-back would strand later stores —
    /// analyze rejects that shape (no `mutating ref` provider).
    pub fn lower_borrow_init(&mut self, inner: HirExprId, mutating: bool) -> ValueId {
        // Reads through `lower_expr_for_borrow` bypass the Local arm's
        // counter — count a binding read (re-borrow `&r`) here.
        if let HirExpr::Local(l, _) = &self.hir.exprs[inner]
            && !self.is_var_local(l)
        {
            let l = *l;
            self.note_binding_read(l, inner);
        }
        let convention = if mutating {
            ParamConvention::MutBorrow
        } else {
            ParamConvention::Borrow
        };
        let v = self.prepare_call_arg_for_expr(inner, convention).value;
        // Re-borrow of an existing NAMED binding: the new binding needs its
        // own lifetime — two locals must never share one borrow value.
        if self.ref_binding_vals.contains_key(&v) {
            return self.emit_begin_borrow(v);
        }
        v
    }

    /// E497, binding wording: a named ref binding still has uses after an
    /// inside-fn terminator — bindings never cross blocks (no @guaranteed
    /// block params in this version).
    /// Is `local` being rebound in the scope that declared it?
    pub(crate) fn in_ref_binding_scope(&self, local: HirLocalId) -> bool {
        self.ref_binding_depth.get(&local) == Some(&self.scope_stack.len())
    }

    /// E497 for rebinding a shared-ref `var` inside a nested scope.
    pub(crate) fn emit_rebind_across_merge_error(&mut self, local: HirLocalId, value: HirExprId) {
        let name = self.hir.locals[local].name.clone();
        let span = expr_span(&self.hir, value);
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E497")
                .with_message(format!(
                    "ref binding '{name}' cannot be rebound inside a branch or loop in this version"
                ))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range())
                        .with_message("the new reference would cross the merge"),
                ])
                .with_notes(vec![
                    "rebind it in the scope that declared it, or bind the branch's \
                     result (`let x = ...;`) instead"
                        .into(),
                ]),
        );
    }

    fn emit_binding_across_merge_error(&mut self, v: ValueId, local: HirLocalId) {
        let name = self.hir.locals[local].name.clone();
        let span = self
            .body
            .value(v)
            .span
            .clone()
            .or_else(|| Some(self.hir.locals[local].span.clone()))
            .unwrap_or_else(|| Span::synthetic(0));
        self.ctx.query.accumulate(
            Diagnostic::error()
                .with_code("E497")
                .with_message(format!(
                    "ref binding '{name}' cannot stay live across a control-flow merge"
                ))
                .with_labels(vec![
                    Label::primary(span.file_id, span.range()).with_message(
                        "this binding is still used after an `if`/`match`/loop boundary",
                    ),
                ])
                .with_notes(vec![
                    "a binding's last use must come before the branch; re-borrow inside \
                     the branch or bind the value (`let x = ...;`) instead"
                        .into(),
                ]),
        );
    }

    /// Transfer a value for use — conservative: always copies @owned.
    /// The copy_optimize pass will eliminate unnecessary copies later.
    /// Transfer a value for use — copies @owned values.
    pub fn emit_value_use(&mut self, value: ValueId) -> ValueId {
        let ownership = self.body.value(value).ownership;
        match ownership {
            Ownership::Owned => self.emit_copy_value(value),
            Ownership::Guaranteed => value,
        }
    }

    /// Prepare a call argument from an HIR expression, respecting var locals.
    /// For MutBorrow on var locals / MutBorrow params, emits BeginMutBorrowAddr
    /// so mutations write through to the original storage.
    pub fn prepare_call_arg_for_expr(
        &mut self,
        expr_id: HirExprId,
        convention: ParamConvention,
    ) -> CallArg {
        // Cross-kind replay and existential conversions are value
        // conversions. Force them through lower_expr before the place-oriented
        // Borrow/MutBorrow/Consuming fast paths can return the source local
        // directly.
        if self.has_value_conversion(expr_id) {
            let value = self.lower_expr(expr_id);
            return self.prepare_call_arg(value, convention);
        }
        if convention == ParamConvention::MutBorrow {
            // Place-resolved: Addr borrows the address (writes go through);
            // a View (SSA owned receiver like a `consuming` func's self,
            // loaded ref-slot field) routes through prepare_call_arg —
            // borrowing the value in place, never lower_expr's copy_value,
            // which would strand the mutation on a throwaway copy (the
            // Iterator.fold/reduce infinite loop).
            if let Some(p) =
                self.lower_place(expr_id, place::FieldViews::Forbid, place::Access::Write)
            {
                return match p.repr {
                    place::PlaceRepr::Addr(addr) => {
                        let borrow = self.emit_begin_mut_borrow_addr(addr, p.pointee);
                        CallArg {
                            value: borrow,
                            convention,
                        }
                    },
                    place::PlaceRepr::View(v) => self.prepare_call_arg(v, convention),
                };
            }
            // Stage 1.5 accessor place: an accessor-backed member in mutable
            // position (`x(i) += v` receiver, `x(i).mutate()`) fabricates its
            // place through the `mutating ref` accessor. The @guaranteed ref
            // result IS the by-reference address (see prepare_call_arg's
            // MutBorrow pass-through); scope machinery ends its borrow at the
            // statement boundary, exactly like the shipped
            // `arr.mutableAt(index: i) += 1` shape. Accessor-backed members
            // are None for lower_place (not plain stored), so the probe
            // order place → accessor → value matches the old
            // var-addr → accessor → value chain.
            if let Some(arg) = self.try_lower_accessor_place_mut(expr_id) {
                return arg;
            }
            // A stored field / tuple element of an accessor element
            // (`arr(0).i.x += v`): mutate it inside the accessor's writeback
            // slot so the setter stores it back.
            if matches!(
                self.hir.exprs[expr_id],
                HirExpr::Field { .. } | HirExpr::TupleIndex { .. }
            ) && let wb_mark = self.pending_writebacks.len()
                && let Some(addr) = self.writeback_place_addr(expr_id)
            {
                let pointee = self.resolve_expr_type(expr_id);
                let borrow = self.mut_borrow_write_addr(addr, pointee, wb_mark);
                return CallArg {
                    value: borrow,
                    convention,
                };
            }
            let val = self.lower_expr(expr_id);
            return self.prepare_call_arg(val, convention);
        }
        if convention == ParamConvention::Borrow {
            // Place-resolved: Addr (var locals / var-rooted field chains)
            // borrows the address; a View (SSA/@guaranteed receiver, closure
            // param, loaded ref-slot field) goes through prepare_call_arg —
            // its sub-borrow semantics protect named-binding multi-use, and
            // it never emits the spurious copy_value lower_expr would (a
            // clone() for Cloneable receivers, corrupting @guaranteed
            // aggregates, e.g. `valuePtr().with { v in v.clone() }`).
            if let Some(p) =
                self.lower_place(expr_id, place::FieldViews::Forbid, place::Access::Read)
            {
                return match p.repr {
                    place::PlaceRepr::Addr(addr) => {
                        let borrow = self.emit_begin_borrow_addr(addr, p.pointee);
                        CallArg {
                            value: borrow,
                            convention,
                        }
                    },
                    place::PlaceRepr::View(v) => self.prepare_call_arg(v, convention),
                };
            }
            let val = self.lower_expr(expr_id);
            return self.prepare_call_arg(val, convention);
        }
        // Single-use SSA local with Consuming convention: move directly,
        // bypassing the emit_value_use copy. Only safe at function top-level
        // scope — loops re-execute the block, and conditional branches need
        // the value alive for the other arm's cleanup/forwarding. The consume
        // is deferred to `emit_call_inner` (see prepare_call_arg) so the value
        // stays tracked across any later control-flow sibling arg.
        if convention == ParamConvention::Consuming && self.scope_stack.len() == 1 {
            let expr = self.hir.exprs[expr_id].clone();
            if let HirExpr::Local(hir_local, _) = &expr
                && !self.is_var_local(hir_local)
                && self.is_single_use(*hir_local)
            {
                let val = self.map_local(*hir_local);
                if self.body.value(val).ownership == Ownership::Owned {
                    return CallArg {
                        value: val,
                        convention,
                    };
                }
            }
        }
        let val = self.lower_expr(expr_id);
        self.prepare_call_arg(val, convention)
    }

    /// Stage 1.5 accessor place (the `mutating ref` half of the provider
    /// rule): when an accessor-backed member expression (`x(i)`, `x.first`)
    /// sits in MUTABLE position — compound-assign receiver, mutating-method
    /// receiver — fabricate its place by calling the member's `mutating ref`
    /// accessor. Receiver and index args are lowered ONCE; the @guaranteed
    /// ref result is passed through as the by-reference MutBorrow argument
    /// (see prepare_call_arg). Returns None when the member has no
    /// `mutating ref` accessor (get/set members keep today's behavior until
    /// the writeback fallback lands).
    fn try_lower_accessor_place_mut(&mut self, expr_id: HirExprId) -> Option<CallArg> {
        let (receiver, index_args, member, is_static) = self.accessor_member_prelude(expr_id)?;
        let pointee_ty = self.resolve_expr_type(expr_id);

        if let Some(accessor) = self.ctx.find_ref_accessor_child(member, true) {
            self.ctx.register_name(accessor);
            let mut call_args: Vec<CallArg> = Vec::new();
            let callee = if is_static {
                let AccessorReceiver::Expr(receiver_expr) = receiver else {
                    return None;
                };
                let self_type = self.type_from_type_ref(receiver_expr);
                self.place_accessor_callee(accessor, self_type, vec![])
            } else {
                let (recv_arg, receiver_ty) = match &receiver {
                    AccessorReceiver::Expr(e) => {
                        self.member_receiver_arg(expr_id, *e, ParamConvention::MutBorrow)
                    },
                    _ => self.accessor_receiver_mut_arg(&receiver)?,
                };
                let ta = self.resolve_type_args(expr_id);
                call_args.push(recv_arg);
                self.place_accessor_callee(accessor, receiver_ty, ta)
            };
            for a in &index_args {
                let v = self.lower_expr(a.value);
                call_args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            let ref_val = self.emit_call_returning(callee, call_args, pointee_ty);
            return Some(CallArg {
                value: ref_val,
                convention: ParamConvention::MutBorrow,
            });
        }

        // get→op→set WRITEBACK fallback: computed accessors can't fabricate
        // addresses, so the element is copied out through `get` into a temp
        // slot, the mutating operation runs on the slot, and the owning call
        // emitter (or the statement-boundary drain) writes the slot back
        // through `set`. The slot-borrow IS the by-reference receiver arg.
        let slot_addr =
            self.fabricate_setter_writeback_slot(expr_id, &receiver, &index_args, member)?;
        let slot_borrow = self.emit_begin_mut_borrow_addr(slot_addr, pointee_ty);
        Some(CallArg {
            value: slot_borrow,
            convention: ParamConvention::MutBorrow,
        })
    }

    /// The setter a write to `member` on `receiver` goes through: its `set`
    /// child, or an observed stored field's `ObserverSetter`. `None` for an
    /// observed field this body writes directly (see
    /// [`Self::writes_observed_storage`]). `receiver` is the written place's
    /// base; `None` (no receiver expression) never bypasses observers.
    pub(crate) fn write_setter(
        &self,
        member: kestrel_hecs::Entity,
        receiver: Option<HirExprId>,
    ) -> Option<kestrel_hecs::Entity> {
        let setter = self.ctx.find_setter_child(member)?;
        let observer = self
            .ctx
            .world
            .get::<kestrel_ast_builder::ObserverSetter>(setter)
            .is_some();
        if observer && receiver.is_some_and(|r| self.writes_observed_storage(setter, member, r)) {
            return None;
        }
        Some(setter)
    }

    /// The setter a get→modify→set writeback of `member` calls back:
    /// [`Self::write_setter`], or a `{ get set }` protocol requirement
    /// itself (witness `"name.set"`). Without the requirement case a
    /// generic `x.n -= 1` modified the getter's temporary and was lost.
    fn writeback_setter(
        &self,
        member: kestrel_hecs::Entity,
        receiver: HirExprId,
    ) -> Option<kestrel_hecs::Entity> {
        self.write_setter(member, Some(receiver))
            .or_else(|| self.ctx.requirement_setter(member))
    }

    /// An owned copy of an observed stored field read off its receiver
    /// place; `None` for any other member (those have a getter to call).
    fn read_observed_storage(
        &mut self,
        recv_place: ValueId,
        receiver_ty: TyId,
        member: kestrel_hecs::Entity,
    ) -> Option<ValueId> {
        if self
            .ctx
            .world
            .get::<kestrel_ast_builder::Callable>(member)
            .is_some()
        {
            return None;
        }
        let name = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Name>(member)?
            .0
            .clone();
        let MirTy::Named { entity, .. } = self.ctx.module.ty_arena.get(receiver_ty) else {
            return None;
        };
        let field_idx = self.ctx.resolve_field_idx(*entity, &name)?;
        let field_ty = *self.struct_field_tys(receiver_ty).get(field_idx.index())?;
        let borrow = self.emit_begin_borrow(recv_place);
        let view = self.emit_struct_extract(borrow, field_idx, field_ty);
        let got = self.emit_copy_value(view);
        self.emit_end_borrow(borrow);
        Some(got)
    }

    /// The writeback slot for stored field `name` of `base` (of struct
    /// `owner`) when it is observed and this body must run its observers:
    /// the field is copied out, mutated in the slot, and written back through
    /// the observer setter when pending writebacks drain. `None` when the
    /// field isn't observed here (write its storage directly).
    pub(crate) fn observed_field_slot(
        &mut self,
        base: HirExprId,
        owner: kestrel_hecs::Entity,
        name: &str,
        field_ty: TyId,
    ) -> Option<ValueId> {
        let field = self.ctx.field_named(owner, name)?;
        let setter = self.write_setter(field, Some(base))?;
        self.ctx
            .world
            .get::<kestrel_ast_builder::ObserverSetter>(setter)?;
        self.fabricate_writeback_slot_typed(
            field_ty,
            Vec::new(),
            &AccessorReceiver::Expr(base),
            &[],
            field,
        )
    }

    /// Does this body store into observed `field` of `receiver` directly,
    /// without running its observers? Only for its own `self`, and only in
    /// the observer setter itself or an initializer of the field's type
    /// (observers never fire during initialization). Any other instance,
    /// even one of the same type, runs them.
    fn writes_observed_storage(
        &self,
        setter: kestrel_hecs::Entity,
        field: kestrel_hecs::Entity,
        receiver: HirExprId,
    ) -> bool {
        use kestrel_ast_builder::NodeKind;
        if !self.is_own_self_place(receiver) {
            return false;
        }
        if self.func_entity == setter {
            return true;
        }
        let world = &self.ctx.world;
        world.get::<NodeKind>(self.func_entity) == Some(&NodeKind::Initializer)
            && self.self_type_entity().is_some()
            && self.self_type_entity() == world.parent_of(field)
    }

    /// Is the place `expr` rooted at this body's own `self` receiver?
    fn is_own_self_place(&self, expr: HirExprId) -> bool {
        let has_receiver = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Callable>(self.func_entity)
            .is_some_and(|c| c.receiver.is_some());
        has_receiver
            && self
                .hir
                .place_root(expr)
                .is_some_and(|root| self.hir.params.first() == Some(&root))
    }

    /// The type this body's `self` is: the declaring type, or an
    /// extension's target.
    fn self_type_entity(&self) -> Option<kestrel_hecs::Entity> {
        use kestrel_ast_builder::NodeKind;
        let owner = self.ctx.world.parent_of(self.func_entity)?;
        if self.ctx.world.get::<NodeKind>(owner) != Some(&NodeKind::Extension) {
            return Some(owner);
        }
        self.ctx
            .query
            .query(kestrel_name_res::ExtensionTargetEntity {
                extension: owner,
                root: self.ctx.root,
            })
    }

    /// Does writing the place `expr_id` pass through an observed stored
    /// field (`o.count`, `o.pos.x` with `pos` observed) whose writes must
    /// run its observers? Such places must not resolve to a raw address for
    /// a write: the accessor writeback (get → mutate → observer setter)
    /// owns them. Reads keep the plain place path.
    pub(crate) fn place_crosses_observer(&self, expr_id: HirExprId) -> bool {
        let (base, is_field) = match &self.hir.exprs[expr_id] {
            HirExpr::Field { base, .. } => (*base, true),
            HirExpr::TupleIndex { base, .. } => (*base, false),
            _ => return false,
        };
        let observed = is_field
            && self
                .typed
                .as_ref()
                .and_then(|t| t.resolutions.get(&expr_id))
                .is_some_and(|&m| {
                    kestrel_type_infer::captures::is_observed_field(&self.ctx.query, m)
                        && self.write_setter(m, Some(base)).is_some()
                });
        observed || self.place_crosses_observer(base)
    }

    /// Copy an accessor-backed member's value out through its read provider
    /// into a fresh stack slot and register the set-back (`pending_writebacks`,
    /// drained by the owning call or the statement boundary). Returns the
    /// slot's ADDRESS so the caller can mutate it in place (a mut-borrow for a
    /// call receiver, or a direct field store for `o.member.field = v`). The
    /// member must have a setter, be non-static, and be Copyable (a
    /// non-Copyable element can't ride the copy-out — E503). `expr_id` is the
    /// accessor member expression; `receiver_expr`/`index_args`/`member` are
    /// its already-resolved prelude (see `accessor_member_prelude`).
    fn fabricate_setter_writeback_slot(
        &mut self,
        expr_id: HirExprId,
        receiver: &AccessorReceiver,
        index_args: &[kestrel_hir::body::HirCallArg],
        member: kestrel_hecs::Entity,
    ) -> Option<ValueId> {
        let pointee_ty = self.resolve_expr_type(expr_id);
        let type_args = self.resolve_type_args(expr_id);
        self.fabricate_writeback_slot_typed(pointee_ty, type_args, receiver, index_args, member)
    }

    /// [`Self::fabricate_setter_writeback_slot`] for a member with no HIR
    /// expression of its own (the stored field under a dotted field
    /// subscript, `o.items(at: 0) = v`): its type and type args are given.
    fn fabricate_writeback_slot_typed(
        &mut self,
        pointee_ty: TyId,
        type_args: Vec<TyId>,
        receiver: &AccessorReceiver,
        index_args: &[kestrel_hir::body::HirCallArg],
        member: kestrel_hecs::Entity,
    ) -> Option<ValueId> {
        let is_static = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Static>(member)
            .is_some();
        let setter = self.writeback_setter(member, receiver.root_expr())?;
        // NotCopyable elements can't ride a copy-out — backstop the analyzer
        // (mirrors emit_move_out_of_borrow_backstop's accumulate pattern).
        if self.is_non_copyable(pointee_ty) {
            let span = self
                .current_span
                .clone()
                .unwrap_or_else(|| kestrel_span::Span::synthetic(0));
            let ty_str = kestrel_mir::display::ty_to_string(pointee_ty, &self.ctx.module);
            self.ctx.query.accumulate(
                kestrel_reporting::Diagnostic::error()
                    .with_code("E503")
                    .with_message(format!(
                        "cannot mutate a non-copyable `{ty_str}` element through get/set \
                         accessors: the writeback copies the element out"
                    ))
                    .with_labels(vec![
                        kestrel_reporting::Label::primary(span.file_id, span.range())
                            .with_message("this mutation needs an in-place element reference"),
                    ])
                    .with_notes(vec![
                        "add a `mutating ref` accessor to mutate elements in place".into(),
                    ]),
            );
            return None;
        }
        self.ctx.register_name(setter);

        // Receiver place evaluated ONCE; the get call below uses a
        // sub-borrow so the place survives the call (emit_call_inner ends
        // arg borrows after non-ret_borrow calls), and the setter consumes
        // the place itself as its MutBorrow receiver at drain time.
        // A static member's receiver is its type (`S` in `S.calc += 1`):
        // there is no place to evaluate.
        let (recv_place, receiver_ty) = match receiver {
            AccessorReceiver::Expr(base) if is_static => (None, self.type_from_type_ref(*base)),
            _ if is_static => return None,
            _ => {
                let (recv_arg, receiver_ty) = self.accessor_receiver_mut_arg(receiver)?;
                // A requirement on an existential is reached on the payload,
                // through the table (the box has no witness of its own).
                let peeled = self.peel_existential_receiver(recv_arg.value, receiver_ty, member);
                let (place, receiver_ty) = peeled.unwrap_or((recv_arg.value, receiver_ty));
                (Some(place), receiver_ty)
            },
        };
        let index_vals: Vec<ValueId> = index_args
            .iter()
            .map(|a| self.lower_expr(a.value))
            .collect();

        // GET: copy the element out. An observed stored field reads its
        // storage directly (it has no getter to call).
        let observed =
            recv_place.and_then(|place| self.read_observed_storage(place, receiver_ty, member));
        let got = match observed {
            Some(got) => got,
            None => self.emit_read_provider_call(
                member,
                recv_place,
                &index_vals,
                receiver_ty,
                &type_args,
                pointee_ty,
            ),
        };

        // Slot: the mutating operation runs on the slot's address.
        let slot_addr = self.emit_uninit(pointee_ty);
        self.emit_store_init(slot_addr, got);
        self.pending_writebacks.push(PendingWriteback {
            setter,
            receiver_ty,
            type_args,
            recv_place,
            index_vals,
            slot_addr,
            elem_ty: pointee_ty,
            lent: None,
            lent_refs: Vec::new(),
        });
        Some(slot_addr)
    }

    /// Call `member`'s READ provider on a sub-borrow of `recv_place` (none
    /// for a static member): the `ref` accessor child when present (a
    /// ref+set cross-mix leaves the parent bodyless; the caller copies out
    /// of the @guaranteed ref result), else the getter on the member itself.
    fn emit_read_provider_call(
        &mut self,
        member: kestrel_hecs::Entity,
        recv_place: Option<ValueId>,
        index_vals: &[ValueId],
        receiver_ty: TyId,
        type_args: &[TyId],
        result_ty: TyId,
    ) -> ValueId {
        let mut args: Vec<CallArg> = Vec::new();
        if let Some(place) = recv_place {
            args.push(CallArg {
                value: self.emit_begin_borrow(place),
                convention: ParamConvention::Borrow,
            });
        }
        for &v in index_vals {
            args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
        }
        if self.is_raw_existential(receiver_ty)
            && let Some(got) = self.emit_dynamic_call(member, receiver_ty, args.clone(), result_ty)
        {
            return got;
        }
        let read_callee = self
            .ctx
            .find_ref_accessor_child(member, false)
            .unwrap_or(member);
        self.ctx.register_name(read_callee);
        let callee = self.place_accessor_callee(read_callee, receiver_ty, type_args.to_vec());
        self.emit_call_returning(callee, args, result_ty)
    }

    /// `o.member.field = v` where `member` is a value-returning computed
    /// property (get/set, no `mutating ref`): get the member into a slot,
    /// store `v` into the slot's `field`, and let the writeback drain call the
    /// setter — a get→modify→set rewrite. Returns `true` when handled. Without
    /// this the stored-field assign fell back to mutating a getter temp that
    /// was then dropped, silently losing the write (#139).
    pub(crate) fn try_lower_field_assign_through_setter(
        &mut self,
        base: HirExprId,
        base_ty: TyId,
        field_idx: FieldIdx,
        rhs: ValueId,
    ) -> bool {
        let Some((receiver, index_args, member, _)) = self.accessor_member_prelude(base) else {
            return false;
        };
        let Some(slot_addr) =
            self.fabricate_setter_writeback_slot(base, &receiver, &index_args, member)
        else {
            return false;
        };
        // Store the new field value directly into the slot (no intermediate
        // borrow → no conflict with the drain's `take` of the same slot). The
        // slot field already holds the gotten value, so store_assign drops it.
        let field_addr = self.emit_field_addr(slot_addr, base_ty, field_idx);
        self.emit_store_assign(field_addr, rhs);
        // The pending writeback drains at the owning statement boundary,
        // calling `member`'s setter with the mutated slot.
        true
    }

    /// THE address a write into place `expr_id` stores through: the plain
    /// var-rooted chain when nothing on it needs a setter, else a writeback.
    /// A computed accessor (`arr(0)`, `o.proxy`) or an observed stored field
    /// (`o.pos` with observers) on the chain is gotten into a writeback slot
    /// (its setter runs when pending writebacks drain), and the stored
    /// projections below it are field addresses into that slot. `None` when
    /// the place is neither (an rvalue, a let-bound value, ...).
    pub(crate) fn write_place_addr(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        if let Some(addr) = self.field_addr_chain(expr_id, place::Access::Write) {
            return Some(addr);
        }
        self.writeback_place_addr(expr_id)
    }

    /// [`Self::write_place_addr`] for a place with no plain address: the
    /// writeback half. Without it a nested store mutated a temporary copy
    /// and was lost, or skipped an observed field's observers.
    pub(crate) fn writeback_place_addr(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        // A `mutating ref` accessor lends the place itself: write through it.
        // Without this a nested store (`w.value.x = 5`, `w.value.x += 1`)
        // fell back to the READ provider and wrote through its shared `&T`,
        // skipping the write accessor's work (a copy-on-write fork).
        if let Some(addr) = self.mutating_ref_place_addr(expr_id) {
            return Some(addr);
        }
        if let Some((receiver, index_args, member, _)) = self.accessor_member_prelude(expr_id)
            && self
                .writeback_setter(member, receiver.root_expr())
                .is_some()
        {
            return self.fabricate_setter_writeback_slot(expr_id, &receiver, &index_args, member);
        }
        let (base, idx) = match &self.hir.exprs[expr_id] {
            HirExpr::Field { base, name, .. } => {
                let base = *base;
                let name = name.as_str_or_empty().to_string();
                let base_ty = self.resolve_expr_type(base);
                let entity = match self.ctx.module.ty_arena.get(base_ty) {
                    MirTy::Named { entity, .. } => *entity,
                    _ => return None,
                };
                // An observed stored field: its own writeback slot IS the place.
                let field_ty = self.resolve_expr_type(expr_id);
                if let Some(slot) = self.observed_field_slot(base, entity, &name, field_ty) {
                    return Some(slot);
                }
                (base, self.ctx.resolve_field_idx(entity, &name)?)
            },
            HirExpr::TupleIndex { base, index, .. } => (*base, FieldIdx::new(*index as usize)),
            _ => return None,
        };
        let base_ty = self.resolve_expr_type(base);
        // A ref slot: the place is its pointee. Projecting the slot itself
        // took the stored pointer's bits for the pointee.
        let slot_tys = match self.hir.exprs[expr_id] {
            HirExpr::TupleIndex { .. } => self.tuple_elem_tys(base_ty),
            _ => self.struct_field_tys(base_ty),
        };
        if self.slot_is_ref(&slot_tys, idx.index()) {
            let view = self.lower_expr_for_ref_return(expr_id);
            return Some(self.emit_place_addr_of(view));
        }
        let base_addr = self.write_place_addr(base)?;
        Some(self.emit_field_addr(base_addr, base_ty, idx))
    }

    /// The address of an accessor-backed member (`w.value`, `x(i)`) whose
    /// `mutating ref` accessor lends it: the accessor's `&mutating` result,
    /// as a pointer. `None` for a member without one.
    fn mutating_ref_place_addr(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        let (_, _, member, _) = self.accessor_member_prelude(expr_id)?;
        self.ctx.find_ref_accessor_child(member, true)?;
        let arg = self.try_lower_accessor_place_mut(expr_id)?;
        Some(self.emit_place_addr_of(arg.value))
    }

    /// The address a loaded ref points at.
    fn emit_place_addr_of(&mut self, view: ValueId) -> ValueId {
        let pointee = self.body.value(view).ty;
        let ptr_ty = self.ctx.module.ty_arena.pointer(pointee);
        self.emit_op1(Op::PtrTo(pointee), view, ptr_ty)
    }

    /// Resolve an accessor-backed member expression (`x(i)`, `x.first`,
    /// `o.proxy`) to its prelude: `(receiver_expr, index_args, member,
    /// is_static)`. `None` when the expression isn't a Subscript/Field member
    /// call (so not an accessor place).
    fn accessor_member_prelude(
        &mut self,
        expr_id: HirExprId,
    ) -> Option<(
        AccessorReceiver,
        Vec<kestrel_hir::body::HirCallArg>,
        kestrel_hecs::Entity,
        bool,
    )> {
        let expr = self.hir.exprs[expr_id].clone();
        let (receiver, index_args): (AccessorReceiver, Vec<kestrel_hir::body::HirCallArg>) =
            match &expr {
                HirExpr::Call { callee, args, .. } => {
                    (AccessorReceiver::Expr(*callee), args.clone())
                },
                // Dotted subscript on a stored field (`x.field(i)`) parses as
                // MethodCall; the NodeKind gate below keeps real method calls
                // out, and the subscript's receiver is the FIELD, which has no
                // HirExprId of its own (#129).
                HirExpr::MethodCall {
                    receiver,
                    method,
                    args,
                    ..
                } => {
                    let kestrel_hir::body::HirName::Name(name) = method else {
                        return None;
                    };
                    (
                        AccessorReceiver::FieldOf {
                            base: *receiver,
                            name: name.clone(),
                        },
                        args.clone(),
                    )
                },
                HirExpr::Field { base, .. } => (AccessorReceiver::Expr(*base), Vec::new()),
                _ => return None,
            };
        let member = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id))
            .copied()?;
        if !matches!(
            self.ctx.world.get::<kestrel_ast_builder::NodeKind>(member),
            Some(kestrel_ast_builder::NodeKind::Subscript | kestrel_ast_builder::NodeKind::Field)
        ) {
            return None;
        }
        let is_static = self
            .ctx
            .world
            .get::<kestrel_ast_builder::Static>(member)
            .is_some();
        Some((receiver, index_args, member, is_static))
    }

    /// A dotted subscript on a stored REFERENCE field (`s.base(i)` with
    /// `base: &Array[T]` or `&mutating Array[T]`) addresses the REFERENT:
    /// load the stored address with the ref-slot extract and hand back the
    /// pointee view + pointee type (the receiver type the solver dispatched
    /// on). `None` when the field isn't a reference. One source of truth for
    /// the read (`rewrite_field_subscript`), assign
    /// (`try_lower_method_call_setter`) and in-place (`+=`, mutating call)
    /// paths. The referent's mutability is the analyzers' business
    /// (`util::field_subscript_ref`): a write through a `&mutating` field
    /// needs no mutable base, so this never asks for the base's address.
    pub(crate) fn ref_field_view(
        &mut self,
        base: HirExprId,
        field_idx: kestrel_mir::FieldIdx,
        field_ty: TyId,
    ) -> Option<(ValueId, TyId)> {
        let MirTy::Ref { pointee, .. } = *self.ctx.module.ty_arena.get(field_ty) else {
            return None;
        };
        let base_val = self.lower_expr_for_borrow(base);
        Some((
            self.emit_struct_extract(base_val, field_idx, field_ty),
            pointee,
        ))
    }

    /// Receiver for a subscript applied to a computed property
    /// (`p.value(i)`, `p.mutatingValue(i) = v`): call the property's getter
    /// on `receiver` and hand its result to the subscript. The property type
    /// is substituted with the receiver's type args (the declared `&T` names
    /// the owner's own params). A reference-typed property (`var value: &T`)
    /// lends its pointee in place, so the subscript dispatches on — and
    /// writes through to — the referent, never a temporary copy.
    pub(crate) fn computed_prefix_receiver(
        &mut self,
        receiver: CallArg,
        receiver_ty: TyId,
        prop: Entity,
        convention: ParamConvention,
    ) -> (CallArg, TyId) {
        let prop_ty = self.computed_prop_ty(prop, receiver_ty);
        // A place property (`var item: T { ref … mutating ref … }`) lends
        // through its accessor child: the `mutating ref` for a mutable use,
        // else the `ref`. The caller prepares `receiver` with that
        // accessor's receiver convention.
        let mutating = convention == ParamConvention::MutBorrow;
        if let Some(accessor) = self.ctx.find_ref_accessor_child(prop, mutating) {
            self.ctx.register_name(accessor);
            let callee = self.place_accessor_callee(accessor, receiver_ty, vec![]);
            let value = self.emit_call_returning(callee, vec![receiver], prop_ty);
            return (CallArg { value, convention }, prop_ty);
        }
        self.ctx.register_name(prop);
        // Same callee rule as a plain `x.prop` read: a getter declared in a
        // protocol extension dispatches through the witness with the
        // receiver as `Self`, never a direct call with `Self` unbound.
        let callee = self.place_accessor_callee(prop, receiver_ty, vec![]);
        let result = self.emit_call_returning(callee, vec![receiver], prop_ty);
        if let MirTy::Ref { pointee, .. } = *self.ctx.module.ty_arena.get(prop_ty) {
            let arg = CallArg {
                value: result,
                convention,
            };
            return (arg, pointee);
        }
        (self.prepare_call_arg(result, convention), prop_ty)
    }

    /// The accessor child a READ of place member `member` at `expr_id` calls:
    /// the `mutating ref` when type inference typed the read `&mutating T`
    /// (`TypedBody::mutating_lends`), else the `ref`. `None` when the member has neither. Without the mutating case
    /// `func f(mutating xs: [T]) -> &mutating T { xs(0) }` lent the shared
    /// `ref` and wrote through it, skipping Array's copy-on-write.
    pub(crate) fn read_place_provider(&self, member: Entity, expr_id: HirExprId) -> Option<Entity> {
        let mutating = self
            .typed
            .as_ref()
            .is_some_and(|t| t.mutating_lends.contains(&expr_id));
        mutating
            .then(|| self.ctx.find_ref_accessor_child(member, true))
            .flatten()
            .or_else(|| self.ctx.find_ref_accessor_child(member, false))
    }

    /// Computed property `prop`'s type at a receiver of type `receiver_ty`:
    /// its declared type with the receiver's type args (and a protocol
    /// requirement's `Self`) substituted.
    pub(crate) fn computed_prop_ty(&mut self, prop: Entity, receiver_ty: TyId) -> TyId {
        let declared = crate::ty::resolve_type_annotation(self.ctx, prop);
        let prop_ty = self.subst_receiver_args(receiver_ty, declared);
        self.requirement_ty_at(prop, receiver_ty, prop_ty)
    }

    /// A subscript store through a value-returning get/set computed
    /// property (`u.g(0) = 5`, `g: G { get set }`): get `u.g` into a
    /// writeback slot and lend the slot as the subscript's receiver, so the
    /// property's setter writes the mutated value back when the statement
    /// ends. `None` when the property lends a place instead (a `mutating
    /// ref` accessor or a `&mutating` getter) or has no setter.
    pub(crate) fn computed_prefix_writeback_receiver(
        &mut self,
        receiver: HirExprId,
        receiver_ty: TyId,
        prop: Entity,
    ) -> Option<(CallArg, TyId)> {
        if self.ctx.find_ref_accessor_child(prop, true).is_some() {
            return None;
        }
        let prop_ty = self.computed_prop_ty(prop, receiver_ty);
        if matches!(self.ctx.module.ty_arena.get(prop_ty), MirTy::Ref { .. }) {
            return None;
        }
        self.writeback_setter(prop, receiver)?;
        let slot_addr = self.fabricate_writeback_slot_typed(
            prop_ty,
            Vec::new(),
            &AccessorReceiver::Expr(receiver),
            &[],
            prop,
        )?;
        let slot_borrow = self.emit_begin_mut_borrow_addr(slot_addr, prop_ty);
        let arg = CallArg {
            value: slot_borrow,
            convention: ParamConvention::MutBorrow,
        };
        Some((arg, prop_ty))
    }

    /// A protocol requirement's declared type (`var item: Item`, read as
    /// `Self.Item`) at a generic receiver `H`: `Self` → `H`, then the
    /// function's where-clause equalities (`H.Item = Array[Int64]`) pin it.
    /// Other members' types pass through unchanged.
    fn requirement_ty_at(&mut self, member: Entity, receiver_ty: TyId, ty: TyId) -> TyId {
        let Some(protocol) = self.ctx.world.parent_of(member) else {
            return ty;
        };
        use kestrel_ast_builder::NodeKind;
        if self.ctx.world.get::<NodeKind>(protocol) != Some(&NodeKind::Protocol) {
            return ty;
        }
        let mut subst = kestrel_mir::SubstMap::new();
        subst.type_params.insert(protocol, receiver_ty);
        let ty = kestrel_mir::substitute(&mut self.ctx.module.ty_arena, ty, &subst);
        self.normalize_where_equal(ty)
    }

    /// `ty` rewritten through the current function's where-clause equalities
    /// (`where H.Item = Array[Int64]`): the pinned type when `ty` is one's
    /// subject, else `ty` unchanged.
    pub(crate) fn normalize_where_equal(&self, ty: TyId) -> TyId {
        let Some(wc) = self
            .ctx
            .module
            .functions
            .get(&self.func_entity)
            .and_then(|f| f.where_clause.as_ref())
        else {
            return ty;
        };
        wc.constraints
            .iter()
            .find_map(|c| match c {
                kestrel_mir::item::function::WhereConstraint::Equal { subject, rhs }
                    if *subject == ty =>
                {
                    Some(*rhs)
                },
                _ => None,
            })
            .unwrap_or(ty)
    }

    /// Substitute a member's declared type (written against its owner's type
    /// params) with `receiver_ty`'s concrete type args.
    pub(crate) fn subst_receiver_args(&mut self, receiver_ty: TyId, ty: TyId) -> TyId {
        let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(receiver_ty) else {
            return ty;
        };
        let (entity, type_args) = (*entity, type_args.clone());
        let params = match self.ctx.module.structs.get(&entity) {
            Some(s) => &s.type_params,
            None => match self.ctx.module.enums.get(&entity) {
                Some(e) => &e.type_params,
                None => return ty,
            },
        };
        let mut subst = kestrel_mir::SubstMap::new();
        for (tp, &arg) in params.iter().zip(type_args.iter()) {
            subst.type_params.insert(tp.entity, arg);
        }
        kestrel_mir::substitute(&mut self.ctx.module.ty_arena, ty, &subst)
    }

    /// Mut-borrow receiver arg + receiver type for an accessor prelude.
    /// `FieldOf` fabricates the stored field's address from the base's var
    /// address (mirrors `try_lower_method_call_setter`'s field-addr path);
    /// None when the base has no address or the member isn't a stored field —
    /// callers fall back to prior behavior.
    fn accessor_receiver_mut_arg(&mut self, recv: &AccessorReceiver) -> Option<(CallArg, TyId)> {
        match recv {
            AccessorReceiver::Expr(e) => {
                let ty = self.resolve_expr_type(*e);
                Some((
                    self.prepare_call_arg_for_expr(*e, ParamConvention::MutBorrow),
                    ty,
                ))
            },
            AccessorReceiver::FieldOf { base, name } => {
                let base_ty = self.resolve_expr_type(*base);
                let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(base_ty)
                else {
                    return None;
                };
                let (entity, type_args) = (*entity, type_args.clone());
                let field_idx = self.ctx.resolve_field_idx(entity, name)?;
                let mut field_ty = self
                    .ctx
                    .module
                    .structs
                    .get(&entity)
                    .and_then(|s| s.fields.get(field_idx.index()))
                    .map(|f| f.ty)?;
                // Substitute struct type params → the base's concrete type args.
                if let Some(sdef) = self.ctx.module.structs.get(&entity) {
                    let mut subst = kestrel_mir::SubstMap::new();
                    for (tp, &arg) in sdef.type_params.iter().zip(type_args.iter()) {
                        subst.type_params.insert(tp.entity, arg);
                    }
                    field_ty =
                        kestrel_mir::substitute(&mut self.ctx.module.ty_arena, field_ty, &subst);
                }
                // A stored REF field: the place is the referent, reached
                // through the stored address — not the field's own slot.
                if let Some((view, pointee)) = self.ref_field_view(*base, field_idx, field_ty) {
                    return Some((
                        CallArg {
                            value: view,
                            convention: ParamConvention::MutBorrow,
                        },
                        pointee,
                    ));
                }
                // An observed field is written through its observer setter.
                if let Some(slot) = self.observed_field_slot(*base, entity, name, field_ty) {
                    let borrow = self.lend_writeback_slot(slot, field_ty);
                    return Some((
                        CallArg {
                            value: borrow,
                            convention: ParamConvention::MutBorrow,
                        },
                        field_ty,
                    ));
                }
                // Field addr through the base's var address (not a shallow
                // copy) so the writeback's setter mutates the real storage.
                let wb_mark = self.pending_writebacks.len();
                let Some(recv_addr) = self.write_place_addr(*base) else {
                    // No address, but the base is a place VIEW (a named
                    // `&mutating` binding, a `mutating` param): the field
                    // view of its borrow IS the place. Without this,
                    // `s.xs(1) += 1` fell back to the READ accessor and
                    // wrote into storage another copy shared, skipping the
                    // copy-on-write fork.
                    let place =
                        self.lower_place(*base, place::FieldViews::Forbid, place::Access::Write)?;
                    let place::PlaceRepr::View(v) = place.repr else {
                        return None;
                    };
                    let base_arg = self.prepare_call_arg(v, ParamConvention::MutBorrow);
                    let view = self.emit_struct_extract(base_arg.value, field_idx, field_ty);
                    return Some((
                        CallArg {
                            value: view,
                            convention: ParamConvention::MutBorrow,
                        },
                        field_ty,
                    ));
                };
                let field_addr = self.emit_field_addr(recv_addr, base_ty, field_idx);
                let borrow = self.mut_borrow_write_addr(field_addr, field_ty, wb_mark);
                Some((
                    CallArg {
                        value: borrow,
                        convention: ParamConvention::MutBorrow,
                    },
                    field_ty,
                ))
            },
        }
    }

    /// Drain writebacks pushed at or above `watermark`: take the mutated
    /// element back out of its slot and call the member's setter. Invoked by
    /// the call emitters right after their call (watermark recorded before
    /// their arg prep), plus a drain(0) safety net at statement boundaries.
    pub(crate) fn drain_writebacks(&mut self, watermark: usize) {
        while self.pending_writebacks.len() > watermark {
            let wb = self.pending_writebacks.pop().expect("len checked");
            if let Some(lent) = wb.lent {
                self.end_lent_slot_borrow(lent, &wb.lent_refs);
            }
            let new_val = self.emit_take(wb.slot_addr, wb.elem_ty);
            // A payload view (see `peel_existential_receiver`): set through
            // the table.
            if let Some(view) = wb.recv_place
                && self.is_raw_existential(wb.receiver_ty)
                && self
                    .emit_dynamic_setter_call(wb.setter, wb.receiver_ty, view, new_val)
                    .is_some()
            {
                continue;
            }
            let mut args: Vec<CallArg> = wb
                .recv_place
                .map(|value| CallArg {
                    value,
                    convention: ParamConvention::MutBorrow,
                })
                .into_iter()
                .collect();
            for &v in &wb.index_vals {
                args.push(self.prepare_call_arg(v, ParamConvention::Borrow));
            }
            args.push(self.prepare_call_arg(new_val, setter_value()));
            if let Some(protocol) = self.ctx.is_protocol_method(wb.setter) {
                self.ctx.register_name(protocol);
                let key = self.ctx.witness_setter_key(wb.setter);
                let callee = Callee::Witness {
                    protocol,
                    method: key,
                    self_type: wb.receiver_ty,
                    method_type_args: wb.type_args,
                };
                self.emit_call_void(callee, args);
            } else {
                let ta = self.prepend_receiver_type_args(wb.receiver_ty, wb.type_args);
                let callee = Callee::direct_with_args(wb.setter, ta, None);
                self.emit_call_void(callee, args);
            }
        }
    }

    /// Mut-borrow the newest writeback slot to lend it out as a receiver;
    /// its drain ends the borrow (see [`PendingWriteback::lent`]).
    pub(crate) fn lend_writeback_slot(&mut self, slot: ValueId, ty: TyId) -> ValueId {
        let borrow = self.emit_begin_mut_borrow_addr(slot, ty);
        if let Some(wb) = self.pending_writebacks.last_mut() {
            wb.lent = Some(borrow);
        }
        borrow
    }

    /// If `borrow` mut-borrows a pending writeback's slot (of type
    /// `slot_ty`), end it and lend field `field` of the slot instead, so a
    /// call on a field of the slot's value mutates the slot in place rather
    /// than opening a second writeback of the same place.
    pub(crate) fn relend_lent_field(
        &mut self,
        borrow: ValueId,
        slot_ty: TyId,
        field: FieldIdx,
        field_ty: TyId,
    ) -> Option<ValueId> {
        let i = self.pending_writebacks.iter().position(|wb| {
            wb.lent == Some(borrow) || self.body.value(borrow).borrow_source == Some(wb.slot_addr)
        })?;
        let slot = self.pending_writebacks[i].slot_addr;
        self.emit_end_mut_borrow(borrow);
        let faddr = self.emit_field_addr(slot, slot_ty, field);
        let relent = self.emit_begin_mut_borrow_addr(faddr, field_ty);
        self.pending_writebacks[i].lent = Some(relent);
        Some(relent)
    }

    /// Mut-borrow `addr` (from [`Self::write_place_addr`]) to pass to a call.
    /// When resolving it opened a writeback (pending count grew past
    /// `wb_mark`), `addr` points into the newest slot, so the borrow is lent
    /// from it: the drain ends it before storing the slot back.
    pub(crate) fn mut_borrow_write_addr(
        &mut self,
        addr: ValueId,
        ty: TyId,
        wb_mark: usize,
    ) -> ValueId {
        let borrow = self.emit_begin_mut_borrow_addr(addr, ty);
        if self.pending_writebacks.len() > wb_mark
            && let Some(wb) = self.pending_writebacks.last_mut()
            && wb.lent.is_none()
        {
            wb.lent = Some(borrow);
        }
        borrow
    }

    /// Record ref result `r` against the pending writeback whose lent slot
    /// borrow is among the call's borrowed `args`: the ref points into the
    /// slot, so it must end before the slot is taken back.
    fn note_lent_ref(&mut self, args: &[ValueId], r: ValueId) {
        if let Some(wb) = self
            .pending_writebacks
            .iter_mut()
            .find(|wb| wb.lent.is_some_and(|l| args.contains(&l)))
        {
            wb.lent_refs.push(r);
        }
    }

    /// End a lent slot borrow, and the refs born from it, if the calls that
    /// took it left them open (newest first).
    fn end_lent_slot_borrow(&mut self, lent: ValueId, lent_refs: &[ValueId]) {
        let open: Vec<ValueId> = self
            .scope_stack
            .iter()
            .flat_map(|s| s.entries.iter())
            .filter_map(|e| match e {
                ScopeEntry::Borrow(v) if *v == lent || lent_refs.contains(v) => Some(*v),
                _ => None,
            })
            .collect();
        for v in open.into_iter().rev() {
            if v == lent {
                self.emit_end_mut_borrow(v);
            } else {
                self.emit_end_borrow(v);
            }
        }
    }

    /// Prepare a value for a call argument with a given convention.
    pub fn prepare_call_arg(&mut self, value: ValueId, convention: ParamConvention) -> CallArg {
        match convention {
            ParamConvention::Borrow => {
                let borrow = self.emit_begin_borrow(value);
                CallArg {
                    value: borrow,
                    convention,
                }
            },
            ParamConvention::MutBorrow => {
                // An already-@guaranteed value is itself the by-reference
                // address (e.g. from `ptr_mut_borrow` or `lower_expr_for_borrow`
                // of a mut place). Re-borrowing a scalar address spills it to a
                // stack slot and passes `&slot`, adding a spurious indirection
                // that corrupts the pointee — pass it through directly.
                if self.body.value(value).ownership == Ownership::Guaranteed {
                    return CallArg { value, convention };
                }
                let borrow = self.emit_begin_mut_borrow(value);
                CallArg {
                    value: borrow,
                    convention,
                }
            },
            ParamConvention::Consuming => {
                // Do NOT consume here. The owning `Call` is emitted only after
                // every sibling arg is lowered; if a later arg introduces
                // control flow (`if`/`try`/`match`), this @owned value must
                // stay tracked so it threads through the new blocks. Consuming
                // now would strand it (OSSA: "live at block exit but never
                // consumed"). `emit_call_inner` resolves the (possibly rebound)
                // value and consumes it after pushing the call.
                if self.body.value(value).ownership == Ownership::Owned {
                    CallArg { value, convention }
                } else {
                    let copy = self.emit_copy_value(value);
                    // Copy-out was a ref's single use — end it (stage-1
                    // refs are unnameable, nothing can use it again).
                    // Named bindings stay live for later reads.
                    if self.ref_results.contains(&value) {
                        self.end_ref_if_single_use(value);
                    }
                    CallArg {
                        value: copy,
                        convention,
                    }
                }
            },
        }
    }

    // ================================================================
    // Helpers
    // ================================================================

    pub fn resolve_type_args(&mut self, expr_id: HirExprId) -> Vec<TyId> {
        // Clone the resolved args so the `self.typed` borrow is released before
        // the `self.ctx` / `self.subst_default_arg_ty` mutable borrows below.
        let Some(resolved_args) = self
            .typed
            .as_ref()
            .and_then(|t| t.type_args.get(&expr_id))
            .cloned()
        else {
            return Vec::new();
        };
        // Type-side position: a `&T` type argument (stage 2b) is the type
        // itself, not an expression value — never peel it, or `(Optional, [&T])`
        // collapses into `(Optional, [T])`.
        resolved_args
            .iter()
            .map(|ty| {
                let t = lower_resolved_ty_preserving(self.ctx, ty);
                self.subst_default_arg_ty(t)
            })
            .collect()
    }

    pub fn prepend_receiver_type_args(
        &self,
        receiver_ty: TyId,
        method_args: Vec<TyId>,
    ) -> Vec<TyId> {
        let parent_args = match self.ctx.module.ty_arena.get(receiver_ty) {
            MirTy::Named { type_args, .. } => type_args.clone(),
            // A tuple's elements are the args of its `lang.(,)` entity, the
            // owner of `extend (X, Y)` methods (mirrors type-infer's
            // `structural_view`; `try_lang_primitive` is the reverse).
            MirTy::Tuple(elems) if elems.len() >= 2 => elems.clone(),
            _ => Vec::new(),
        };
        if parent_args.is_empty() {
            return method_args;
        }
        let mut result = parent_args;
        result.extend(method_args);
        result
    }

    pub fn type_from_type_ref(&mut self, expr_id: HirExprId) -> TyId {
        use kestrel_hir::body::HirExpr;
        if let HirExpr::Def(entity, hir_args, _) = self.hir.exprs[expr_id].clone() {
            // Inference records the full args: the written ones, plus the
            // defaulted ones left out (`Array[Int64]` is
            // `Array[Int64, SystemAllocator]`).
            let recorded = self.resolve_type_args(expr_id);
            let failed = |a: &TyId| matches!(self.ctx.module.ty_arena.get(*a), MirTy::Error);
            let args: Vec<TyId> = if recorded.is_empty() || recorded.iter().any(failed) {
                hir_args.iter().map(|a| lower_type(self.ctx, a)).collect()
            } else {
                recorded
            };
            self.ctx.register_name(entity);
            let ty = crate::ty::lower_named_type(self.ctx, entity, args);
            self.subst_default_arg_ty(ty)
        } else {
            self.resolve_expr_type(expr_id)
        }
    }

    /// Lower a block of HIR statements + optional tail expression.
    pub fn lower_hir_block(&mut self, block: &HirBlock) -> ValueId {
        let returns = std::mem::take(&mut self.return_tail);
        for &stmt_id in &block.stmts {
            self.lower_stmt(stmt_id);
            if self.is_terminated() {
                return self.emit_literal(Immediate::unit());
            }
        }
        let Some(tail) = block.tail_expr else {
            return self.emit_literal(Immediate::unit());
        };
        if returns {
            return self.lower_expr_for_return(tail);
        }
        // A tail naming a local this block declared is that local's last use:
        // the slot dies at the block's end. Move it out instead of copying —
        // a copy is a wasted clone, and inside a type's own `clone()` (where
        // CopyValue isn't expanded to a clone call) a bitwise alias that the
        // scope exit then also drops (double free).
        if self.declares_local_movably(block, tail)
            && let Some(v) = self.try_move_var_local(tail)
        {
            return v;
        }
        self.lower_expr(tail)
    }

    /// Lower a block that is its own drop scope (`unsafe { }`): its locals
    /// drop at its `}`, and its value (with anything still live-tracked)
    /// moves to the enclosing frame.
    pub fn lower_scoped_block(&mut self, block: &HirBlock) -> ValueId {
        self.push_scope();
        let value = self.lower_hir_block(block);
        if self.is_terminated() {
            self.pop_scope();
            return value;
        }
        let mut keep = vec![value];
        keep.extend(self.tracker.values());
        self.destroy_scope_except(&keep);
        // A guarded destroy in the exit renames threaded values.
        let value = self.resolve_value(value);
        let survivors = self
            .scope_stack
            .pop()
            .map(|f| f.entries)
            .unwrap_or_default();
        if let Some(top) = self.scope_stack.last_mut() {
            top.entries.extend(
                survivors
                    .into_iter()
                    .filter(|e| matches!(e, ScopeEntry::Owned(_))),
            );
        }
        value
    }

    /// Is `tail` a bare local declared by a `let`/`var` in `block` itself,
    /// with no `deinit` action registered on it (which needs the value at
    /// scope exit)?
    fn declares_local_movably(&self, block: &HirBlock, tail: HirExprId) -> bool {
        let HirExpr::Local(local, _) = self.hir.exprs[tail] else {
            return false;
        };
        let mut declared = false;
        for &stmt_id in &block.stmts {
            match &self.hir.stmts[stmt_id] {
                HirStmt::Let { local: l, .. } if *l == local => declared = true,
                HirStmt::Deinit { local: Some(l), .. } if *l == local => return false,
                _ => {},
            }
        }
        declared
    }
}

/// Synthesize the MIR body of a getter for a stored `static var` that witnesses
/// a protocol `static var { get }` requirement. A stored static var has no
/// accessor function, so witness dispatch (`T.field` through a type param) has
/// nothing to bind (#147). The body is `return <clone of the global>` — mirrors
/// the direct static-read lowering (global_ref + copy_addr, which clones so the
/// global retains ownership). Drives the OSSA emit helpers directly off an empty
/// HIR body. The FunctionDef (entity, name, ret = field type, no params) must
/// already exist in the module.
pub(crate) fn synthesize_static_var_getter(
    ctx: &mut LowerCtx,
    getter_entity: Entity,
    field_entity: Entity,
    field_ty: TyId,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, getter_entity, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    let addr = bctx.emit_global_ref(field_entity, field_ty);
    let result = bctx.emit_copy_addr(addr, field_ty);
    bctx.emit_destroy_value(addr);
    bctx.emit_ret(result);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&getter_entity) {
        f.body = Some(body);
    }
}

/// How every setter receives its new value at the MIR level — derived from
/// the one source of truth, [`kestrel_ast_builder::SETTER_NEW_VALUE_MODE`]
/// (which also shapes a hand-written setter's implicit `newValue` param), so
/// setter call sites, hand-written setters and synthesized witness setters
/// can't disagree (they did: a `Consuming` synthesized setter fed a `Borrow`
/// argument double-freed a String property set through a protocol).
pub(crate) fn setter_value() -> ParamConvention {
    crate::items::function_sig::receiver_convention(&kestrel_ast_builder::SETTER_NEW_VALUE_MODE)
}

/// Synthesize the MIR body of a setter for a stored `static var` witnessing a
/// protocol `static var { set }` requirement (twin of
/// [`synthesize_static_var_getter`]). The body is `global = value` — a
/// `StoreAssign` (drops the old value, stores the consumed param). The
/// FunctionDef must already exist with one [`setter_value`] `value` param at
/// `ValueId(0)` and a unit return type.
pub(crate) fn synthesize_static_var_setter(
    ctx: &mut LowerCtx,
    setter_entity: Entity,
    field_entity: Entity,
    field_ty: TyId,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, setter_entity, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    // The incoming `value` param is ValueId(0) (matches the FunctionDef's
    // param). `param_count` seeds the verifier's defined-on-entry set.
    bctx.body.param_count = 1;
    let value = bctx.body.alloc_value(ValueDef::owned(field_ty));
    let addr = bctx.emit_global_ref(field_entity, field_ty);
    bctx.emit_store_assign(addr, value);
    bctx.emit_destroy_value(addr);
    let unit = bctx.emit_literal(kestrel_mir::Immediate::unit());
    bctx.emit_ret(unit);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&setter_entity) {
        f.body = Some(body);
    }
}

/// Synthesize the MIR body of a getter for a stored INSTANCE var that witnesses
/// a protocol `var { get }` requirement (the instance analogue of
/// [`synthesize_static_var_getter`]). The body is `return <clone of self.field>`
/// — extract the field from the (borrowed) `self` param, then CopyValue to an
/// @owned result. The FunctionDef must already exist with one borrowed `self`
/// param at `ValueId(0)` and the field type as its return type.
pub(crate) fn synthesize_instance_var_getter(
    ctx: &mut LowerCtx,
    getter_entity: Entity,
    self_ty: TyId,
    field_idx: FieldIdx,
    field_ty: TyId,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, getter_entity, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    bctx.body.param_count = 1;
    let self_val = bctx.body.alloc_value(ValueDef {
        ty: self_ty,
        ownership: Ownership::Guaranteed,
        borrow_source: None,
        root: RootProvenance::Param(0),
        span: None,
    });
    let field_view = bctx.emit_struct_extract(self_val, field_idx, field_ty);
    let result = bctx.emit_copy_value(field_view);
    bctx.emit_ret(result);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&getter_entity) {
        f.body = Some(body);
    }
}

/// Synthesize the MIR body of a ref accessor for a stored INSTANCE var
/// witnessing a protocol `var { ref [mutating ref] }` requirement: it lends
/// `self.field` in place, the body a written `ref { self.field }` lowers to
/// (a view of the borrowed `self`; for `mutating ref`, a borrow of the field
/// address of the mutably borrowed `self`). The FunctionDef must already
/// exist with the `self` param at `ValueId(0)` and a `&T` / `&mutating T`
/// return type.
pub(crate) fn synthesize_instance_var_ref(
    ctx: &mut LowerCtx,
    accessor: Entity,
    self_ty: TyId,
    field_idx: FieldIdx,
    field_ty: TyId,
    mutating: bool,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, accessor, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    bctx.body.param_count = 1;
    let self_val = bctx.body.alloc_value(ValueDef {
        ty: self_ty,
        ownership: Ownership::Guaranteed,
        borrow_source: None,
        root: RootProvenance::Param(0),
        span: None,
    });
    let result = if mutating {
        let field_addr = bctx.emit_field_addr(self_val, self_ty, field_idx);
        let borrow = bctx.emit_begin_borrow_addr(field_addr, field_ty);
        bctx.emit_destroy_value(field_addr);
        borrow
    } else {
        bctx.emit_struct_extract(self_val, field_idx, field_ty)
    };
    bctx.emit_ret(result);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&accessor) {
        f.body = Some(body);
    }
}

/// Synthesize the MIR body of a setter for a stored INSTANCE var witnessing a
/// protocol `var { set }` requirement. The body is `self.field = value` — a
/// `StoreAssign` through the field address of the (mutably-borrowed) `self`.
/// The FunctionDef must already exist with a mutating `self` param at
/// `ValueId(0)`, a [`setter_value`] `value` param at `ValueId(1)`, and a unit
/// return type.
pub(crate) fn synthesize_instance_var_setter(
    ctx: &mut LowerCtx,
    setter_entity: Entity,
    self_ty: TyId,
    field_idx: FieldIdx,
    field_ty: TyId,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, setter_entity, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    bctx.body.param_count = 2;
    // self: mutating borrow — an address usable by emit_field_addr (ValueId 0).
    let self_val = bctx.body.alloc_value(ValueDef {
        ty: self_ty,
        ownership: Ownership::Guaranteed,
        borrow_source: None,
        root: RootProvenance::Param(0),
        span: None,
    });
    // value: consumed param (ValueId 1) — moved into the field.
    let value = bctx.body.alloc_value(ValueDef::owned(field_ty));
    let field_addr = bctx.emit_field_addr(self_val, self_ty, field_idx);
    bctx.emit_store_assign(field_addr, value);
    bctx.emit_destroy_value(field_addr); // consume the @owned field pointer
    let unit = bctx.emit_literal(kestrel_mir::Immediate::unit());
    bctx.emit_ret(unit);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&setter_entity) {
        f.body = Some(body);
    }
}

/// Synthesize the body of a plain init's effect adapter (see
/// `witness_lower::init_effect_adapter`): forward every param to `init`, then
/// wrap its `()` in the requirement's success case. The FunctionDef must
/// already exist with `init`'s params and `ret` as its return type.
pub(crate) fn synthesize_init_effect_adapter(
    ctx: &mut LowerCtx,
    adapter: Entity,
    init: &kestrel_mir::item::function::FunctionDef,
    ret: TyId,
    success: VariantIdx,
) {
    let empty = HirBody::empty();
    let captures = Arc::new(ClosureCaptureMap::default());
    let mut bctx = OssaBodyCtx::new(ctx, &empty, None, captures, adapter, false);
    let entry = bctx.new_block();
    bctx.body.entry = entry;
    bctx.current_block = Some(entry);
    bctx.push_scope();
    bctx.body.param_count = init.params.len();
    let args: Vec<CallArg> = init
        .params
        .iter()
        .enumerate()
        .map(|(i, p)| {
            let ownership = match p.convention {
                ParamConvention::Consuming => Ownership::Owned,
                _ => Ownership::Guaranteed,
            };
            let value = bctx.body.alloc_value(ValueDef {
                ty: p.ty,
                ownership,
                borrow_source: None,
                root: RootProvenance::Param(i as u32),
                span: None,
            });
            CallArg {
                value,
                convention: p.convention,
            }
        })
        .collect();
    let type_args: Vec<TyId> = init
        .type_params
        .iter()
        .map(|tp| bctx.ctx.module.ty_arena.intern(MirTy::TypeParam(tp.entity)))
        .collect();
    let unit_ty = bctx.ctx.module.ty_arena.unit();
    let done = bctx.emit_call_returning(
        kestrel_mir::callee::Callee::direct_with_args(init.entity, type_args, None),
        args,
        unit_ty,
    );
    let wrapped = bctx.emit_enum_variant(ret, success, vec![done]);
    bctx.emit_ret(wrapped);
    let body = bctx.body;
    if let Some(f) = ctx.module.functions.get_mut(&adapter) {
        f.body = Some(body);
    }
}

/// Span of the value-producing expression: descends through `Block` wrappers
/// to the tail expression, so an arm `=> { ...; expr }` diagnoses at `expr`.
/// Used to point arm-value decay diagnostics (E503 on a NotCopyable copy-out
/// in `capture_arm_exit`) at the arm value, not the enclosing statement.
pub(crate) fn value_expr_span(hir: &HirBody, id: HirExprId) -> Span {
    let mut id = id;
    while let kestrel_hir::body::HirExpr::Block { body, .. } = &hir.exprs[id] {
        match body.tail_expr {
            Some(tail) => id = tail,
            None => break,
        }
    }
    expr_span(hir, id)
}

/// Extract span from an HirExpr.
pub(crate) fn expr_span(hir: &HirBody, id: HirExprId) -> Span {
    match &hir.exprs[id] {
        kestrel_hir::body::HirExpr::Literal { span, .. }
        | kestrel_hir::body::HirExpr::Local(_, span)
        | kestrel_hir::body::HirExpr::Tuple { span, .. }
        | kestrel_hir::body::HirExpr::Borrow { span, .. }
        | kestrel_hir::body::HirExpr::TakePayload { span, .. }
        | kestrel_hir::body::HirExpr::Field { span, .. }
        | kestrel_hir::body::HirExpr::TupleIndex { span, .. }
        | kestrel_hir::body::HirExpr::Def(_, _, span)
        | kestrel_hir::body::HirExpr::TypeRef { span, .. }
        | kestrel_hir::body::HirExpr::OverloadSet { span, .. }
        | kestrel_hir::body::HirExpr::ImplicitMember { span, .. }
        | kestrel_hir::body::HirExpr::Call { span, .. }
        | kestrel_hir::body::HirExpr::MethodCall { span, .. }
        | kestrel_hir::body::HirExpr::ProtocolCall { span, .. }
        | kestrel_hir::body::HirExpr::If { span, .. }
        | kestrel_hir::body::HirExpr::Loop { span, .. }
        | kestrel_hir::body::HirExpr::Break { span, .. }
        | kestrel_hir::body::HirExpr::Continue { span, .. }
        | kestrel_hir::body::HirExpr::Return { span, .. }
        | kestrel_hir::body::HirExpr::Assign { span, .. }
        | kestrel_hir::body::HirExpr::Match { span, .. }
        | kestrel_hir::body::HirExpr::Array { span, .. }
        | kestrel_hir::body::HirExpr::Dict { span, .. }
        | kestrel_hir::body::HirExpr::Closure { span, .. }
        | kestrel_hir::body::HirExpr::Block { span, .. }
        | kestrel_hir::body::HirExpr::Sugar { span, .. }
        | kestrel_hir::body::HirExpr::Error { span, .. } => span.clone(),
    }
}

/// Lower a function body to OSSA.
///
/// `hir_entity` is the entity whose HIR body is lowered (used for LowerBody/InferBody queries).
/// `func_entity` is the key in `module.functions` where the result is stored.
/// For normal functions these are the same; for static init thunks they differ
/// (the static's entity provides the body, the thunk's entity keys the function).
pub(crate) fn lower_function_body(ctx: &mut LowerCtx, hir_entity: Entity, func_entity: Entity) {
    use kestrel_hir_lower::LowerBody;
    use kestrel_name_res::ExtensionTargetEntity;
    use kestrel_type_infer::{ClosureCaptures, InferBody};

    let Some(hir) = ctx.query.query(LowerBody {
        entity: hir_entity,
        root: ctx.root,
    }) else {
        return;
    };

    let typed = ctx.query.query(InferBody {
        entity: hir_entity,
        root: ctx.root,
    });

    // Place-based closure capture plan (single source of truth — see
    // kestrel-type-infer/src/captures.rs). Consumed by lower_closure_expr.
    let captures = ctx.query.query(ClosureCaptures {
        entity: hir_entity,
        root: ctx.root,
    });

    let in_protocol_extension = ctx.world.parent_of(hir_entity).is_some_and(|parent| {
        matches!(
            ctx.world.get::<kestrel_ast_builder::NodeKind>(parent),
            Some(kestrel_ast_builder::NodeKind::Extension)
        ) && ctx
            .query
            .query(ExtensionTargetEntity {
                extension: parent,
                root: ctx.root,
            })
            .is_some_and(|target| {
                matches!(
                    ctx.world.get::<kestrel_ast_builder::NodeKind>(target),
                    Some(kestrel_ast_builder::NodeKind::Protocol)
                )
            })
    });

    let mut bctx = OssaBodyCtx::new(
        ctx,
        &hir,
        typed.as_deref(),
        captures,
        func_entity,
        in_protocol_extension,
    );
    bctx.lower_body();
    let ossa_body = bctx.body;

    let func = ctx.module.functions.get_mut(&func_entity).unwrap();
    for (pi, param) in func.params.iter_mut().enumerate() {
        param.value = ValueId::new(pi);
        if pi < ossa_body.values.len() {
            param.ty = ossa_body.values[pi].ty;
        }
    }
    func.body = Some(ossa_body);
}

/// Every local named as a bare value in a return position: the body's tail
/// or a `return` value, and recursively the arm tails of an `if`/`match`/
/// block in such a position. Lowering moves these out instead of copying
/// them (`lower_expr_for_return`), so each needs a drop flag for the paths
/// that don't move it.
fn collect_return_tail_locals(hir: &HirBody) -> HashSet<HirLocalId> {
    fn visit(hir: &HirBody, expr: HirExprId, out: &mut HashSet<HirLocalId>) {
        let block_tail = |b: &HirBlock, out: &mut HashSet<HirLocalId>| {
            if let Some(t) = b.tail_expr {
                visit(hir, t, out);
            }
        };
        match &hir.exprs[expr] {
            HirExpr::Local(l, _) => {
                out.insert(*l);
            },
            HirExpr::If {
                then_body,
                else_body,
                ..
            } => {
                block_tail(then_body, out);
                if let Some(e) = else_body {
                    block_tail(e, out);
                }
            },
            HirExpr::Match { arms, .. } => arms.iter().for_each(|a| visit(hir, a.body, out)),
            HirExpr::Block { body, .. } => block_tail(body, out),
            _ => {},
        }
    }
    let mut out = HashSet::new();
    let returns = hir.exprs.iter().filter_map(|(_, e)| match e {
        HirExpr::Return { value: Some(v), .. } => Some(*v),
        _ => None,
    });
    for root in hir.tail_expr.into_iter().chain(returns) {
        visit(hir, root, &mut out);
    }
    out
}
