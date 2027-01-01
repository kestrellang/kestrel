//! # Move Tracking Analyzer
//!
//! Tracks non-copyable value moves through control flow and reports
//! use-after-move / maybe-moved errors. Mirrors lib1's `move_tracker` design
//! on top of lib's HIR/TypedBody: place-keyed move state, CFG-join on
//! if/else/match/loop, `consuming` parameter arguments and `consuming self`
//! receivers as move triggers.
//!
//! ## Diagnostics
//!
//! ### E500 — `use_after_move` (Error, Correctness)
//!
//! **Message:** "use of moved value '{name}'"
//!
//! **Labels:**
//! - Primary: the expression using the moved value
//!   - Span source: `util::expr_span` on the `HirExprId` of the offending read
//!   - Message: "value used here after move"
//! - Secondary: the expression where the move occurred
//!   - Span source: `util::expr_span` on the move-trigger `HirExprId`
//!   - Message: "value moved here"
//!
//! **Notes:** "non-copyable values can only be used once"
//!
//! ### E501 — `maybe_moved` (Error, Correctness)
//!
//! **Message:** "value '{name}' may have been moved"
//!
//! **Labels:**
//! - Primary: the expression using the potentially moved value
//!   - Span source: `util::expr_span` on the read `HirExprId`
//!   - Message: "value used here, but may have been moved"
//! - Secondary: the expression where the move may have occurred
//!   - Span source: `util::expr_span` on the move-trigger `HirExprId`
//!   - Message: "value potentially moved here"
//!
//! **Notes:** "value was moved in one branch but not another"

use std::borrow::Cow;
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};

use kestrel_ast::AstType;
use kestrel_ast_builder::arg_binding::BindArg;
use kestrel_ast_builder::{AstParam, Callable, NodeKind, ReceiverKind};
use kestrel_copy_fold::CopyLayer;
use kestrel_hecs::{Entity, QueryContext, QueryFn};
use kestrel_hir::body::*;
use kestrel_hir::res::LocalId;
use kestrel_hir::{Builtin, HirTy};
use kestrel_hir_lower::LowerBody;
use kestrel_name_res::ResolveBuiltin;
use kestrel_semantics::{
    ConditionalCopyableParams, CopyRequirement, CopySemantics, ExplicitlyNegatesProtocol,
    NominalCopySemantics, TypeParamCopyRequirement,
};
use kestrel_type_infer::captures::{ProjElem, place_key_of};
use kestrel_type_infer::result::ResolvedTy;
use kestrel_type_infer::{CaptureKind, ClosureCaptureMap, ClosureCaptures, InferBody, PlaceKey};
use std::sync::Arc;

use crate::body::control_flow;
use crate::context::BodyContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, BodyCheck, Describe};
use crate::util;

static DESCRIPTORS: &[DiagnosticDescriptor] = &[
    DiagnosticDescriptor {
        id: "E500",
        name: "use_after_move",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E501",
        name: "maybe_moved",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E503",
        name: "move_out_of_borrow",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E506",
        name: "move_captured_out_of_closure",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // The FREEZE RULE (docs/design/closures.md §"The freeze rule"; plan D8).
    // While a live view-kind closure carries a view of a place, that place is
    // frozen against DESTRUCTION — the closure analogue of E498 ("cannot
    // consume a value while a reference into it is live").
    DiagnosticDescriptor {
        id: "E507",
        name: "freeze_violation",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // A reference (`&x`, possibly inside a struct or enum value) stored into a
    // binding that outlives `x`: the reference analogue of E507's
    // `Outlives` reason. Returns are checked by the MIR escape check (E494).
    DiagnosticDescriptor {
        id: "E509",
        name: "reference_outlives_referent",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // One call both borrows and consumes the same non-Copyable value.
    DiagnosticDescriptor {
        id: "E510",
        name: "consumed_while_lent_to_call",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // A field moved out of a value whose type has a `deinit`: taking the
    // value apart would skip the deinit.
    DiagnosticDescriptor {
        id: "E511",
        name: "field_move_out_of_deinit_type",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // A value is moved / consumed / destroyed while a live binding CARRIES a
    // reference into it inside a struct, enum or tuple value (`let w =
    // Walk(bag: &bag); sink(bag)`). Shares E498 with the MIR verifier, which
    // owns the bare named-reference form (`let r = &x; sink(x)`): it is the
    // same fact, only the reference rides inside an aggregate, where MIR's
    // per-value borrow tracking cannot follow it.
    DiagnosticDescriptor {
        id: "E498",
        name: "consume_while_reference_carried",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    // A reference (or view closure) into a value stored inside that same
    // value (`self.r = .Some(&self.n)`): moving the value leaves the stored
    // reference pointing at the old storage.
    DiagnosticDescriptor {
        id: "E513",
        name: "self_referential_reference",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
];

fn descriptor(id: &str) -> &'static DiagnosticDescriptor {
    DESCRIPTORS
        .iter()
        .find(|d| d.id == id)
        .expect("descriptor id must be declared in this analyzer's DESCRIPTORS")
}

pub struct MoveTrackingAnalyzer;

impl Describe for MoveTrackingAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::MoveTracking
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

impl BodyCheck for MoveTrackingAnalyzer {
    fn check(&self, cx: &BodyContext<'_>) -> Vec<AnalyzeDiagnostic> {
        // A non-Copyable `lazy` getter is rejected as a whole (E639).
        if crate::decl::lazy::is_non_copyable_lazy_getter(cx) {
            return Vec::new();
        }
        track_moves(cx, None)
    }
}

/// Walk a body for its move and reference-lifetime errors, noting in `kept`
/// (when asked) every `&T` parameter whose reference it stores in a `mutating`
/// parameter.
fn track_moves(
    cx: &BodyContext<'_>,
    kept: Option<&RefCell<HashSet<LocalId>>>,
) -> Vec<AnalyzeDiagnostic> {
    // Copyable is resolved via the builtin registry where possible, with a
    // name-based fallback. Minimal test inputs (`stdlib: false`) sometimes
    // can't resolve the builtin, but still declare `: not Copyable`
    // syntactically — we must still honor that.
    let copyable_entity = cx.query.query(ResolveBuiltin {
        builtin: Builtin::Copyable,
        root: cx.root,
    });

    // Place-based capture plan (single source of truth, post-inference).
    // The move checker uses it to model a non-Copyable value captured BY
    // VALUE into a closure as a move of its effective MIR place.
    let captures = cx.query.query(ClosureCaptures {
        entity: cx.entity,
        root: cx.root,
    });

    let mcx = MoveCtx {
        cx,
        copyable: copyable_entity,
        borrow_bound: compute_borrow_bound(cx),
        captures,
        captured_borrow: HashSet::new(),
        kept,
    };
    let mut diags = Vec::new();
    let state = State::empty();
    let mut end = analyze_block(
        &mcx,
        &cx.hir.statements,
        cx.hir.tail_expr,
        state,
        &mut diags,
    );
    // The body's tail is returned by value.
    if let Some(tail) = cx.hir.tail_expr {
        check_field_move_out(&mcx, &mut end, &mut diags, tail);
    }
    // Falling off the end is an exit too (`return` checks its own).
    let end_span = cx
        .hir
        .tail_expr
        .map(|t| util::expr_span(cx.hir, t))
        .or_else(|| {
            cx.query
                .get::<kestrel_ast_builder::DeclSpan>(cx.entity)
                .map(|d| d.0.clone())
        });
    if let Some(span) = end_span {
        check_mutating_params_restored(&mcx, &mut end, &mut diags, span);
    }
    diags
}

/// Query: which `&T` parameters of a function may still be referred to by its
/// `mutating` parameters or receiver when it returns (indices into
/// `Callable::params`). The caller must keep those arguments alive as long as
/// what it lent to be written.
///
/// Reads the function's own body, so `mutating func eat(s: &StringSlice)` on a
/// lexer that holds a slice doesn't tie the two together unless it does store
/// `s`. The calls that body makes are taken at their signatures, which keeps
/// the query free of cycles.
#[derive(Clone, PartialEq, Eq, Hash)]
struct KeptRefParams {
    entity: Entity,
    root: Entity,
}

impl QueryFn for KeptRefParams {
    type Output = Arc<Vec<usize>>;

    fn describe(&self) -> String {
        format!("KeptRefParams(entity={:?})", self.entity)
    }

    fn execute(&self, ctx: &QueryContext<'_>) -> Self::Output {
        let (entity, root) = (self.entity, self.root);
        let Some(callable) = ctx.get::<Callable>(entity) else {
            return Arc::default();
        };
        let by_ref = |is_kept: &dyn Fn(&str) -> bool| {
            let params = callable.params.iter().enumerate();
            let kept = params.filter(|(_, p)| p.by_ref && is_kept(&p.name));
            Arc::new(kept.map(|(i, _)| i).collect())
        };
        let hir = ctx.query(LowerBody { entity, root });
        let typed = ctx.query(InferBody { entity, root });
        // Nothing to read (a protocol requirement): the signature allows it.
        let (Some(hir), Some(typed)) = (hir, typed) else {
            return by_ref(&|_| true);
        };
        let kept = RefCell::new(HashSet::new());
        let cx = BodyContext {
            query: ctx,
            entity,
            root,
            hir: &hir,
            typed: &typed,
        };
        track_moves(&cx, Some(&kept));
        let kept = kept.into_inner();
        by_ref(&|name| kept.iter().any(|&l| hir.locals[l].name.as_str() == name))
    }
}

// ===== Dataflow state =====

#[derive(Clone, Copy, Debug)]
enum MoveKind {
    Definite,
    Maybe,
}

#[derive(Clone, Copy, Debug)]
struct MoveInfo {
    kind: MoveKind,
    /// Span anchor for the "value moved here" secondary label. This is an
    /// expression id rather than a raw span so the wording stays consistent
    /// with everything else in the analyzer (which uses `util::expr_span`).
    site: HirExprId,
}

/// What a live view-kind closure records about one frozen place.
#[derive(Clone, Debug)]
struct FreezeInfo {
    /// The frozen place rendered for the message (`r`, `r.v`, `p.a`).
    name: String,
    /// Lexical depth of the scope the captured place's ROOT was declared in.
    /// Storing a value that carries this view into a binding declared at a
    /// SHALLOWER depth would let the view outlive its referent (plan D8's
    /// scope-depth rule — the review's silent use-after-free counterexample).
    captured_scope_depth: usize,
    /// The closure literal that created the view — the secondary label.
    closure_span: kestrel_span::Span,
}

/// Why a place is being destroyed at a freeze-violation site — selects the
/// E507 wording (plan D8: "variants for move / consuming-arg / deinit /
/// outlives-scope").
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum FreezeReason {
    /// `let moved = r;` / `return r;` / stored into an aggregate.
    Move,
    /// Passed to a `consuming` parameter or a `consuming self` receiver.
    Consume,
    /// `deinit r;`
    Deinit,
    /// The view was stored into a binding that outlives the viewed place.
    Outlives,
}

#[derive(Clone, Debug)]
struct State {
    moves: HashMap<PlaceKey, MoveInfo>,
    /// Locals already reported once in this body. Subsequent reads don't
    /// re-emit — matches the "one error per offending variable" convention
    /// the tests expect.
    reported: HashSet<LocalId>,
    diverged: bool,
    /// Lexical block nesting depth. Function/closure params sit at 0, the
    /// body's own block at 1, each nested block one deeper. Threaded through
    /// `State` rather than as a parameter because every walker function
    /// already takes `State` by value.
    depth: usize,
    /// Declaration depth per local (`let`/`var` statements). Absent = 0, the
    /// outermost scope: params and pattern bindings read as long-lived, which
    /// makes the outlives rule *under*-strict rather than false-positive.
    local_depth: HashMap<LocalId, usize>,
    /// Places frozen against destruction by a live view-kind closure. Keyed by
    /// the captured PLACE, not its root: `{ self.data }` freezes `self.data`,
    /// not all of `self`. Lexically scoped — `analyze_block` snapshots and
    /// restores it (see `restore_frozen`).
    frozen: HashMap<PlaceKey, FreezeInfo>,
    /// Which locals may CARRY a view. Copying a view closure, or storing it
    /// into an aggregate, unions the source's frozen places onto the
    /// destination binding, so the freeze survives as long as any carrier does
    /// (design: "every binding or temporary that may carry the view extends
    /// the freeze to the end of its own lexical extent").
    carriers: HashMap<LocalId, Vec<PlaceKey>>,
    /// Which locals may refer to a temporary that a `let` keeps alive, and the
    /// bindings of those `let`s: in `let v = wrap(make())` the temporary lives
    /// as long as `v`. Apart from `carriers`, because moving `v` itself
    /// doesn't end the temporary.
    let_temporaries: HashMap<LocalId, Vec<LocalId>>,
    /// Freeze violations already reported, keyed by the FROZEN place's root.
    /// Deliberately separate from `reported`: that set is shared across
    /// E500/E501/E503/E506, so reusing it would let an unrelated move
    /// diagnostic swallow the freeze error (or vice versa).
    freeze_reported: HashSet<LocalId>,
}

impl State {
    fn empty() -> Self {
        Self {
            moves: HashMap::new(),
            reported: HashSet::new(),
            diverged: false,
            depth: 0,
            local_depth: HashMap::new(),
            frozen: HashMap::new(),
            carriers: HashMap::new(),
            let_temporaries: HashMap::new(),
            freeze_reported: HashSet::new(),
        }
    }

    /// `local` may now also hold references to `places`.
    fn carry_temporaries(&mut self, local: LocalId, owners: Vec<LocalId>) {
        if owners.is_empty() {
            return;
        }
        let set = self.let_temporaries.entry(local).or_default();
        for owner in owners {
            if !set.contains(&owner) {
                set.push(owner);
            }
        }
    }

    fn carry(&mut self, local: LocalId, places: Vec<PlaceKey>) {
        if places.is_empty() {
            return;
        }
        let set = self.carriers.entry(local).or_default();
        for place in places {
            if !set.contains(&place) {
                set.push(place);
            }
        }
    }
}

/// What a value may hold references to.
#[derive(Default)]
struct Carried {
    places: Vec<PlaceKey>,
    /// A borrowed value that no binding names, gone when its statement ends.
    temporary: Option<HirExprId>,
    /// Bindings whose `let` keeps such a value alive (`State::let_temporaries`).
    let_temporaries: Vec<LocalId>,
}

struct MoveCtx<'a> {
    cx: &'a BodyContext<'a>,
    /// Resolved Copyable protocol entity. `None` in minimal test inputs
    /// that don't import the builtin; in that case no type can explicitly
    /// negate Copyable so everything reads as copyable — matching the
    /// permissive lib1 behavior for stdlib-less fixtures.
    copyable: Option<Entity>,
    /// Locals bound by a pattern whose scrutinee is a *borrowed* place. Moving
    /// one (consuming call / `let b = x` / `return x`) is illegal — you cannot
    /// move a non-Copyable value out of a borrow. The property is static (a
    /// function of the binding's pattern, not the dataflow), so it's computed
    /// once up front rather than threaded through `State`.
    borrow_bound: HashSet<LocalId>,
    /// Per-closure place-based capture plan. A non-Copyable Read capture moves
    /// its effective MIR place into the closure environment.
    captures: Arc<ClosureCaptureMap>,
    /// Captured non-Copyable roots being analyzed *inside the current closure
    /// body*. Moving one OUT of the body (return/consume/rebind-and-escape) is
    /// E506 — a closure may be called more than once but owns a single
    /// non-Copyable value. Empty for the top-level (non-closure) analysis.
    captured_borrow: HashSet<LocalId>,
    /// Set when computing [`KeptRefParams`]: collects its answer.
    kept: Option<&'a RefCell<HashSet<LocalId>>>,
}

// ===== Walker (shape modelled on definite_assignment.rs) =====

fn analyze_block(
    mcx: &MoveCtx<'_>,
    stmts: &[HirStmtId],
    tail: Option<HirExprId>,
    mut state: State,
    diags: &mut Vec<AnalyzeDiagnostic>,
) -> State {
    // A block is THE lexical endpoint of the freeze rule: the design's freeze
    // "runs to the end of the extent of every binding that may carry the
    // view". This is the single snapshot/restore point — every one of the
    // walker's block entries (top level, if/else arms, loop body + back edge,
    // block expressions, closure bodies) routes through here.
    let outer_depth = state.depth;
    let entry_frozen = state.frozen.clone();
    state.depth = outer_depth + 1;

    for &stmt_id in stmts {
        if state.diverged {
            break;
        }
        // A statement is the extent of its temporaries: a freeze it created
        // that no binding carries (`let n = { r.v }();`) ends here, not at
        // the end of the block.
        let stmt_entry_frozen = state.frozen.clone();
        state = analyze_stmt(mcx, stmt_id, state, diags);
        state.frozen = restore_frozen(stmt_entry_frozen, &state, usize::MAX);
    }
    if !state.diverged
        && let Some(tail) = tail
    {
        state = analyze_expr(mcx, tail, state, false, diags);
    }

    state.depth = outer_depth;
    state.frozen = restore_frozen(entry_frozen, &state, outer_depth + 1);
    // Bindings declared in this block die here, and with them whatever they
    // carry: a dead carrier must not keep freezing its referents (the E498
    // carrier rule reads `carriers` as the set of LIVE carriers).
    let local_depth = &state.local_depth;
    state
        .carriers
        .retain(|local, _| local_depth.get(local).copied().unwrap_or(0) <= outer_depth);
    state
}

/// Freeze endpoints at block exit: everything frozen on entry stays frozen,
/// plus any freeze the block introduced that a binding declared OUTSIDE the
/// block may still carry (`var g` assigned a view inside an `if`). Freezes
/// carried only by bindings that just died are dropped — that is what makes
/// `memory_model/closure_kinds/view/freeze_ends_at_scope_exit.ks` legal.
fn restore_frozen(
    mut entry: HashMap<PlaceKey, FreezeInfo>,
    state: &State,
    exited_depth: usize,
) -> HashMap<PlaceKey, FreezeInfo> {
    for (place, info) in &state.frozen {
        if entry.contains_key(place) {
            continue;
        }
        let carried_outside = state.carriers.iter().any(|(local, places)| {
            state.local_depth.get(local).copied().unwrap_or(0) < exited_depth
                && places.contains(place)
        });
        if carried_outside {
            entry.insert(place.clone(), info.clone());
        }
    }
    entry
}

fn analyze_stmt(
    mcx: &MoveCtx<'_>,
    id: HirStmtId,
    mut state: State,
    diags: &mut Vec<AnalyzeDiagnostic>,
) -> State {
    match &mcx.cx.hir.stmts[id] {
        HirStmt::Let { local, value, .. } => {
            if let Some(val) = value {
                state = analyze_expr(mcx, *val, state, false, diags);
                // Freeze propagation: a `let` binding that may carry a view
                // extends the freeze through its own extent. A `let` is always
                // the DEEPEST scope in play, so the outlives check here can
                // never fire — it is stated anyway so the propagation points
                // read uniformly (plan D8 lists Let among them).
                let carried = carried_places(mcx, &state, *val);
                if !carried.places.is_empty() {
                    let depth = state.depth;
                    check_outlives(mcx, &mut state, diags, &carried.places, depth, *val);
                    state.carriers.insert(*local, carried.places);
                }
                let mut owners = carried.let_temporaries;
                owners.extend(carried.temporary.map(|_| *local));
                state.carry_temporaries(*local, owners);
                // `let b = x` / `let b = p.a` moves a non-Copyable place
                // (the whole local, or just that field — a partial move).
                record_operand_move(mcx, &mut state, diags, *val, FreezeReason::Move);
                // Freshly bound local is valid — remove any stale move state
                // under the same id (shouldn't happen, but defensive).
                state.moves.retain(|place, _| place.root != *local);
            }
            state.local_depth.insert(*local, state.depth);
        },
        HirStmt::Expr { expr, .. } => {
            state = analyze_expr(mcx, *expr, state, false, diags);
        },
        HirStmt::Deinit { name, local, span } => {
            // `deinit x` is both a use-check (x must still be live) and a move
            // (x cannot be used again afterwards). If name resolution failed at
            // lowering time, `local` is None and the lowering already emitted
            // `deinit_undeclared` — nothing to do here.
            if let Some(local_id) = local {
                // The freeze rule's third destruction spelling. `deinit` does
                // NOT route through `record_move` (it inserts into `moves`
                // directly), so it needs its own consult — and unlike a move
                // it destroys even a Copyable place, so there is no
                // copyability gate here.
                let place = PlaceKey::whole(*local_id);
                if !check_freeze(
                    &mut state,
                    diags,
                    &place,
                    span.clone(),
                    FreezeReason::Deinit,
                ) {
                    check_ref_carriers(mcx, &mut state, diags, &place, span.clone());
                }
                let existing = state
                    .moves
                    .iter()
                    .filter(|(m, _)| m.root == *local_id)
                    .min_by_key(|(m, _)| m.path.len())
                    .map(|(_, info)| *info);
                if let Some(existing) = existing {
                    emit_use_after_move(
                        mcx.cx,
                        diags,
                        *local_id,
                        span.clone(),
                        existing,
                        name.as_str_or_empty(),
                    );
                }
                // Mark moved using the deinit statement's own span as the
                // move site. We synthesize a "pseudo" site by pointing at
                // the first expr whose span matches; simplest is to reuse
                // an expression from the stmt if available. Since Deinit
                // has no expression, we skip inserting an HirExprId-keyed
                // site and just pick an arbitrary expr that covers the span.
                // Pragmatic approach: use the first HirExprId that contains
                // this local read. In practice tests only check _that_ the
                // diagnostic fires, so any valid site works.
                if is_unowned_param(mcx.cx, *local_id) && state.reported.insert(*local_id) {
                    diags.push(unowned_param_move(
                        mcx.cx,
                        *local_id,
                        span.clone(),
                        "destroy",
                    ));
                }
                // A body with no expressions has no later use to anchor a
                // move site to (and nothing to report one against).
                if let Some(site) = deinit_site(mcx.cx.hir, *local_id) {
                    state.moves.insert(
                        place,
                        MoveInfo {
                            kind: MoveKind::Definite,
                            site,
                        },
                    );
                }
            }
        },
    }
    state
}

fn analyze_expr(
    mcx: &MoveCtx<'_>,
    id: HirExprId,
    mut state: State,
    is_assign_target: bool,
    diags: &mut Vec<AnalyzeDiagnostic>,
) -> State {
    let hir = mcx.cx.hir;
    match &hir.exprs[id] {
        // ===== Read of a local =====
        HirExpr::Local(..) => {
            check_place_use(mcx, &mut state, diags, id, is_assign_target);
        },

        // `&inner` borrows the place — not a move, but reading a moved
        // local through a borrow is still a use-after-move.
        HirExpr::Borrow { inner, .. } => {
            state = analyze_expr(mcx, *inner, state, false, diags);
        },

        // `consuming x as? T`'s hit arm consumes the box.
        HirExpr::TakePayload { expr, .. } => {
            state = analyze_expr(mcx, *expr, state, false, diags);
            record_operand_move(mcx, &mut state, diags, *expr, FreezeReason::Move);
        },

        // ===== Assignment =====
        HirExpr::Assign { target, value, .. } => {
            state = analyze_expr(mcx, *value, state, false, diags);
            state = analyze_expr(mcx, *target, state, true, diags);
            // THE SCOPE-DEPTH RULE (plan D8). Assignment is the one
            // propagation point that can widen a view's extent: storing a
            // view-carrying value into an OUTER binding lets it outlive the
            // place it views, with no move and no `deinit` anywhere.
            // The destination is the target's place ROOT: `h.f = { r.v }`
            // widens `r`'s view to `h`'s extent just as `h = ...` would.
            let mut carried = carried_places(mcx, &state, *value);
            if mcx.cx.typed.ref_slot_values.contains(value) {
                collect_lent(mcx, &state, *value, &mut carried);
            }
            if let Some(tid) = assigned_root(hir, *target) {
                check_stored(mcx, &mut state, diags, &carried, tid, id, *value);
                check_self_referential_store(
                    mcx,
                    &mut state,
                    diags,
                    *target,
                    &carried.places,
                    *value,
                );
                state.carry(tid, carried.places);
                state.carry_temporaries(tid, carried.let_temporaries);
            }
            // The value is moved into the target (`x = y`, `x = p.a`), except
            // by a self-assignment `x = x`, which moves nothing, and by an
            // initializer setting a reference field, which borrows it.
            let value_place = place_key_of(mcx.cx.query, mcx.cx.typed, hir, *value);
            let target_place = place_key_of(mcx.cx.query, mcx.cx.typed, hir, *target);
            if (value_place.is_none() || value_place != target_place)
                && !util::sets_ref_field(mcx.cx, id, *target)
            {
                record_operand_move(mcx, &mut state, diags, *value, FreezeReason::Move);
            }
            // The written place is refreshed (a new value lands there), and so
            // is everything under it: `p = …` reinitializes all of `p`,
            // `p.a = …` reinitializes a moved `p.a`.
            if let Some(written) = target_place {
                state.moves.retain(|place, _| !written.is_prefix_of(place));
            }
        },

        // ===== If / else =====
        HirExpr::If {
            condition,
            then_body,
            else_body,
            ..
        } => {
            state = analyze_expr(mcx, *condition, state, false, diags);
            let pre = state.clone();

            let mut then_state = analyze_block(
                mcx,
                &then_body.stmts,
                then_body.tail_expr,
                pre.clone(),
                diags,
            );
            record_tail_move(mcx, &mut then_state, diags, then_body.tail_expr);
            let else_state = if let Some(else_block) = else_body {
                let mut s = analyze_block(
                    mcx,
                    &else_block.stmts,
                    else_block.tail_expr,
                    pre.clone(),
                    diags,
                );
                record_tail_move(mcx, &mut s, diags, else_block.tail_expr);
                s
            } else {
                pre.clone()
            };
            state = merge_if_else(pre, then_state, else_state);
        },

        // ===== Match =====
        HirExpr::Match {
            scrutinee,
            arms,
            source,
            ..
        } => {
            state = analyze_expr(mcx, *scrutinee, state, false, diags);
            // A match that only destructures structs/tuples moves just the
            // bound places (the rule MIR's match lowering shares).
            let bound_places = kestrel_type_infer::captures::match_bound_places(
                mcx.cx.query,
                mcx.cx.typed,
                hir,
                *scrutinee,
                arms,
                *source,
            );
            if arms.is_empty() {
                return state;
            }
            let pre = state.clone();
            let mut arm_states = Vec::with_capacity(arms.len());
            for arm in arms {
                let mut s = pre.clone();
                // A pattern binding's extent is its ARM, one scope in from the
                // match — register it so the freeze rule's scope-depth
                // comparison sees the real lifetime. Without this the binding
                // defaults to depth 0 (outermost) and NOTHING can outlive it.
                //
                // This is the `for`/`while let` iteration binding: both desugar
                // to `loop { match next() { .Some(pat) => body, … } }`
                // (hir-lower `desugar_for_loop`), so `i` in `for i in …` is a
                // match-arm binding whose storage dies at the end of the
                // iteration. docs/design/closures.md §"Pinned Edge Cases": a
                // view closure over an iteration binding cannot outlive that
                // iteration.
                let mut bound = HashSet::new();
                collect_pattern_bindings(mcx.cx.hir, arm.pattern, &mut bound);
                let arm_depth = s.depth + 1;
                for local in bound {
                    s.local_depth.insert(local, arm_depth);
                }
                if let Some(guard) = arm.guard {
                    s = analyze_expr(mcx, guard, s, false, diags);
                }
                // An arm that binds a non-copyable part by value moves it out
                // of the scrutinee (MIR consumes the scrutinee to do so), so a
                // later use of the scrutinee is a use after move.
                // (A borrowed scrutinee is reported per binding, E503 below.)
                if let Some(places) = &bound_places
                    && scrutinee_is_owned(mcx, *scrutinee)
                {
                    let mut in_arm = HashSet::new();
                    collect_pattern_bindings(hir, arm.pattern, &mut in_arm);
                    for (local, place) in places {
                        if !in_arm.contains(local) || !local_is_non_copyable(mcx, *local) {
                            continue;
                        }
                        let site = *scrutinee;
                        if let Some(owner) = deinit_owner_on_path(mcx, place)
                            && s.reported.insert(place.root)
                        {
                            let span = util::expr_span(hir, site);
                            diags.push(field_move_out_of_deinit_type(mcx, owner, span));
                        }
                        record_move(mcx, &mut s, diags, place.clone(), site, FreezeReason::Move);
                    }
                } else if pattern_binds_non_copyable_by_value(mcx, arm.pattern)
                    && scrutinee_is_owned(mcx, *scrutinee)
                {
                    record_operand_move_at(
                        mcx,
                        &mut s,
                        diags,
                        *scrutinee,
                        FreezeReason::Move,
                        true,
                    );
                }
                s = analyze_expr(mcx, arm.body, s, false, diags);
                record_tail_move(mcx, &mut s, diags, Some(arm.body));
                arm_states.push(s);
            }
            state = merge_match(pre, arm_states);
        },

        // ===== Loop =====
        HirExpr::Loop { label, body, .. } => {
            let target = label.as_deref();
            let pre = state.clone();
            let body_state = analyze_block(mcx, &body.stmts, body.tail_expr, pre.clone(), diags);

            let conditional = loop_is_conditional(hir, body, target);

            // Back-edge re-use (#163): a value moved in the body and carried in
            // from outside the loop is (maybe-)moved on the next iteration. If
            // the body can complete without diverging (`!body_state.diverged`,
            // so the back edge is actually taken — unlike `loop { …; break }`,
            // which exits on iteration 1), re-analyze the body with those moves
            // seeded so an in-body read of such a local is flagged at its real
            // site. Carry `reported` so first-pass in-body diagnostics aren't
            // doubled; the seeded re-read is then the single diagnostic for that
            // local (one error per variable), so a later post-loop read stays
            // silent.
            let mut reported_after = body_state.reported.clone();
            // The freeze-reported set threads the SAME way, and must: the
            // second pass re-walks every closure literal and every move site,
            // so without it the loop body double-emits E507 (plan D8's
            // "loop back-edge re-analysis threads a SEPARATE freeze-reported
            // set").
            let mut freeze_reported_after = body_state.freeze_reported.clone();
            if !body_state.diverged {
                // Locals bound *inside* the body (let statements, while-let /
                // match-arm patterns) are fresh each iteration — not carried
                // across the back edge — so they must not be seeded as moved.
                let mut body_bound = HashSet::new();
                collect_block_bound_locals(hir, body, &mut body_bound);

                let mut back_edge = pre.clone();
                back_edge.reported = body_state.reported.clone();
                back_edge.freeze_reported = body_state.freeze_reported.clone();
                let mut seeded = false;
                for (place, info) in body_state.moves.iter() {
                    if pre.moves.contains_key(place) || body_bound.contains(&place.root) {
                        continue;
                    }
                    let kind = if conditional {
                        MoveKind::Maybe
                    } else {
                        MoveKind::Definite
                    };
                    back_edge.moves.insert(
                        place.clone(),
                        MoveInfo {
                            kind,
                            site: info.site,
                        },
                    );
                    seeded = true;
                }
                if seeded {
                    let s2 = analyze_block(mcx, &body.stmts, body.tail_expr, back_edge, diags);
                    reported_after = s2.reported;
                    freeze_reported_after = s2.freeze_reported;
                }
            }

            // Propagate reported-set so diagnostics aren't duplicated post-loop.
            state.reported.extend(reported_after.iter().copied());
            state
                .freeze_reported
                .extend(freeze_reported_after.iter().copied());
            // A freeze created inside the loop body survives it exactly when
            // some outer binding carries it — `analyze_block` already applied
            // that endpoint rule to `body_state`, so a union is right here.
            join_freeze_state(&mut state, std::iter::once(&body_state));

            // A loop diverges exactly when no `break` targeting *this* loop can
            // exit it.
            //
            // The `body_state.diverged &&` conjunct this used to carry was
            // wrong, and here it was not masked: for `loop { doWork(); }` the
            // body completes normally, so `diverged` was false and an infinite
            // loop was called non-diverging. Every other analyzer's copy of the
            // same broken formula got accidentally rescued by a trailing
            // Never-type check; this one excluded `Loop` from that check, so a
            // value consumed after a breakless loop reported a false E500 on a
            // line `dead_code` simultaneously called unreachable (G12).
            if !control_flow::block_contains_break_for(hir, body, target) {
                state.diverged = true;
            }

            // Promote moves observed inside the body into the post-loop state.
            // - Conditional loop (body starts with `if … { break }` — i.e.
            //   lowered `while`/`while-let`): body may not execute at all,
            //   so body-introduced moves are at best `Maybe`.
            // - Unconditional `loop { … }`: body runs at least once, and if
            //   the move site is reachable before any `break`, a second
            //   iteration would re-read the moved value. Mark Definite.
            for (place, info) in body_state.moves.iter() {
                if pre.moves.contains_key(place) {
                    continue;
                }
                let kind = if conditional {
                    MoveKind::Maybe
                } else {
                    MoveKind::Definite
                };
                state.moves.insert(
                    place.clone(),
                    MoveInfo {
                        kind,
                        site: info.site,
                    },
                );
            }
            // The structural verdict above is final — inference must not
            // overrule it, so skip the Never-type fallback entirely rather than
            // carve `Loop` out of it (G12).
            return state;
        },

        // ===== Block expression =====
        HirExpr::Block { body, .. } => {
            state = analyze_block(mcx, &body.stmts, body.tail_expr, state, diags);
            record_tail_move(mcx, &mut state, diags, body.tail_expr);
        },

        // ===== Return =====
        HirExpr::Return { value, span: _ } => {
            if let Some(val) = value {
                state = analyze_expr(mcx, *val, state, false, diags);
                record_operand_move(mcx, &mut state, diags, *val, FreezeReason::Move);
                // NOTE: returning a view-carrying value is the OTHER escape
                // route, and it already has a single source of truth — the MIR
                // escape check (E494, frame provenance). Adding an E507 here
                // would double-report every
                // `memory_model/closure_kinds/view/returning_view_closure_*`
                // shape.
            }
            check_mutating_params_restored(mcx, &mut state, diags, util::expr_span(hir, id));
        },

        // ===== Break / Continue (divergence handled below via Never) =====
        HirExpr::Break { .. } | HirExpr::Continue { .. } => {},

        // ===== Closures =====
        HirExpr::Closure { body, .. } => {
            // Read captures of a non-Copyable type move into an owning closure
            // environment. MIR currently realizes a projected move by taking
            // the whole root, while Copyable/Cloneable projections snapshot
            // only themselves. Write captures remain by-reference.
            // An owning closure moves just the captured field when the root
            // is only read through projections (the same rule MIR's
            // `plan_slots` applies); otherwise it takes the whole root.
            let field_roots =
                kestrel_type_infer::captures::field_capturable_roots(mcx.captures.get(id));
            let captured_moves: Vec<PlaceKey> = mcx
                .captures
                .get(id)
                .iter()
                .filter(|cap| cap.kind == CaptureKind::Read && expr_is_non_copyable(mcx, cap.repr))
                .map(|cap| {
                    if field_roots.contains(&cap.key.root) {
                        cap.key.clone()
                    } else {
                        PlaceKey::whole(cap.key.root)
                    }
                })
                .collect();
            let captured_roots: HashSet<LocalId> =
                captured_moves.iter().map(|place| place.root).collect();

            // Analyze the body with those roots marked `captured_borrow`, so any
            // move-OUT of one (return/consume/rebind) is rejected as E506: the
            // closure may be called more than once but owns a single value
            // (#177 capture-dup double-deinit). Borrowing a captured value
            // across calls stays legal (a borrow records no move).
            //
            // E506 IS LIFTED INSIDE A `consuming` BODY (docs/design/closures.md,
            // Diagnostics table): a one-shot closure runs at most once, so its
            // body is the one place allowed to move captures out. The plan's
            // REPLACEMENT GUARD keeps the roots the frame does not OWN — a
            // borrowing parameter is aliased into the environment, never moved
            // into it, so moving it out would still duplicate an owner. That
            // must be an error, not an OSSA ICE.
            let kind = closure_kind_of(mcx, id);
            let holds_views = closure_holds_views(mcx, id);
            let captured_borrow: HashSet<LocalId> = if kind == kestrel_ast::FnTypeKind::Consuming {
                captured_roots
                    .iter()
                    .copied()
                    .filter(|&root| !local_is_owned_place(mcx.cx, root))
                    .collect()
            } else {
                captured_roots.clone()
            };
            let inner_mcx = MoveCtx {
                kept: mcx.kept,
                cx: mcx.cx,
                copyable: mcx.copyable,
                borrow_bound: mcx.borrow_bound.clone(),
                captures: Arc::clone(&mcx.captures),
                captured_borrow,
            };
            let mut inner = analyze_block(
                &inner_mcx,
                &body.stmts,
                body.tail_expr,
                State::empty(),
                diags,
            );
            // A place tail (`{ () in r }` / `{ () in r.field }`) is the
            // closure's return value but is not otherwise a `record_move` site,
            // so flag it explicitly.
            if let Some(tail) = body.tail_expr
                && place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, tail)
                    .is_some_and(|place| captured_roots.contains(&place.root))
            {
                record_operand_move(&inner_mcx, &mut inner, diags, tail, FreezeReason::Move);
            }

            // THE FREEZE (docs/design/closures.md §"The freeze rule"): a VIEW
            // env holds addresses into this frame, so every place it captures
            // is frozen against destruction for the rest of its lexical
            // extent. Owning kinds freeze nothing — their captures are theirs.
            if holds_views {
                let closure_span = util::expr_span(hir, id);
                for cap in mcx.captures.get(id) {
                    let captured_scope_depth =
                        state.local_depth.get(&cap.key.root).copied().unwrap_or(0);
                    let name = place_display(mcx.cx, &cap.key);
                    state.frozen.entry(cap.key.clone()).or_insert(FreezeInfo {
                        name,
                        captured_scope_depth,
                        closure_span: closure_span.clone(),
                    });
                }
            }

            // Record the capture moves in the ENCLOSING scope so a later use of
            // a moved-into-closure root is a clean use-after-move (E500) instead
            // of slipping past the checker and ICEing in OSSA.
            //
            // VIEW KINDS CAPTURE NOTHING BY VALUE (#177 lockstep, plan D4/D8):
            // a normal/`mutating` closure's env holds ADDRESSES into the frame,
            // so no root is moved and later use stays legal — the place is
            // merely frozen against DESTRUCTION (the freeze rule, Phase F).
            // This must stay in lockstep with the MIR view-tier lowering, which
            // emits no `Take` for a view capture: removing one without the
            // other reopens the "consumed more than once" OSSA ICE.
            if !holds_views {
                for place in captured_moves {
                    // An owning capture moves the place INTO the closure, so it
                    // must still be live here (a capture in a loop body sees the
                    // previous iteration's move through the back-edge state).
                    let prior = state
                        .moves
                        .get(&place)
                        .or_else(|| state.moves.get(&PlaceKey::whole(place.root)))
                        .copied();
                    if let Some(info) = prior
                        && state.reported.insert(place.root)
                    {
                        let name = hir.locals[place.root].name.clone();
                        let span = util::expr_span(hir, id);
                        emit_move_diagnostic(mcx.cx, diags, info, id, span, &name);
                    }
                    record_move(mcx, &mut state, diags, place, id, FreezeReason::Move);
                }
            }
        },

        // ===== Calls — consuming args and consuming receivers move =====
        HirExpr::Call { callee, args, .. } => {
            state = analyze_expr(mcx, *callee, state, false, diags);
            // CALLING a `consuming`-kind closure CONSUMES it (plan D8, E500
            // extension site 1): "the call consumes it, and a second call is an
            // ordinary use-after-move". Recording the move here is what turns
            // the second call into a clean E500 instead of an OSSA
            // "consumed twice" ICE in MIR — the lockstep twin of
            // `lower_indirect_call`'s consuming-callee take.
            if callee_kind_is_consuming(mcx, *callee) || callable_call_consumes(mcx, id) {
                // MIR consumes the whole holder to call a projected
                // `consuming` closure (`(h.f)()`), so the move stays rooted.
                record_operand_move_at(
                    mcx,
                    &mut state,
                    diags,
                    *callee,
                    FreezeReason::Consume,
                    true,
                );
            }
            for arg in args {
                state = analyze_expr(mcx, arg.value, state, false, diags);
            }
            let callee_entity = match &hir.exprs[*callee] {
                HirExpr::Def(entity, _, _) => Some(*entity),
                _ => mcx.cx.typed.resolutions.get(callee).copied(),
            };
            // An *explicit* initializer call (`Pointer(to: r)`) resolves the
            // call id to its Initializer entity, whose params carry real
            // conventions — a plain param borrows (`init(to value: T)` stores
            // `ptr_to(value)`, not `value`), a `consuming` one moves. Route it
            // through the normal consuming-param path so a borrowed operand is
            // not falsely seen as moved.
            let explicit_init = mcx.cx.typed.resolutions.get(&id).copied().filter(|&e| {
                matches!(mcx.cx.query.get::<NodeKind>(e), Some(NodeKind::Initializer))
            });
            if let Some(init) = explicit_init {
                apply_call_moves(mcx, init, args, None, &mut state, diags);
            } else if stores_operands_by_value(mcx, callee_entity, id) {
                // Memberwise struct construction (bare `Struct` callee, no
                // explicit init) or an enum-case payload: each operand is stored
                // by value into the new aggregate, so a non-Copyable place is
                // moved into it (#162). The synthesized constructor's params
                // are always `is_consuming: false`, so the param path can't see
                // this — record the operand moves directly.
                for arg in args {
                    record_stored_operand(mcx, &mut state, diags, arg.value);
                }
            } else if let Some(entity) = callee_entity {
                apply_call_moves(mcx, entity, args, None, &mut state, diags);
            }
            check_call_arg_outlives(
                mcx,
                &mut state,
                diags,
                id,
                explicit_init.or(callee_entity),
                args,
                None,
            );
        },
        HirExpr::MethodCall { receiver, args, .. } => {
            state = analyze_expr(mcx, *receiver, state, false, diags);
            // A function-typed RECEIVER is an indirect call through the value
            // (mir-lower's "function-typed receiver" arm), so the same
            // consumption rule as the `Call` arm applies: calling a
            // `consuming`-kind value consumes it. There is no other member on
            // a one-shot closure — it is `not Copyable` and has no `clone()` —
            // so this can only be that path.
            if callee_kind_is_consuming(mcx, *receiver) {
                // MIR consumes the whole holder to call a projected
                // `consuming` closure (`(h.f)()`), so the move stays rooted.
                record_operand_move_at(
                    mcx,
                    &mut state,
                    diags,
                    *receiver,
                    FreezeReason::Consume,
                    true,
                );
            }
            for arg in args {
                state = analyze_expr(mcx, arg.value, state, false, diags);
            }
            if let Some(&entity) = mcx.cx.typed.resolutions.get(&id) {
                apply_call_moves(mcx, entity, args, Some(*receiver), &mut state, diags);
            }
            check_call_arg_outlives(
                mcx,
                &mut state,
                diags,
                id,
                mcx.cx.typed.resolutions.get(&id).copied(),
                args,
                Some(*receiver),
            );
        },
        HirExpr::ProtocolCall { receiver, args, .. } => {
            state = analyze_expr(mcx, *receiver, state, false, diags);
            // A `for` loop over an Iterator consumes the iterable itself as
            // its iterator — no `iter()` call (mirrors MIR lowering).
            if mcx.cx.typed.direct_iterators.contains(&id) {
                record_operand_move(mcx, &mut state, diags, *receiver, FreezeReason::Move);
            } else {
                for arg in args {
                    state = analyze_expr(mcx, arg.value, state, false, diags);
                }
                if let Some(method_entity) = util::protocol_call_method(mcx.cx, id) {
                    apply_call_moves(mcx, method_entity, args, Some(*receiver), &mut state, diags);
                    check_call_arg_outlives(
                        mcx,
                        &mut state,
                        diags,
                        id,
                        Some(method_entity),
                        args,
                        Some(*receiver),
                    );
                }
            }
        },

        // ===== Pass-throughs =====
        // A stored-field chain is checked as ONE place (`p.b` is usable
        // after `p.a` moved); anything else (`f().a`) analyzes its base.
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
            if place_key_of(mcx.cx.query, mcx.cx.typed, hir, id).is_some() {
                check_place_use(mcx, &mut state, diags, id, is_assign_target);
            } else {
                state = analyze_expr(mcx, *base, state, false, diags);
            }
        },
        // A tuple/array literal stores each element by value — a non-Copyable
        // bare-local element is moved into the aggregate (#162). Record the move
        // right after the read-check so a repeated element (`[r, r]`) still
        // flags the second use.
        HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
            for &e in elements {
                state = analyze_expr(mcx, e, state, false, diags);
                record_stored_operand(mcx, &mut state, diags, e);
            }
        },
        HirExpr::Dict { entries, .. } => {
            for entry in entries {
                state = analyze_expr(mcx, entry.key, state, false, diags);
                state = analyze_expr(mcx, entry.value, state, false, diags);
            }
        },
        HirExpr::ImplicitMember { args, .. } => {
            if let Some(args) = args {
                for arg in args {
                    state = analyze_expr(mcx, arg.value, state, false, diags);
                }
                match mcx
                    .cx
                    .typed
                    .resolutions
                    .get(&id)
                    .map(|&e| (e, mcx.cx.query.get::<NodeKind>(e)))
                {
                    // `.Full(r)` enum case: payload stored by value → operands
                    // move (#162).
                    Some((_, Some(NodeKind::EnumCase))) => {
                        for arg in args {
                            record_stored_operand(mcx, &mut state, diags, arg.value);
                        }
                    },
                    // `.init(…)` explicit initializer: respect param conventions.
                    Some((init, Some(NodeKind::Initializer))) => {
                        apply_call_moves(mcx, init, args, None, &mut state, diags);
                    },
                    _ => {},
                }
            }
        },

        // Leaves
        HirExpr::Literal { .. }
        | HirExpr::Def(..)
        | HirExpr::TypeRef { .. }
        | HirExpr::OverloadSet { .. }
        | HirExpr::Error { .. } => {},

        // Sugar wrapper: analyze the inner desugared expression transparently.
        HirExpr::Sugar { inner, .. } => {
            state = analyze_expr(mcx, *inner, state, is_assign_target, diags);
        },
    }

    // Leaf divergence: any Never-typed expr diverges. The `Loop` carve-out that
    // used to guard this is gone — the `Loop` arm returns early, so a loop can
    // no longer reach here at all (G12).
    if let Some(ResolvedTy::Never) = mcx.cx.typed.expr_types.get(&id) {
        state.diverged = true;
    }

    state
}

// ===== Move-trigger helpers =====

/// Apply the move effects of a call: the consuming receiver (if any) and each
/// consuming argument move their effective MIR places.
fn apply_call_moves(
    mcx: &MoveCtx<'_>,
    callee: Entity,
    args: &[HirCallArg],
    receiver: Option<HirExprId>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(callable) = mcx.cx.query.get::<Callable>(callee) else {
        return;
    };

    // A `consuming self` receiver takes ownership exactly like a `consuming`
    // argument — same funnel, so `r.take()` and `sink(r)` agree (including the
    // freeze consult for a PROJECTED receiver, which `rhs_local` cannot see).
    if let (Some(recv_id), Some(ReceiverKind::Consuming)) = (receiver, callable.receiver.as_ref()) {
        record_operand_move(mcx, state, diags, recv_id, FreezeReason::Consume);
    }

    check_consumed_while_lent(mcx, callable, args, receiver, diags);
    for (arg, param) in args.iter().zip(arg_params(callable, args)) {
        if !param.is_some_and(|p| p.is_consuming) {
            continue;
        }
        record_operand_move(mcx, state, diags, arg.value, FreezeReason::Consume);
    }
}

/// The parameter each argument fills.
fn arg_params<'a>(callable: &'a Callable, args: &[HirCallArg]) -> Vec<Option<&'a AstParam>> {
    let args: Vec<BindArg> = args.iter().map(BindArg::from).collect();
    callable.arg_params(&args)
}

/// The first struct along `place`'s field path that declares a `deinit`.
/// Moving a field out of such a struct would take the struct apart without
/// running its `deinit`.
fn deinit_owner_on_path(mcx: &MoveCtx<'_>, place: &PlaceKey) -> Option<Entity> {
    place.path.iter().find_map(|elem| {
        let ProjElem::Field(field) = elem else {
            return None;
        };
        let owner = mcx.cx.query.parent_of(*field)?;
        // The type's own deinit takes `self` apart; that is its job.
        let in_own_deinit = mcx.cx.query.get::<NodeKind>(mcx.cx.entity) == Some(&NodeKind::Deinit)
            && mcx.cx.query.parent_of(mcx.cx.entity) == Some(owner);
        (!in_own_deinit
            && !util::children_of_kind(mcx.cx.query, owner, NodeKind::Deinit).is_empty())
        .then_some(owner)
    })
}

/// E511 check for an expression consumed by value (returned, bound,
/// assigned, or passed `consuming`): a non-Copyable field projection out of
/// a struct with a `deinit`. Checked on the expression's own place, since
/// the move itself is recorded on the whole root (`effective_move_place`).
fn check_field_move_out(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    expr: HirExprId,
) {
    let Some(place) = place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, expr) else {
        return;
    };
    if place.is_whole() || !expr_is_non_copyable(mcx, expr) {
        return;
    }
    if let Some(owner) = deinit_owner_on_path(mcx, &place)
        && state.reported.insert(place.root)
    {
        let span = util::expr_span(mcx.cx.hir, expr);
        diags.push(field_move_out_of_deinit_type(mcx, owner, span));
    }
}

/// E511: moving a field out of a value whose type has a `deinit`.
fn field_move_out_of_deinit_type(
    mcx: &MoveCtx<'_>,
    owner: Entity,
    span: kestrel_span::Span,
) -> AnalyzeDiagnostic {
    let ty = util::entity_name(mcx.cx.query, owner);
    AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[7].id,
        severity: DESCRIPTORS[7].default_severity,
        message: format!("cannot move a field out of '{ty}', which has a deinit"),
        labels: vec![DiagLabel {
            span,
            message: "field moved out here".into(),
            is_primary: true,
        }],
        notes: vec![format!(
            "moving a field out would skip '{ty}'s deinit; borrow or copy the field instead"
        )],
    }
}

/// E510: one call both borrows a non-Copyable value (a borrowing or
/// `mutating` argument, or a non-consuming receiver) and consumes it
/// (`f(x, x)` with `f(mutating a: R, consuming b: R)`). The borrow is live for
/// the whole call, so the move would leave it dangling.
fn check_consumed_while_lent(
    mcx: &MoveCtx<'_>,
    callable: &Callable,
    args: &[HirCallArg],
    receiver: Option<HirExprId>,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let hir = mcx.cx.hir;
    let params = arg_params(callable, args);
    let consuming = |i: usize| params[i].is_some_and(|p| p.is_consuming);
    let mut lent: Vec<LocalId> = args
        .iter()
        .enumerate()
        .filter(|&(i, _)| !consuming(i))
        .filter_map(|(_, a)| place_root(hir, a.value))
        .collect();
    if !matches!(callable.receiver, Some(ReceiverKind::Consuming)) {
        lent.extend(receiver.and_then(|r| place_root(hir, r)));
    }
    for (i, arg) in args.iter().enumerate() {
        if !consuming(i) || !expr_is_non_copyable(mcx, arg.value) {
            continue;
        }
        let Some(root) = place_root(hir, arg.value).filter(|r| lent.contains(r)) else {
            continue;
        };
        let name = hir.locals[root].name.clone();
        diags.push(AnalyzeDiagnostic {
            descriptor_id: DESCRIPTORS[6].id,
            severity: DESCRIPTORS[6].default_severity,
            message: format!("cannot consume '{name}' while the same call borrows it"),
            labels: vec![DiagLabel {
                span: util::expr_span(hir, arg.value),
                message: "consumed here".into(),
                is_primary: true,
            }],
            notes: vec![format!(
                "another argument of this call borrows '{name}' for the whole call"
            )],
        });
    }
}

/// Whether a `Call` constructs an aggregate that stores each operand BY VALUE —
/// memberwise struct construction or an enum-case payload — so a non-Copyable
/// bare-local operand is moved into the result (#162). Explicit initializers are
/// handled separately (their params carry real borrow/consuming conventions);
/// they are excluded here. The two shapes that reach this:
///   - memberwise construction: the callee names the bare `Struct`, with no
///     resolution on the call id (the synthesized init isn't recorded);
///   - an enum case: the callee (or call id) resolves to the `EnumCase` entity,
///     whose synthesized payload params are always non-consuming.
fn stores_operands_by_value(
    mcx: &MoveCtx<'_>,
    callee_entity: Option<Entity>,
    call_id: HirExprId,
) -> bool {
    if mcx
        .cx
        .typed
        .resolutions
        .get(&call_id)
        .is_some_and(|&e| matches!(mcx.cx.query.get::<NodeKind>(e), Some(NodeKind::EnumCase)))
    {
        return true;
    }
    matches!(
        callee_entity.and_then(|e| mcx.cx.query.get::<NodeKind>(e)),
        Some(NodeKind::Struct | NodeKind::EnumCase)
    )
}

/// Record the move of an aggregate/consuming operand when it resolves to a
/// non-Copyable place.
fn record_operand_move(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    operand: HirExprId,
    reason: FreezeReason,
) {
    record_operand_move_at(mcx, state, diags, operand, reason, false);
}

/// An operand stored in an aggregate moves into it, unless it fills a `&T`
/// slot, which borrows it.
fn record_stored_operand(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    operand: HirExprId,
) {
    if !mcx.cx.typed.ref_slot_values.contains(&operand) {
        record_operand_move(mcx, state, diags, operand, FreezeReason::Move);
    }
}

/// An if/match/block result is an owned value: a projection tail (`if c
/// { p.a } else { … }`) moves out of its root, as MIR lowers it. A bare
/// local tail keeps its historical treatment (moved by the consumer).
fn record_tail_move(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    tail: Option<HirExprId>,
) {
    let Some(tail) = tail else {
        return;
    };
    if place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, tail).is_some_and(|p| !p.is_whole()) {
        record_operand_move(mcx, state, diags, tail, FreezeReason::Move);
    }
}

/// `record_operand_move`, optionally widening the move to the operand's
/// whole root. A field move is a partial move (docs/design/partial-moves.md):
/// MIR takes just that field. `widen_to_root` is for the sites MIR still
/// realizes by consuming the whole root — a by-value `match` scrutinee and an
/// owning closure's projected capture — kept in lockstep with MIR.
fn record_operand_move_at(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    operand: HirExprId,
    reason: FreezeReason,
    widen_to_root: bool,
) {
    check_field_move_out(mcx, state, diags, operand);
    let Some(place) = place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, operand) else {
        return;
    };
    if !expr_is_non_copyable(mcx, operand) {
        return;
    }
    let place = if widen_to_root {
        PlaceKey::whole(place.root)
    } else {
        place
    };
    record_move(mcx, state, diags, place, operand, reason);
}

/// A read (or, with `is_assign_target`, a write) of the place `expr` names,
/// against every recorded move of the same root:
/// - a moved place containing it (`p` moved, read `p.a`; or `p.a` itself):
///   use after move;
/// - a moved place inside it (`p.a` moved, read `p`): use of a partially
///   moved value.
///
/// Writing a moved place is reinitialization (fine), but writing INTO a moved
/// place (`p.a.x = …` after moving `p.a`) has no storage to land in.
fn check_place_use(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    expr: HirExprId,
    is_assign_target: bool,
) {
    let Some(used) = place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, expr) else {
        return;
    };
    let span = util::expr_span(mcx.cx.hir, expr);
    // Containing (or equal) moves first: that is the plain use-after-move.
    let containing = state
        .moves
        .iter()
        .filter(|(m, _)| {
            m.is_prefix_of(&used) && (!is_assign_target || m.path.len() < used.path.len())
        })
        .min_by_key(|(m, _)| m.path.len())
        .map(|(m, info)| (m.clone(), *info));
    if let Some((moved, info)) = containing {
        if state.reported.insert(used.root) {
            let name = place_display(mcx.cx, &moved);
            emit_move_diagnostic(mcx.cx, diags, info, expr, span, &name);
        }
        return;
    }
    if is_assign_target {
        return;
    }
    let inside = state
        .moves
        .iter()
        .filter(|(m, _)| used.is_prefix_of(m) && m.path.len() > used.path.len())
        .min_by_key(|(m, _)| m.path.len())
        .map(|(m, info)| (m.clone(), *info));
    if let Some((moved, info)) = inside
        && state.reported.insert(used.root)
    {
        diags.push(partially_moved_use(mcx.cx, &used, &moved, info, span));
    }
}

/// E500/E501 for a use of a place one of whose parts was moved out.
fn partially_moved_use(
    cx: &BodyContext<'_>,
    used: &PlaceKey,
    moved: &PlaceKey,
    info: MoveInfo,
    use_span: kestrel_span::Span,
) -> AnalyzeDiagnostic {
    let used_name = place_display(cx, used);
    let moved_name = place_display(cx, moved);
    let (d, message, moved_label) = match info.kind {
        MoveKind::Definite => (
            &DESCRIPTORS[0],
            format!("use of partially moved value '{used_name}'"),
            format!("'{moved_name}' moved here"),
        ),
        MoveKind::Maybe => (
            &DESCRIPTORS[1],
            format!("value '{used_name}' may have been partially moved"),
            format!("'{moved_name}' potentially moved here"),
        ),
    };
    AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message,
        labels: vec![
            DiagLabel {
                span: use_span,
                message: "used here as a whole".into(),
                is_primary: true,
            },
            DiagLabel {
                span: util::expr_span(cx.hir, info.site),
                message: moved_label,
                is_primary: false,
            },
        ],
        notes: vec![format!(
            "'{moved_name}' was moved out; use the remaining fields individually, or \
             reassign '{moved_name}' first"
        )],
    }
}

// ===== Move-out-of-borrow (S1) =====

/// Precompute every local that is bound by a pattern whose scrutinee is a
/// *borrowed* place. Moving such a binding is a move-out-of-borrow error. The
/// property is static, so one pass over the expression arena suffices.
fn compute_borrow_bound(cx: &BodyContext<'_>) -> HashSet<LocalId> {
    let mut set = HashSet::new();
    for (_, expr) in cx.hir.exprs.iter() {
        if let HirExpr::Match {
            scrutinee, arms, ..
        } = expr
            && !scrutinee_root_is_owned(cx, *scrutinee)
        {
            for arm in arms {
                collect_pattern_bindings(cx.hir, arm.pattern, &mut set);
            }
        }
    }
    set
}

/// True if the matched expression denotes a value this function *owns* (and may
/// therefore move payloads out of). A field/tuple projection inherits its
/// base's ownership; calls/literals produce owned temporaries; a bare local is
/// owned unless it is a borrowed/`mutating` parameter. Conservative: anything
/// uncertain reads as owned so we never reject a valid program.
fn scrutinee_root_is_owned(cx: &BodyContext<'_>, expr: HirExprId) -> bool {
    match &cx.hir.exprs[expr] {
        HirExpr::Local(local, _) => local_is_owned_place(cx, *local),
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
            scrutinee_root_is_owned(cx, *base)
        },
        HirExpr::Sugar { inner, .. } => scrutinee_root_is_owned(cx, *inner),
        _ => true,
    }
}

/// Whether a local names an owned place. A `let`/`var` local is owned; a
/// parameter is owned only if declared `consuming` (`self` only if the receiver
/// is `consuming`). Plain and `mutating` parameters are borrows.
fn local_is_owned_place(cx: &BodyContext<'_>, local: LocalId) -> bool {
    if !cx.hir.params.contains(&local) {
        return true; // a `let`/`var` local — owned
    }
    let Some(callable) = cx.query.get::<Callable>(cx.entity) else {
        return true; // can't determine the convention — stay permissive
    };
    let name = cx.hir.locals[local].name.as_str();
    if name == "self" {
        // Only a written `consuming` receiver owns `self`. A plain method that
        // witnesses a `consuming` requirement still BORROWS (a weaker demand):
        // mono borrows the caller's value for the call and releases it after
        // (`witness_borrowed_args`), so moving a payload out would alias it.
        return matches!(callable.receiver, Some(ReceiverKind::Consuming));
    }
    match callable.params.iter().find(|p| p.name == name) {
        Some(p) => p.is_consuming,
        None => true,
    }
}

/// Collect every local introduced *within* `block` — `let` bindings and pattern
/// bindings (match arms, desugared while-let / for) — recursing through nested
/// control flow but stopping at closures (their own scope). Used to exclude
/// per-iteration fresh bindings from loop back-edge re-use seeding (#163).
fn collect_block_bound_locals(hir: &HirBody, block: &HirBlock, out: &mut HashSet<LocalId>) {
    for &sid in &block.stmts {
        match &hir.stmts[sid] {
            HirStmt::Let { local, value, .. } => {
                out.insert(*local);
                if let Some(v) = value {
                    collect_expr_bound_locals(hir, *v, out);
                }
            },
            HirStmt::Expr { expr, .. } => collect_expr_bound_locals(hir, *expr, out),
            HirStmt::Deinit { .. } => {},
        }
    }
    if let Some(t) = block.tail_expr {
        collect_expr_bound_locals(hir, t, out);
    }
}

/// Recurse through an expression collecting bindings introduced under it (see
/// [`collect_block_bound_locals`]). Walks every sub-expression so a `match`
/// nested in any position (e.g. a call argument) still contributes its arm
/// bindings; stops at closure boundaries.
fn collect_expr_bound_locals(hir: &HirBody, id: HirExprId, out: &mut HashSet<LocalId>) {
    match &hir.exprs[id] {
        HirExpr::If {
            condition,
            then_body,
            else_body,
            ..
        } => {
            collect_expr_bound_locals(hir, *condition, out);
            collect_block_bound_locals(hir, then_body, out);
            if let Some(e) = else_body {
                collect_block_bound_locals(hir, e, out);
            }
        },
        HirExpr::Match {
            scrutinee, arms, ..
        } => {
            collect_expr_bound_locals(hir, *scrutinee, out);
            for arm in arms {
                collect_pattern_bindings(hir, arm.pattern, out);
                if let Some(g) = arm.guard {
                    collect_expr_bound_locals(hir, g, out);
                }
                collect_expr_bound_locals(hir, arm.body, out);
            }
        },
        HirExpr::Loop { body, .. } | HirExpr::Block { body, .. } => {
            collect_block_bound_locals(hir, body, out)
        },
        HirExpr::Sugar { inner, .. }
        | HirExpr::Borrow { inner, .. }
        | HirExpr::TakePayload { expr: inner, .. } => collect_expr_bound_locals(hir, *inner, out),
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
            collect_expr_bound_locals(hir, *base, out)
        },
        HirExpr::Assign { target, value, .. } => {
            collect_expr_bound_locals(hir, *target, out);
            collect_expr_bound_locals(hir, *value, out);
        },
        HirExpr::Return { value, .. } => {
            if let Some(v) = value {
                collect_expr_bound_locals(hir, *v, out);
            }
        },
        HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
            for &e in elements {
                collect_expr_bound_locals(hir, e, out);
            }
        },
        HirExpr::Dict { entries, .. } => {
            for entry in entries {
                collect_expr_bound_locals(hir, entry.key, out);
                collect_expr_bound_locals(hir, entry.value, out);
            }
        },
        HirExpr::Call { callee, args, .. } => {
            collect_expr_bound_locals(hir, *callee, out);
            for arg in args {
                collect_expr_bound_locals(hir, arg.value, out);
            }
        },
        HirExpr::MethodCall { receiver, args, .. } => {
            collect_expr_bound_locals(hir, *receiver, out);
            for arg in args {
                collect_expr_bound_locals(hir, arg.value, out);
            }
        },
        HirExpr::ProtocolCall { receiver, args, .. } => {
            collect_expr_bound_locals(hir, *receiver, out);
            for arg in args {
                collect_expr_bound_locals(hir, arg.value, out);
            }
        },
        HirExpr::ImplicitMember { args, .. } => {
            if let Some(args) = args {
                for arg in args {
                    collect_expr_bound_locals(hir, arg.value, out);
                }
            }
        },
        // Closures introduce a separate scope; leaves bind nothing.
        HirExpr::Closure { .. }
        | HirExpr::Local(..)
        | HirExpr::Literal { .. }
        | HirExpr::Def(..)
        | HirExpr::TypeRef { .. }
        | HirExpr::OverloadSet { .. }
        | HirExpr::Break { .. }
        | HirExpr::Continue { .. }
        | HirExpr::Error { .. } => {},
    }
}

/// Collect every binding local introduced by a pattern (recursing through
/// tuple/variant/struct/array/or/at sub-patterns) into `out`.
/// Whether `pat` binds a non-copyable value by value (not `&`), which moves it
/// out of the matched value.
fn pattern_binds_non_copyable_by_value(mcx: &MoveCtx<'_>, pat: HirPatId) -> bool {
    let mut bound = HashSet::new();
    collect_pattern_bindings(mcx.cx.hir, pat, &mut bound);
    let by_ref = by_ref_bindings(mcx.cx.hir, pat);
    bound
        .into_iter()
        .any(|local| !by_ref.contains(&local) && local_is_non_copyable(mcx, local))
}

/// Whether a match scrutinee is a place this body owns (not a borrowed or
/// `mutating` parameter, whose bindings are borrow-bound instead).
fn scrutinee_is_owned(mcx: &MoveCtx<'_>, scrutinee: HirExprId) -> bool {
    place_key_of(mcx.cx.query, mcx.cx.typed, mcx.cx.hir, scrutinee)
        .is_some_and(|place| local_is_owned_place(mcx.cx, place.root))
}

/// The bindings in `pat` written `&name` (borrowing, never moving).
fn by_ref_bindings(hir: &HirBody, pat: HirPatId) -> HashSet<LocalId> {
    let mut all = HashSet::new();
    collect_pattern_bindings(hir, pat, &mut all);
    all.into_iter()
        .filter(|&local| {
            hir.pats.iter().any(|(_, p)| {
                matches!(p, HirPat::Binding { local: l, by_ref: Some(_), .. } if *l == local)
            })
        })
        .collect()
}

fn collect_pattern_bindings(hir: &HirBody, pat: HirPatId, out: &mut HashSet<LocalId>) {
    match &hir.pats[pat] {
        HirPat::Binding { local, .. } => {
            out.insert(*local);
        },
        HirPat::At {
            binding,
            subpattern,
            ..
        } => {
            out.insert(*binding);
            collect_pattern_bindings(hir, *subpattern, out);
        },
        HirPat::TypeTest { binding, sub, .. } => {
            out.extend(*binding);
            collect_pattern_bindings(hir, *sub, out);
        },
        HirPat::Tuple { prefix, suffix, .. } => {
            for &p in prefix.iter().chain(suffix) {
                collect_pattern_bindings(hir, p, out);
            }
        },
        HirPat::Array {
            prefix,
            rest,
            suffix,
            ..
        } => {
            for &p in prefix.iter().chain(suffix) {
                collect_pattern_bindings(hir, p, out);
            }
            if let Some(Some(local)) = rest {
                out.insert(*local);
            }
        },
        HirPat::Variant { args, .. } | HirPat::ImplicitVariant { args, .. } => {
            for arg in args {
                collect_pattern_bindings(hir, arg.pattern, out);
            }
        },
        HirPat::Struct { fields, .. } => {
            for field in fields {
                if let Some(p) = field.pattern {
                    collect_pattern_bindings(hir, p, out);
                }
            }
        },
        HirPat::Or { alternatives, .. } => {
            for &p in alternatives {
                collect_pattern_bindings(hir, p, out);
            }
        },
        HirPat::Wildcard { .. }
        | HirPat::Literal { .. }
        | HirPat::Range { .. }
        | HirPat::Error { .. } => {},
    }
}

/// Record that `place` is moved at `site`. If its root is a pattern binding in
/// a borrowed scrutinee, the move is illegal — emit E503 (move-out-of-borrow)
/// rather than just tracking it.
///
/// THE FREEZE RULE'S single move-side consult lives at the top: destroying a
/// place a live view-kind closure captures is E507, and it pre-empts the
/// E506/E503 wordings (which would blame the wrong thing).
fn record_move(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    place: PlaceKey,
    site: HirExprId,
    reason: FreezeReason,
) {
    let root = place.root;
    let span = util::expr_span(mcx.cx.hir, site);
    if check_freeze(state, diags, &place, span.clone(), reason)
        || check_ref_carriers(mcx, state, diags, &place, span)
    {
        // Still record the move so downstream reads stay consistent; the
        // freeze diagnostic is the one this site earns.
        state.moves.insert(
            place,
            MoveInfo {
                kind: MoveKind::Definite,
                site,
            },
        );
        return;
    }
    if mcx.captured_borrow.contains(&root) {
        // Moving a captured non-Copyable value OUT of a closure body (#177):
        // the closure owns the single value and may be called more than once,
        // so returning/consuming it would duplicate it (double-deinit). Borrow
        // it instead. Distinct from E503 (move-out-of-borrowed-scrutinee).
        if state.reported.insert(root) {
            let name = mcx.cx.hir.locals[root].name.clone();
            let span = util::expr_span(mcx.cx.hir, site);
            diags.push(AnalyzeDiagnostic {
                descriptor_id: DESCRIPTORS[3].id,
                severity: DESCRIPTORS[3].default_severity,
                message: format!("cannot move captured value '{name}' out of a closure"),
                labels: vec![DiagLabel {
                    span,
                    message: "non-copyable captured value moved out here".into(),
                    is_primary: true,
                }],
                notes: vec![
                    "a closure may be called more than once but owns a single \
                     non-copyable value; borrow the captured value instead of \
                     returning or consuming it"
                        .into(),
                ],
            });
        }
    } else if is_unowned_param(mcx.cx, root)
        && !is_mutating_param(mcx.cx, root)
        && !is_consuming_closure_local(mcx, root)
        && state.reported.insert(root)
    {
        diags.push(unowned_param_move(
            mcx.cx,
            root,
            util::expr_span(mcx.cx.hir, site),
            "move",
        ));
    } else if mcx.borrow_bound.contains(&root) && state.reported.insert(root) {
        let name = mcx.cx.hir.locals[root].name.clone();
        let span = util::expr_span(mcx.cx.hir, site);
        diags.push(AnalyzeDiagnostic {
            descriptor_id: DESCRIPTORS[2].id,
            severity: DESCRIPTORS[2].default_severity,
            message: format!("cannot move '{name}' out of a borrowed value"),
            labels: vec![DiagLabel {
                span,
                message: "cannot move a non-copyable value out of a borrow".into(),
                is_primary: true,
            }],
            notes: vec![
                "the matched value is borrowed; make the scrutinee owned (e.g. a \
                 `consuming` parameter) to move its contents"
                    .into(),
            ],
        });
    }
    state.moves.insert(
        place,
        MoveInfo {
            kind: MoveKind::Definite,
            site,
        },
    );
}

// ===== The freeze rule (E507) =====

/// Render a captured place for a diagnostic: `r`, `r.v`, `p.a`, `t.0`.
fn place_display(cx: &BodyContext<'_>, place: &PlaceKey) -> String {
    use kestrel_ast_builder::Name;
    let mut out = cx.hir.locals[place.root].name.to_string();
    for elem in &place.path {
        out.push('.');
        match elem {
            ProjElem::Field(entity) => match cx.query.get::<Name>(*entity) {
                Some(name) => out.push_str(&name.0),
                None => out.push('_'),
            },
            ProjElem::TupleIndex(index) => out.push_str(&index.to_string()),
        }
    }
    out
}

/// The frozen entry OVERLAPPING `place`, if any. Overlap is prefix-containment
/// in either direction: destroying the whole of `p` kills a view of `p.a`, and
/// destroying `p.b` kills a view of `p` (the nested-closure `force_whole`
/// collapse is exactly this case).
fn frozen_overlap(state: &State, place: &PlaceKey) -> Option<(PlaceKey, FreezeInfo)> {
    state
        .frozen
        .iter()
        .find(|(frozen, _)| frozen.is_prefix_of(place) || place.is_prefix_of(frozen))
        .map(|(k, v)| (k.clone(), v.clone()))
}

/// Consult the freeze set for a place about to be destroyed. Returns true when
/// a violation was found (whether or not this call emitted it — one diagnostic
/// per viewed root per body).
fn check_freeze(
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    place: &PlaceKey,
    span: kestrel_span::Span,
    reason: FreezeReason,
) -> bool {
    let Some((frozen, info)) = frozen_overlap(state, place) else {
        return false;
    };
    if state.freeze_reported.insert(frozen.root) {
        diags.push(freeze_diagnostic(&info, span, reason));
    }
    true
}

/// E498, carried form: `place` is about to be destroyed (moved, consumed or
/// `deinit`ed) while a live binding carries a reference into it inside an
/// aggregate — `let w = Walk(bag: &bag); sink(bag)`. Returns true when a
/// violation was found (one diagnostic per referent root per body).
///
/// The carrier stays live to the end of its lexical extent, like a view
/// closure under the freeze rule, unless it was moved away first. A binding
/// whose own type is a reference (`let r = &x`) is skipped: that bare form is
/// MIR's E498, which ends the borrow at the binding's last mention. So is one
/// whose type is `Static`, which cannot hold a reference at all.
fn check_ref_carriers(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    place: &PlaceKey,
    span: kestrel_span::Span,
) -> bool {
    let cx = mcx.cx;
    let hit = state.carriers.iter().find_map(|(&carrier, places)| {
        // A `Static` carrier (`let n = r.id`) holds no reference, whatever
        // it was computed from.
        let holds_no_ref = match cx.typed.local_types.get(&carrier) {
            Some(ResolvedTy::Ref { .. }) => true,
            Some(ty) => crate::staticness::resolved_ty_is_static(cx.query, ty, cx.entity, cx.root),
            None => false,
        };
        if carrier == place.root
            || holds_no_ref
            || state
                .moves
                .get(&PlaceKey::whole(carrier))
                .is_some_and(|m| matches!(m.kind, MoveKind::Definite))
        {
            return None;
        }
        places
            .iter()
            .find(|p| p.is_prefix_of(place) || place.is_prefix_of(p))
            .map(|p| (carrier, p.clone()))
    });
    let Some((carrier, referent)) = hit else {
        return false;
    };
    if !state.freeze_reported.insert(referent.root) {
        return true;
    }
    let name = place_display(mcx.cx, &referent);
    let carrier_name = mcx.cx.hir.locals[carrier].name.clone();
    let mut labels = vec![DiagLabel {
        span,
        message: "consumed here".into(),
        is_primary: true,
    }];
    labels.push(DiagLabel {
        span: mcx.cx.hir.locals[carrier].span.clone(),
        message: format!("'{carrier_name}' carries a reference to '{name}' and is still live"),
        is_primary: false,
    });
    let d = descriptor("E498");
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!("cannot consume '{name}' while a reference into it is live"),
        labels,
        notes: vec![format!(
            "'{carrier_name}' holds a reference into '{name}' until the end of its scope; \
             consuming '{name}' here would leave that reference dangling"
        )],
    });
    true
}

/// E513: `value` carries a reference (or a view closure) into the storage of
/// the very binding `target` writes into — `self.r = .Some(&self.n)`. The
/// stored reference names the binding's CURRENT address, so the first move or
/// copy of the binding leaves it pointing at the old storage.
fn check_self_referential_store(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    target: HirExprId,
    carried: &[PlaceKey],
    site: HirExprId,
) {
    let hir = mcx.cx.hir;
    // Only a write INTO a binding (`f.r = …`) stores beside the referent; a
    // whole reassignment `f = …` replaces it, which the freeze rule owns.
    if matches!(hir.exprs[target], HirExpr::Local(..)) {
        return;
    }
    if let Some(root) = assigned_root(hir, target) {
        report_self_reference(mcx, state, diags, root, carried, site);
    }
}

/// E513 if `carried` refers into `root`, which `site` is being stored in.
fn report_self_reference(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    root: LocalId,
    carried: &[PlaceKey],
    site: HirExprId,
) {
    let hir = mcx.cx.hir;
    let Some(referent) = carried.iter().find(|p| p.root == root) else {
        return;
    };
    if !state.freeze_reported.insert(root) {
        return;
    }
    let name = mcx.cx.hir.locals[root].name.clone();
    let referent = place_display(mcx.cx, referent);
    let d = descriptor("E513");
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!("cannot store a reference to '{referent}' inside '{name}' itself"),
        labels: vec![DiagLabel {
            span: util::expr_span(hir, site),
            message: format!("this value carries a reference into '{name}'"),
            is_primary: true,
        }],
        notes: vec![
            format!(
                "the reference points at '{name}''s current storage; moving or copying '{name}' \
                 would leave it dangling"
            ),
            "store an index or a `Pointer` into heap storage the value owns instead".into(),
        ],
    });
}

/// The place whose STORAGE `&inner` points into. `None` when the chain reads
/// through a reference (the referent is owned by whatever that reference
/// borrows, not by this root). A ref-returning call or subscript
/// (`&self.buf(0)`) is conservatively rooted at its receiver: the result may
/// point into it.
fn borrowed_storage_place(mcx: &MoveCtx<'_>, inner: HirExprId) -> Option<PlaceKey> {
    let hir = mcx.cx.hir;
    let typed = mcx.cx.typed;
    let is_ref = |e: HirExprId| matches!(typed.expr_types.get(&e), Some(ResolvedTy::Ref { .. }));
    // Every base along the place chain must be owned storage, not a ref.
    let mut cur = inner;
    loop {
        match &hir.exprs[cur] {
            HirExpr::Local(local, _) => {
                if matches!(typed.local_types.get(local), Some(ResolvedTy::Ref { .. })) {
                    return None;
                }
                break;
            },
            // What a `&T` field refers to is stored elsewhere.
            HirExpr::Field { .. } if util::stored_ref_field_base(mcx.cx, cur).is_some() => {
                return None;
            },
            HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
                if is_ref(*base) {
                    return None;
                }
                // A property that lends (`xs.first`) may point into its base.
                if is_ref(cur) {
                    return borrowed_storage_place(mcx, *base);
                }
                cur = *base;
            },
            HirExpr::Sugar { inner, .. } => cur = *inner,
            HirExpr::Call { callee, .. } => return borrowed_storage_place(mcx, *callee),
            HirExpr::MethodCall { receiver, .. } => {
                return borrowed_storage_place(mcx, *receiver);
            },
            _ => return None,
        }
    }
    place_key_of(mcx.cx.query, typed, hir, inner)
}

/// The outlives half of the rule: storing a value that CARRIES a view into a
/// binding whose scope is shallower than the viewed place's is rejected even
/// though nothing is moved or destroyed — the binding simply outlives the
/// storage it points at.
fn check_outlives(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    carried: &[PlaceKey],
    dest_depth: usize,
    site: HirExprId,
) {
    let span = util::expr_span(mcx.cx.hir, site);
    for place in carried {
        let Some(info) = state.frozen.get(place).cloned() else {
            // Not a view-closure freeze: a reference to `place`. It dangles
            // once `place`'s binding goes out of scope.
            let referent_depth = state.local_depth.get(&place.root).copied().unwrap_or(0);
            if referent_depth > dest_depth && state.freeze_reported.insert(place.root) {
                let name = &mcx.cx.hir.locals[place.root].name;
                diags.push(stored_reference_diag(
                    mcx,
                    site,
                    &format!("'{name}'"),
                    format!(
                        "'{name}' goes out of scope before the destination does, so the \
                         reference would dangle"
                    ),
                    None,
                ));
            }
            continue;
        };
        if info.captured_scope_depth <= dest_depth {
            continue;
        }
        if state.freeze_reported.insert(place.root) {
            diags.push(freeze_diagnostic(
                &info,
                span.clone(),
                FreezeReason::Outlives,
            ));
        }
    }
}

/// CALL-ARG propagation point (plan D8 lists it alongside Let/Assign). A call
/// exposes exactly one lexical destination the caller can name: a place the
/// callee may WRITE. Storing a view-carrying argument into one that outlives
/// the viewed place is the same dangle as `g = { r.v }`, only spelled through
/// a method — `fns.append({ i * 10 })` inside a loop is the design's own
/// Array-accumulation edge case.
///
/// Destinations are the `mutating` receiver and every `mutating` (non-
/// `consuming`) argument. EXEMPT: an argument whose PARAMETER TYPE is spelled
/// as a function type. A signature that names a function type takes the
/// closure to CALL it (`forEach(_ f: (T) -> ())`, `sort(by:)`) and the callee
/// frame is strictly deeper, so nothing can outlive anything; a slot typed by
/// anything else — a generic `T`, an opaque type, a field type — is a
/// CONTAINER the value comes to rest in. That split is what keeps
/// `iter.forEach { local }` legal while `array.append({ local })` is not, and
/// it is the reason this check needs the callee's declared signature rather
/// than the argument's settled type (both are function types).
fn check_call_arg_outlives(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    call: HirExprId,
    callee: Option<Entity>,
    args: &[HirCallArg],
    receiver: Option<HirExprId>,
) {
    let Some(callable) = callee.and_then(|e| mcx.cx.query.get::<Callable>(e)) else {
        return;
    };
    let params = arg_params(callable, args);
    let writable = |p: &&AstParam| p.is_mut && !p.is_consuming;
    let dests: Vec<HirExprId> = receiver
        .filter(|_| matches!(callable.receiver, Some(ReceiverKind::Mutating)))
        .into_iter()
        .chain(
            args.iter()
                .zip(&params)
                .filter(|(_, p)| p.as_ref().is_some_and(writable))
                .map(|(a, _)| a.value),
        )
        .collect();
    for &dest in &dests {
        let Some(root) = place_root(mcx.cx.hir, dest) else {
            continue;
        };
        for (arg, param) in args.iter().zip(&params) {
            if arg.value == dest
                || param.is_some_and(|p| matches!(p.ty, Some(AstType::Function { .. })))
            {
                continue;
            }
            // Only a destination whose type can hold the argument's type is
            // where it may come to rest (`r.read(into: rest.mutatingSlice(0..))`
            // on a plain struct `r` stores nothing).
            //
            // An argument passed as what it points at (`s.bytes` for a
            // `&Slice[UInt8]`) hands over a reference, never itself.
            let mut carried = Carried::default();
            let passed_whole = !mcx.cx.typed.arg_indirection_peels.contains_key(&arg.value);
            if passed_whole && dest_may_hold(mcx, dest, arg.value) {
                collect_carried(mcx, state, arg.value, &mut carried);
            }
            // A `&T` parameter also hands over the argument's own place. The
            // callee can't keep one lent as a plain `T` (`check_stored`).
            if param.is_some_and(|p| p.by_ref)
                && dest_may_refer_to(mcx, dest, arg.value)
                && keeps_param(mcx, callee, callable, *param)
            {
                let mut lent = Carried::default();
                collect_lent(mcx, state, arg.value, &mut lent);
                if lent.places.iter().any(|p| p.root == root) {
                    report_self_reference(mcx, state, diags, root, &lent.places, arg.value);
                    continue;
                }
                carried.places.append(&mut lent.places);
                carried.temporary = carried.temporary.or(lent.temporary);
                carried.let_temporaries.append(&mut lent.let_temporaries);
            }
            check_stored(mcx, state, diags, &carried, root, call, arg.value);
            state.carry(root, carried.places);
            state.carry_temporaries(root, carried.let_temporaries);
        }
    }
}

/// May `callee` leave a reference to `param` in what it writes?
fn keeps_param(
    mcx: &MoveCtx<'_>,
    callee: Option<Entity>,
    callable: &Callable,
    param: Option<&AstParam>,
) -> bool {
    let index = callable
        .params
        .iter()
        .position(|p| param.is_some_and(|q| std::ptr::eq(p, q)));
    let (Some(entity), Some(index), None) = (callee, index, mcx.kept) else {
        return true;
    };
    let root = mcx.cx.root;
    let kept = mcx.cx.query.query(KeptRefParams { entity, root });
    kept.contains(&index)
}

/// `store` (an assignment or a call) puts the `carried` value of `site` into
/// `dest`: everything it refers to must live at least
/// as long. For a `mutating` parameter that is longer than the call, so a
/// parameter lent as a plain `T` won't do either: the caller only sees that
/// `dest` may keep a reference to it when it is declared `&T`.
fn check_stored(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    carried: &Carried,
    dest: LocalId,
    store: HirExprId,
    site: HirExprId,
) {
    let hir = mcx.cx.hir;
    let is_init = matches!(
        mcx.cx.query.get::<NodeKind>(mcx.cx.entity),
        Some(NodeKind::Initializer)
    );
    // An initializer hands `self` back like a return value, so what it assigns
    // there is the MIR escape check's to judge (E494/E496). View closures are
    // not references: the freeze rule covers them everywhere.
    let assigned = matches!(hir.exprs[store], HirExpr::Assign { .. });
    if is_init && assigned && hir.params.first() == Some(&dest) {
        let views: Vec<PlaceKey> = carried
            .places
            .iter()
            .filter(|p| state.frozen.contains_key(p))
            .cloned()
            .collect();
        check_outlives(mcx, state, diags, &views, 0, site);
        return;
    }
    let dest_depth = state.local_depth.get(&dest).copied().unwrap_or(0);
    check_outlives(mcx, state, diags, &carried.places, dest_depth, site);
    if is_mutating_param(mcx.cx, dest) {
        if let Some(kept) = mcx.kept {
            let refs = carried.places.iter().map(|p| p.root);
            kept.borrow_mut()
                .extend(refs.filter(|&r| is_ref_param(mcx.cx, r)));
        }
        let lent = carried.places.iter().find(|p| {
            p.root != dest
                && hir.params.contains(&p.root)
                && !is_ref_param(mcx.cx, p.root)
                && !state.frozen.contains_key(p)
        });
        if let Some(place) = lent
            && state.freeze_reported.insert(place.root)
        {
            let name = &hir.locals[place.root].name;
            let help = if name == "self" {
                "lend the value to a function that takes it as a `&` parameter instead".into()
            } else {
                format!("declare '{name}' as a `&` parameter, so callers know it may be kept")
            };
            diags.push(stored_reference_diag(
                mcx,
                site,
                &format!("'{name}'"),
                format!(
                    "'{name}' is only lent for this call, and '{}' outlives it",
                    hir.locals[dest].name
                ),
                Some(help),
            ));
        }
    }
    let outlived = carried
        .let_temporaries
        .iter()
        .find(|&owner| state.local_depth.get(owner).copied().unwrap_or(0) > dest_depth);
    // Into a `mutating` parameter it leaves the call: that is E494's to report.
    if let Some(&owner) = outlived
        && !is_mutating_param(mcx.cx, dest)
        && state.freeze_reported.insert(owner)
    {
        let name = &hir.locals[owner].name;
        diags.push(stored_reference_diag(
            mcx,
            site,
            "a temporary",
            format!(
                "the temporary lives only as long as '{name}', so the reference would \
                 dangle"
            ),
            Some("bind the value with `let` first, where the destination is declared".into()),
        ));
    }
    if let Some(temporary) = carried.temporary {
        diags.push(stored_reference_diag(
            mcx,
            temporary,
            "a temporary",
            "the temporary is destroyed at the end of the statement, so the reference would \
             dangle"
                .into(),
            Some("bind the value with `let` first, where the destination is declared".into()),
        ));
    }
}

/// E509: a reference to `referent` is stored where it outlives it.
fn stored_reference_diag(
    mcx: &MoveCtx<'_>,
    site: HirExprId,
    referent: &str,
    why: String,
    help: Option<String>,
) -> AnalyzeDiagnostic {
    let d = descriptor("E509");
    AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: if referent == "a temporary" {
            "a reference to a temporary is stored somewhere that outlives it".into()
        } else {
            format!("a reference to {referent} is stored somewhere that outlives {referent}")
        },
        labels: vec![DiagLabel {
            span: util::expr_span(mcx.cx.hir, site),
            message: format!("this value carries a reference to {referent}"),
            is_primary: true,
        }],
        notes: std::iter::once(why).chain(help).collect(),
    }
}

/// Whether the writable destination `dest` may come to hold `value`, by their
/// settled types. Unknown types may hold anything. A closure always may: a
/// function type is `Static` whatever its value captures, so neither
/// staticness nor the type structure says where a view closure can rest.
/// Otherwise a `Static` destination holds no reference-carrying value, and
/// the rest is the shared ref-source rule (`Rep` can't hold a slice).
fn dest_may_hold(mcx: &MoveCtx<'_>, dest: HirExprId, value: HirExprId) -> bool {
    let cx = mcx.cx;
    let types = &cx.typed.expr_types;
    let (Some(d), Some(v)) = (types.get(&dest), types.get(&value)) else {
        return true;
    };
    if matches!(v, ResolvedTy::Function { .. }) {
        return true;
    }
    // Writing through a `&mutating T` changes the `T`, never the reference.
    let d = peel_ref(d);
    if crate::staticness::resolved_ty_is_static(cx.query, d, cx.entity, cx.root) {
        return false;
    }
    let mut layer = kestrel_semantics::HirRefSources {
        ctx: mcx.cx.query,
        root: mcx.cx.root,
    };
    kestrel_semantics::may_contain(&mut layer, &resolved_to_hir(d), &resolved_to_hir(v))
}

fn peel_ref(ty: &ResolvedTy) -> &ResolvedTy {
    match ty {
        ResolvedTy::Ref { pointee, .. } => pointee,
        _ => ty,
    }
}

/// Whether the writable destination `dest` may come to hold a reference to
/// `value`, by their settled types. A `T` it is generic over is assumed not to
/// (`writer.write(line)`): only a conformer that keeps its `&` argument could,
/// and the caller can't see that.
fn dest_may_refer_to(mcx: &MoveCtx<'_>, dest: HirExprId, value: HirExprId) -> bool {
    let cx = mcx.cx;
    let types = &cx.typed.expr_types;
    let (Some(d), Some(v)) = (types.get(&dest), passed_type(mcx, value)) else {
        return true;
    };
    let d = peel_ref(d);
    if crate::staticness::resolved_ty_is_static(cx.query, d, cx.entity, cx.root) {
        return false;
    }
    let mut layer = kestrel_semantics::HirRefSources {
        ctx: cx.query,
        root: cx.root,
    };
    kestrel_semantics::declares_ref_to(
        &mut layer,
        &resolved_to_hir(d),
        &resolved_to_hir(peel_ref(v)),
    )
}

/// The root local of a place chain (`x`, `x.f`, `x.f.0`), or `None` for
/// anything that is not a place. The freeze rule's cheap twin of
/// `place_key_of`, which additionally needs field resolutions.
fn place_root(hir: &HirBody, expr: HirExprId) -> Option<LocalId> {
    match &hir.exprs[expr] {
        HirExpr::Local(local, _) => Some(*local),
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => place_root(hir, *base),
        HirExpr::Sugar { inner, .. } | HirExpr::Borrow { inner, .. } => place_root(hir, *inner),
        _ => None,
    }
}

/// The local an assignment to `target` stores into: its place's root, or for
/// a setter (`g(0) = v`) what it is called on.
fn assigned_root(hir: &HirBody, target: HirExprId) -> Option<LocalId> {
    match &hir.exprs[target] {
        HirExpr::Call { callee, .. } => assigned_root(hir, *callee),
        HirExpr::MethodCall { receiver, .. } => assigned_root(hir, *receiver),
        HirExpr::Sugar { inner, .. } => assigned_root(hir, *inner),
        _ => place_root(hir, target),
    }
}

/// E507's four wordings. Modeled on E498 ("cannot consume `x` while a
/// reference into it is live") — this is its closure analogue.
fn freeze_diagnostic(
    info: &FreezeInfo,
    span: kestrel_span::Span,
    reason: FreezeReason,
) -> AnalyzeDiagnostic {
    let name = &info.name;
    let (message, primary) = match reason {
        FreezeReason::Move => (
            format!("cannot move '{name}' while a closure capturing it is live"),
            "moved here",
        ),
        FreezeReason::Consume => (
            format!("cannot consume '{name}' while a closure capturing it is live"),
            "consumed here",
        ),
        FreezeReason::Deinit => (
            format!("cannot destroy '{name}' while a closure capturing it is live"),
            "destroyed here",
        ),
        FreezeReason::Outlives => (
            format!("a closure viewing '{name}' cannot outlive '{name}'"),
            "the view is stored into a longer-lived binding here",
        ),
    };
    let note = match reason {
        FreezeReason::Outlives => format!(
            "'{name}' is destroyed when its scope ends, but this binding lives longer; \
             give the closure a boxed type (`any`/`any consuming`) or move the \
             binding inside"
        ),
        _ => format!(
            "a normal or `mutating` closure captures a VIEW of '{name}'; destroying it \
             here would leave that view dangling. Reassignment stays legal — only \
             destruction is frozen"
        ),
    };
    AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[4].id,
        severity: DESCRIPTORS[4].default_severity,
        message,
        labels: vec![
            DiagLabel {
                span,
                message: primary.into(),
                is_primary: true,
            },
            DiagLabel {
                span: info.closure_span.clone(),
                message: "the closure capturing it is created here".into(),
                is_primary: false,
            },
        ],
        notes: vec![note],
    }
}

/// The frozen places an expression may CARRY. Propagation follows the design's
/// list — closure literals, copies of a carrier, aggregate construction — and
/// stops there deliberately: a general call result is NOT treated as a carrier
/// (a view closure can never be returned; E494 sees to that), so `let n =
/// sink(f)` cannot manufacture a false outlives error.
fn carried_places(mcx: &MoveCtx<'_>, state: &State, expr: HirExprId) -> Carried {
    let mut out = Carried::default();
    collect_carried(mcx, state, expr, &mut out);
    out.places.sort_by_key(|p| (p.root.raw(), p.path.len()));
    out.places.dedup();
    out
}

fn collect_carried(mcx: &MoveCtx<'_>, state: &State, expr: HirExprId, out: &mut Carried) {
    let hir = mcx.cx.hir;
    match &hir.exprs[expr] {
        HirExpr::Closure { .. } => {
            if closure_holds_views(mcx, expr) {
                out.places
                    .extend(mcx.captures.get(expr).iter().map(|cap| cap.key.clone()));
            }
        },
        HirExpr::Local(local, _) => {
            if let Some(places) = state.carriers.get(local) {
                out.places.extend(places.iter().cloned());
            }
            if let Some(owners) = state.let_temporaries.get(local) {
                out.let_temporaries.extend(owners);
            }
        },
        // `&x` carries the place it refers to (checked against the
        // destination's lifetime by `check_outlives`).
        HirExpr::Borrow { inner, .. } => {
            if let Some(place) = borrowed_storage_place(mcx, *inner) {
                out.places.push(place);
            }
            collect_carried(mcx, state, *inner, out)
        },
        HirExpr::Sugar { inner, .. } => collect_carried(mcx, state, *inner, out),
        // A property that computes a ref-carrying value (`xs.first`) is a
        // method call in all but spelling: it views its receiver.
        HirExpr::Field { base, .. }
            if is_computed_property(mcx, expr)
                && result_carries_refs(mcx, expr)
                && !is_lent_slice(mcx, expr) =>
        {
            collect_result_sources(mcx, state, expr, Some(*base), &[], out);
        },
        // A plain value read out of a view (`s.bytes.count`) refers to nothing.
        HirExpr::Field { .. } | HirExpr::TupleIndex { .. } if holds_no_refs(mcx, expr) => {},
        HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => {
            collect_carried(mcx, state, *base, out)
        },
        HirExpr::Tuple { elements, .. } | HirExpr::Array { elements, .. } => {
            collect_operands(mcx, state, expr, elements.iter().copied(), out);
        },
        // Aggregate construction stores its operands BY VALUE, so the struct /
        // enum case carries whatever its fields carry (the design's "capture
        // provenance propagates through ... aggregate construction").
        HirExpr::Call { callee, args, .. } => {
            let callee_entity = match &hir.exprs[*callee] {
                HirExpr::Def(entity, _, _) => Some(*entity),
                _ => mcx.cx.typed.resolutions.get(callee).copied(),
            };
            let is_init = mcx.cx.typed.resolutions.get(&expr).is_some_and(|&e| {
                matches!(mcx.cx.query.get::<NodeKind>(e), Some(NodeKind::Initializer))
            });
            if stores_operands_by_value(mcx, callee_entity, expr) {
                collect_operands(mcx, state, expr, args.iter().map(|a| a.value), out);
            } else if result_carries_refs(mcx, expr) {
                // A function or initializer returning a ref-carrying value
                // (`mk(xs, 0, 1)` -> a slice): it can only have rooted its
                // references at the arguments that may hold what it points
                // at, the same sources MIR lowering joins into the result's
                // root. A subscript (`dict(key)`) also reads its callee.
                let receiver = is_subscript_call(mcx, expr).then_some(*callee);
                collect_result_sources(mcx, state, expr, receiver, args, out);
            } else if is_init {
                for arg in args {
                    collect_carried(mcx, state, arg.value, out);
                }
            }
        },
        // A METHOD returning a ref-carrying value views its receiver, plus
        // any argument that may hold what it points at: `xs.slice(0)` views
        // `xs` alone.
        HirExpr::MethodCall { receiver, args, .. } if result_carries_refs(mcx, expr) => {
            collect_result_sources(mcx, state, expr, Some(*receiver), args, out);
        },
        HirExpr::ImplicitMember {
            args: Some(args), ..
        } => {
            collect_operands(mcx, state, expr, args.iter().map(|a| a.value), out);
        },
        HirExpr::Match { arms, .. } => {
            for arm in arms {
                collect_carried(mcx, state, arm.body, out);
            }
        },
        HirExpr::Block { body, .. } => {
            if let Some(tail) = body.tail_expr {
                collect_carried(mcx, state, tail, out);
            }
        },
        HirExpr::If {
            then_body,
            else_body,
            ..
        } => {
            if let Some(tail) = then_body.tail_expr {
                collect_carried(mcx, state, tail, out);
            }
            if let Some(eb) = else_body
                && let Some(tail) = eb.tail_expr
            {
                collect_carried(mcx, state, tail, out);
            }
        },
        _ => {},
    }
}

/// What `aggregate` carries through its `operands`, each stored by value. One
/// that fills a `&T` slot is lent, `&` or not (`View(r: k)`).
fn collect_operands(
    mcx: &MoveCtx<'_>,
    state: &State,
    aggregate: HirExprId,
    operands: impl Iterator<Item = HirExprId>,
    out: &mut Carried,
) {
    let holds_refs = result_carries_refs(mcx, aggregate);
    for operand in operands {
        if holds_refs && mcx.cx.typed.ref_slot_values.contains(&operand) {
            collect_lent(mcx, state, operand, out);
        } else {
            collect_carried(mcx, state, operand, out);
        }
    }
}

/// What a reference to `expr` refers to, for a `&T` slot or parameter: the
/// place itself, a temporary, or whatever `expr` already refers to.
fn collect_lent(mcx: &MoveCtx<'_>, state: &State, expr: HirExprId, out: &mut Carried) {
    let cx = mcx.cx;
    collect_carried(mcx, state, expr, out);
    let mut inner = expr;
    while let HirExpr::Sugar { inner: i, .. } = &cx.hir.exprs[inner] {
        inner = *i;
    }
    // The slot refers to whichever branch's value is picked.
    if let Some(values) = branch_values(cx.hir, inner) {
        for value in values {
            collect_lent(mcx, state, value, out);
        }
        return;
    }
    let ty = cx.typed.expr_types.get(&inner);
    let is_ref = matches!(ty, Some(ResolvedTy::Ref { .. }));
    match &cx.hir.exprs[inner] {
        HirExpr::Local(..) | HirExpr::Field { .. } | HirExpr::TupleIndex { .. } => {
            out.places.extend(borrowed_storage_place(mcx, inner));
        },
        // A lent result refers to what the call's arguments hold.
        HirExpr::Call { callee, args, .. } if is_ref => {
            let value = place_root(cx.hir, *callee).map(|_| *callee);
            collect_result_sources(mcx, state, inner, value, args, out);
        },
        HirExpr::MethodCall { receiver, args, .. } if is_ref => {
            collect_result_sources(mcx, state, inner, Some(*receiver), args, out);
        },
        HirExpr::Literal { .. }
        | HirExpr::Call { .. }
        | HirExpr::MethodCall { .. }
        | HirExpr::ProtocolCall { .. }
        | HirExpr::Tuple { .. }
        | HirExpr::Array { .. }
        | HirExpr::Dict { .. }
        | HirExpr::ImplicitMember { .. }
            // A string literal typed as a slice is static data.
            if !ty.is_some_and(|ty| is_unsized_view(mcx, ty)) =>
        {
            out.temporary.get_or_insert(expr);
        },
        _ => {},
    }
}

/// Can `call`'s result point into `arg`'s own storage, by their types?
fn may_point_into_arg(mcx: &MoveCtx<'_>, call: HirExprId, arg: HirExprId) -> bool {
    let cx = mcx.cx;
    let types = &cx.typed.expr_types;
    let (Some(result), Some(arg)) = (types.get(&call), types.get(&arg)) else {
        return true;
    };
    let mut layer = kestrel_semantics::HirRefSources {
        ctx: cx.query,
        root: cx.root,
    };
    let (result, arg) = (resolved_to_hir(result), resolved_to_hir(peel_ref(arg)));
    kestrel_semantics::may_point_into(&mut layer, &result, &arg)
}

/// The temporary `call`'s result must point into, because everything else it
/// could point into is one as well (`wrap(make())`). With another `source`
/// left, as in `find(xs, "key")`, the signature doesn't say which one it is,
/// so the call gets the benefit of the doubt.
fn only_temporary_source(
    mcx: &MoveCtx<'_>,
    call: HirExprId,
    sources: &[HirExprId],
    consumed: &[HirExprId],
) -> Option<HirExprId> {
    let mut sources = sources
        .iter()
        .copied()
        .filter(|&arg| !is_static_text(mcx, arg));
    let first = sources.next()?;
    let dies = |arg: HirExprId| {
        !consumed.contains(&arg)
            && is_owned_temporary(mcx, arg)
            && may_point_into_arg(mcx, call, arg)
    };
    (dies(first) && sources.all(dies)).then_some(first)
}

/// A string literal typed as a slice: static data, which never dangles.
fn is_static_text(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    matches!(mcx.cx.hir.exprs[expr], HirExpr::Literal { .. }) && is_lent_slice(mcx, expr)
}

/// Does `expr` make a new owned value, which dies with its statement? One that
/// picks between values does if any of them is new.
fn is_owned_temporary(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let cx = mcx.cx;
    if let HirExpr::Sugar { inner, .. } = &cx.hir.exprs[expr] {
        return is_owned_temporary(mcx, *inner);
    }
    if let Some(values) = branch_values(cx.hir, expr) {
        return values.into_iter().any(|v| is_owned_temporary(mcx, v));
    }
    // A subscript reads a place that something else owns.
    if is_subscript_call(mcx, expr) || cx.typed.field_subscripts.contains_key(&expr) {
        return false;
    }
    let lent = matches!(
        cx.typed.expr_types.get(&expr),
        None | Some(ResolvedTy::Ref { .. })
    ) || is_lent_slice(mcx, expr);
    !lent
        && matches!(
            cx.hir.exprs[expr],
            HirExpr::Literal { .. }
                | HirExpr::Call { .. }
                | HirExpr::MethodCall { .. }
                | HirExpr::ProtocolCall { .. }
                | HirExpr::Tuple { .. }
                | HirExpr::Array { .. }
                | HirExpr::Dict { .. }
                | HirExpr::ImplicitMember { .. }
        )
}

/// The values an `if`, `match` or block may evaluate to, or `None` for any
/// other expression. Such a value is lent as the place it names, not copied.
fn branch_values(hir: &HirBody, expr: HirExprId) -> Option<Vec<HirExprId>> {
    match &hir.exprs[expr] {
        HirExpr::Match { arms, .. } => Some(arms.iter().map(|arm| arm.body).collect()),
        HirExpr::If {
            then_body,
            else_body,
            ..
        } => Some(
            std::iter::once(then_body)
                .chain(else_body)
                .filter_map(|body| body.tail_expr)
                .collect(),
        ),
        HirExpr::Block { body, .. } => Some(body.tail_expr.into_iter().collect()),
        _ => None,
    }
}

/// What `call`'s result may refer to: the arguments that can hold what it
/// points at, each lent for the call unless `consuming`.
fn collect_result_sources(
    mcx: &MoveCtx<'_>,
    state: &State,
    call: HirExprId,
    receiver: Option<HirExprId>,
    args: &[HirCallArg],
    out: &mut Carried,
) {
    let hir = mcx.cx.hir;
    let callee = mcx.cx.typed.resolutions.get(&call).copied().or_else(|| {
        let HirExpr::Call { callee, .. } = &hir.exprs[call] else {
            return None;
        };
        match &hir.exprs[*callee] {
            HirExpr::Def(entity, _, _) => Some(*entity),
            _ => mcx.cx.typed.resolutions.get(callee).copied(),
        }
    });
    let consumed: Vec<HirExprId> = callee
        .and_then(|e| mcx.cx.query.get::<Callable>(e))
        .map(|callable| {
            let consumed_receiver =
                receiver.filter(|_| matches!(callable.receiver, Some(ReceiverKind::Consuming)));
            args.iter()
                .zip(arg_params(callable, args))
                .filter(|(_, p)| p.is_some_and(|p| p.is_consuming))
                .map(|(a, _)| a.value)
                .chain(consumed_receiver)
                .collect()
        })
        .unwrap_or_default();
    let exprs: Vec<HirExprId> = receiver
        .into_iter()
        .chain(args.iter().map(|a| a.value))
        .collect();
    let sources = ref_sources(mcx, call, receiver, &exprs);
    out.temporary = out
        .temporary
        .or_else(|| only_temporary_source(mcx, call, &sources, &consumed));
    for arg in sources {
        if consumed.contains(&arg) {
            collect_carried(mcx, state, arg, out);
        } else {
            collect_borrowed_arg(mcx, state, call, arg, out);
        }
    }
}

/// Is `expr` a read of a property with a getter, rather than a stored field?
fn is_computed_property(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let field = mcx.cx.typed.resolutions.get(&expr);
    field
        .and_then(|&f| mcx.cx.query.get::<kestrel_ast_builder::FieldClass>(f))
        .is_some_and(|class| !class.is_stored_instance())
}

/// Is `expr` an unsized value (`s.bytes`)? It is only ever lent, like a `&T`,
/// so nothing holds it by value.
fn is_lent_slice(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let ty = mcx.cx.typed.expr_types.get(&expr);
    ty.is_some_and(|ty| is_unsized_view(mcx, ty))
}

/// Is the call `expr` a subscript on its callee (`xs(0)`)?
fn is_subscript_call(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let callee = mcx.cx.typed.resolutions.get(&expr);
    callee.is_some_and(|&e| mcx.cx.query.get::<NodeKind>(e) == Some(&NodeKind::Subscript))
}

/// Does this call's RESULT carry references by value (a non-`Static`
/// aggregate such as a slice struct holding `&Array[T]`)? A bare `&T` result
/// is excluded: in every storing position it decays to an owned copy.
fn result_carries_refs(mcx: &MoveCtx<'_>, call: HirExprId) -> bool {
    match mcx.cx.typed.expr_types.get(&call) {
        None | Some(ResolvedTy::Ref { .. }) => false,
        Some(_) => !holds_no_refs(mcx, call),
    }
}

/// Is `expr`'s settled type `Static`, so that its value holds no reference?
fn holds_no_refs(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let cx = mcx.cx;
    let ty = cx.typed.expr_types.get(&expr);
    ty.is_some_and(|ty| crate::staticness::resolved_ty_is_static(cx.query, ty, cx.entity, cx.root))
}

/// The type an argument is passed as: what it points at when the parameter
/// takes that (`s.bytes` for a `&Slice[UInt8]`), else its own.
fn passed_type<'a>(mcx: &'a MoveCtx<'_>, arg: HirExprId) -> Option<&'a ResolvedTy> {
    let typed = mcx.cx.typed;
    match typed.arg_indirection_peels.get(&arg) {
        Some(peels) => peels.last().map(|peel| &peel.target),
        None => typed.expr_types.get(&arg),
    }
}

/// The arguments of `call` its ref-carrying result may borrow from: those
/// whose type can hold what the result points at
/// (`kestrel_semantics::ref_source_mask`, the same rule MIR lowering joins
/// roots by). An argument with no settled type counts as a source.
/// Each is judged by the type it is passed as.
fn ref_sources(
    mcx: &MoveCtx<'_>,
    call: HirExprId,
    receiver: Option<HirExprId>,
    args: &[HirExprId],
) -> Vec<HirExprId> {
    let typed = mcx.cx.typed;
    let types = &typed.expr_types;
    let passed = |arg: HirExprId| match typed.indirection_peels.get(&call) {
        Some(peels) if receiver == Some(arg) => peels.last().map(|peel| &peel.target),
        _ => passed_type(mcx, arg),
    };
    let Some(result) = types.get(&call).map(resolved_to_hir) else {
        return args.to_vec();
    };
    let arg_tys: Vec<HirTy> = args
        .iter()
        .map(|a| passed(*a).map_or_else(opaque_hir_ty, resolved_to_hir))
        .collect();
    let mut layer = kestrel_semantics::HirRefSources {
        ctx: mcx.cx.query,
        root: mcx.cx.root,
    };
    let mask = kestrel_semantics::ref_source_mask(&mut layer, &result, &arg_tys);
    args.iter()
        .zip(mask)
        .filter_map(|(a, m)| m.then_some(*a))
        .collect()
}

/// A settled expression type as a `HirTy`, for the shared ref-source rule.
/// Only the structure that rule reads is kept; the rest is opaque.
fn resolved_to_hir(ty: &ResolvedTy) -> HirTy {
    let sp = kestrel_span::Span::new(0, 0..0);
    match ty {
        ResolvedTy::Named { entity, args } => HirTy::Struct {
            entity: *entity,
            args: args.iter().map(resolved_to_hir).collect(),
            span: sp,
        },
        ResolvedTy::Param { entity } => HirTy::Param(*entity, sp),
        ResolvedTy::Tuple(elems) => HirTy::Tuple(elems.iter().map(resolved_to_hir).collect(), sp),
        ResolvedTy::Ref { pointee, mutating } => HirTy::Ref {
            inner: Box::new(resolved_to_hir(pointee)),
            mutating: *mutating,
            span: sp,
        },
        ResolvedTy::Never => HirTy::Never(sp),
        _ => opaque_hir_ty(),
    }
}

fn opaque_hir_ty() -> HirTy {
    HirTy::Infer(kestrel_span::Span::new(0, 0..0))
}

/// What `call`'s result views through one borrowed argument: the argument's
/// place itself (arguments borrow by signature), if the result can point into
/// it, plus whatever the argument already carries (`s.narrow(1)` on a slice
/// `s` views what `s` views).
fn collect_borrowed_arg(
    mcx: &MoveCtx<'_>,
    state: &State,
    call: HirExprId,
    arg: HirExprId,
    out: &mut Carried,
) {
    let cx = mcx.cx;
    if let Some(values) = branch_values(cx.hir, arg) {
        for value in values {
            collect_borrowed_arg(mcx, state, call, value, out);
        }
        return;
    }
    // An owned value made for the call is nobody's place, whatever it was
    // made from (`k.clone()`): `only_temporary_source` judges it.
    if may_point_into_arg(mcx, call, arg) && !is_owned_temporary(mcx, arg) {
        // `s.bytes` names no place of its own, but lends one.
        let place = place_key_of(cx.query, cx.typed, cx.hir, arg);
        out.places
            .extend(place.or_else(|| borrowed_storage_place(mcx, arg)));
    }
    collect_carried(mcx, state, arg, out);
}

/// Per-instantiation copyability of an EXPRESSION's settled type — the
/// projection-aware twin of `local_is_non_copyable` (which only knows locals).
fn expr_is_non_copyable(mcx: &MoveCtx<'_>, expr: HirExprId) -> bool {
    let Some(ty) = mcx.cx.typed.expr_types.get(&expr) else {
        return false;
    };
    if is_unsized_view(mcx, ty) {
        return false;
    }
    if mcx.copyable.is_some() {
        return resolved_ty_copy_semantics(mcx, ty) == CopySemantics::NotCopyable;
    }
    !ty_is_copyable(mcx, ty)
}

// ===== Closure kind =====

/// True when a call's CALLEE expression has a `consuming`-kind function type —
/// the value the call consumes. Reads the settled type, so it covers a callee
/// held in a binding, a parameter, or any other one-shot value.
fn callee_kind_is_consuming(mcx: &MoveCtx<'_>, callee: HirExprId) -> bool {
    matches!(
        mcx.cx.typed.expr_types.get(&callee),
        Some(ResolvedTy::Function {
            kind: kestrel_ast::FnTypeKind::Consuming,
            ..
        })
    )
}

/// True when a call `f(x)` dispatches through `ConsumingCallable.callOnce`
/// (inference's `callable_calls`): the strongest call `f`'s type offers
/// consumes it, so a second call is a use after move.
fn callable_call_consumes(mcx: &MoveCtx<'_>, call: HirExprId) -> bool {
    let Some(&method) = mcx.cx.typed.callable_calls.get(&call) else {
        return false;
    };
    mcx.cx.query.query(kestrel_name_res::ResolveBuiltin {
        builtin: kestrel_ast::Builtin::ConsumingCallableCallMethod,
        root: mcx.cx.root,
    }) == Some(method)
}

/// The closure tier of a `HirExpr::Closure`, read from the type inference
/// assigned it (a literal is built at `Normal` and retrofitted by the expected
/// type). An unsettled/absent type falls back to `Normal` — the view tier and
/// the default kind.
fn closure_kind_of(mcx: &MoveCtx<'_>, closure: HirExprId) -> kestrel_ast::FnTypeKind {
    match mcx.cx.typed.expr_types.get(&closure) {
        Some(ResolvedTy::Function { kind, .. }) => *kind,
        // A closure with its own type is called at its tier.
        Some(ResolvedTy::Closure { sig, .. }) => match sig.as_ref() {
            ResolvedTy::Function { kind, .. } => *kind,
            _ => kestrel_ast::FnTypeKind::Normal,
        },
        _ => kestrel_ast::FnTypeKind::Normal,
    }
}

/// Whether a closure literal's environment holds views into this frame
/// (so its captures freeze instead of moving): the view kinds, and a
/// closure with its own type that does not own its captures.
fn closure_holds_views(mcx: &MoveCtx<'_>, closure: HirExprId) -> bool {
    match mcx.cx.typed.expr_types.get(&closure) {
        Some(ResolvedTy::Closure { owned, .. }) => !owned,
        _ => closure_kind_of(mcx, closure).is_view(),
    }
}

// ===== Copyable query =====

fn local_is_non_copyable(mcx: &MoveCtx<'_>, local: LocalId) -> bool {
    let Some(ty) = mcx.cx.typed.local_types.get(&local) else {
        return false;
    };
    if is_unsized_view(mcx, ty) {
        return false;
    }
    // With the Copyable builtin available, use the canonical per-instantiation
    // copy semantics: it folds a conditional `Copyable where T: Copyable`
    // conformance over the concrete type args and recognizes Cloneable types
    // (implicitly cloned on use, not moved). Only `NotCopyable` actually moves.
    // Without the builtin (minimal stdlib-less fixtures) fall back to the
    // structural `: not Copyable` heuristic.
    if mcx.copyable.is_some() {
        return resolved_ty_copy_semantics(mcx, ty) == CopySemantics::NotCopyable;
    }
    !ty_is_copyable(mcx, ty)
}

/// Is `ty` an always-unsized nominal (`Slice[T]`, `StringSlice`)? A local
/// of such a type is a borrow — a `&Slice[T]` parameter's local is typed as
/// its pointee — so using it re-lends the view and never moves a value
/// (there is no value to move: an unsized type only lives behind a ref).
fn is_unsized_view(mcx: &MoveCtx<'_>, ty: &ResolvedTy) -> bool {
    let ResolvedTy::Named { entity, .. } = ty else {
        return false;
    };
    let sizedness = mcx
        .cx
        .query
        .query(kestrel_semantics::sizedness::NominalSizedness {
            entity: *entity,
            root: mcx.cx.root,
        });
    sizedness == kestrel_semantics::Sizedness::Unsized
}

/// `CopyLayer` over `ResolvedTy` — the move checker's hooks into the shared
/// decision tree (`kestrel_copy_fold::instance_semantics`, the single source
/// of truth for per-instantiation copy semantics across semantics / solver /
/// analyze / MIR). Layer-specific plumbing: the body owner (`mcx.cx.entity`)
/// scopes type-param bound lookups.
struct MoveCopyLayer<'a, 'b> {
    cx: &'a BodyContext<'b>,
}

impl CopyLayer for MoveCopyLayer<'_, '_> {
    type Ty = ResolvedTy;
    type Sem = CopySemantics;

    fn base_semantics(&self, entity: Entity) -> CopySemantics {
        self.cx
            .query
            .query(NominalCopySemantics {
                entity,
                root: self.cx.root,
            })
            .semantics
    }

    fn conditional_copy(&self, entity: Entity) -> Cow<'_, kestrel_copy_fold::ConditionalCopy> {
        Cow::Owned(self.cx.query.query(ConditionalCopyableParams {
            entity,
            root: self.cx.root,
        }))
    }

    fn sem_from_class(&self, _: Entity, class: CopySemantics) -> CopySemantics {
        class
    }

    fn member_semantics(&self, ty: &ResolvedTy) -> CopySemantics {
        kestrel_semantics::ty_copy_semantics(self, ty)
    }
}

impl kestrel_semantics::CopyShapeLayer for MoveCopyLayer<'_, '_> {
    fn query(&self) -> &kestrel_hecs::QueryContext<'_> {
        self.cx.query
    }

    fn root(&self) -> Entity {
        self.cx.root
    }

    // HOOK: the body owner scopes both lookups.
    fn param_context(&self, _: Entity) -> Entity {
        self.cx.entity
    }

    fn self_context(&self) -> Entity {
        self.cx.entity
    }

    fn copy_shape<'t>(&self, ty: &'t ResolvedTy) -> kestrel_semantics::CopyShape<'t, ResolvedTy> {
        use kestrel_semantics::CopyShape;
        match ty {
            ResolvedTy::Named { entity, args } => CopyShape::Nominal {
                entity: *entity,
                args: Cow::Borrowed(args),
            },
            ResolvedTy::SelfType { entity } => CopyShape::SelfType(*entity),
            ResolvedTy::Param { entity } => CopyShape::Param(*entity),
            ResolvedTy::Tuple(elems) => CopyShape::Tuple(Cow::Borrowed(elems)),
            ResolvedTy::Opaque { not_copyable, .. } => CopyShape::Opaque {
                not_copyable: *not_copyable,
            },
            ResolvedTy::Function { kind, .. } => CopyShape::Function(*kind),
            // A closure literal's own type is move-only (type-infer's
            // `copy_semantics_of` is the twin).
            ResolvedTy::Closure { .. } => CopyShape::Leaf(CopySemantics::NotCopyable),
            ResolvedTy::RawExistential { bounds, .. } => {
                CopyShape::RawExistential(bounds.iter().map(|(protocol, _)| *protocol).collect())
            },
            // Assoc projections are Copyable-by-default (matches
            // `hir_type_copy_semantics`); never/error are recovery — all
            // Copyable. A ref (stage 1) is a borrow: copying it duplicates the
            // pointer, never the pointee.
            ResolvedTy::AssocProjection { .. }
            | ResolvedTy::Never
            | ResolvedTy::Ref { .. }
            | ResolvedTy::Error => CopyShape::Leaf(CopySemantics::Copyable),
        }
    }
}

/// Per-instantiation copy semantics of a resolved type, the analyze face of
/// `kestrel_copy_fold::instance_semantics`. Both Copyable and Cloneable are
/// duplicable (a use copies/clones, never moves); only `NotCopyable` forces a
/// move.
fn resolved_ty_copy_semantics(mcx: &MoveCtx<'_>, ty: &ResolvedTy) -> CopySemantics {
    ty_copy_semantics(mcx.cx, ty)
}

/// Per-instantiation copy semantics of a settled type, for any body analyzer
/// (the same `CopyLayer` the move checker uses). Needs the stdlib's
/// `Copyable` builtin; without it every type answers `Copyable`.
pub(crate) fn ty_copy_semantics(cx: &BodyContext<'_>, ty: &ResolvedTy) -> CopySemantics {
    MoveCopyLayer { cx }.member_semantics(ty)
}

fn ty_is_copyable(mcx: &MoveCtx<'_>, ty: &ResolvedTy) -> bool {
    match ty {
        ResolvedTy::Named { entity, .. } => !entity_negates_copyable(mcx, *entity),
        ResolvedTy::Param { entity } => !param_negates_copyable(mcx, *entity),
        ResolvedTy::Tuple(elems) => elems.iter().all(|t| ty_is_copyable(mcx, t)),
        // `some P and not Copyable` — treat like an explicit negation.
        ResolvedTy::Opaque { not_copyable, .. } => !not_copyable,
        // The stdlib-less twin of the `MoveCopyLayer` arm: a closure's copy
        // class is its kind's, and the kind is spelled in the type — no
        // `Copyable` builtin needed to read it (plan D6).
        ResolvedTy::Function { kind, .. } => {
            kestrel_copy_fold::fn_kind_semantics(*kind) != CopySemantics::NotCopyable
        },
        // Never, Error, SelfType — treat as copyable (pointer-like).
        _ => true,
    }
}

/// True if the entity explicitly opts out of `Copyable`. Without the
/// builtin (no std and no `@builtin(.Copyable)` declaration) nothing can
/// name it, so nothing opts out.
fn entity_negates_copyable(mcx: &MoveCtx<'_>, entity: Entity) -> bool {
    let Some(copyable) = mcx.copyable else {
        return false;
    };
    mcx.cx.query.query(ExplicitlyNegatesProtocol {
        entity,
        protocol: copyable,
        root: mcx.cx.root,
    })
}

/// True if a where-clause reachable from the body owner declares
/// `param_entity: not Copyable`.
fn param_negates_copyable(mcx: &MoveCtx<'_>, param_entity: Entity) -> bool {
    mcx.copyable.is_some()
        && mcx.cx.query.query(TypeParamCopyRequirement {
            param: param_entity,
            context: mcx.cx.entity,
            root: mcx.cx.root,
        }) == CopyRequirement::MayBeNonCopyable
}

// ===== CFG join =====

/// Fold the freeze-rule bookkeeping of every branch into `out`. Freezes,
/// carriers and declaration depths are may-facts, so a JOIN is a plain union
/// (the design's "capture provenance propagates through ... control-flow
/// joins"); `freeze_reported` unions so a join never re-reports.
fn join_freeze_state<'a>(out: &mut State, branches: impl Iterator<Item = &'a State>) {
    for b in branches {
        out.frozen
            .extend(b.frozen.iter().map(|(k, v)| (k.clone(), v.clone())));
        // Union, not append: the out state already holds the pre-branch
        // places, and appending them again doubled each list per branch
        // (2^k after k `if`s).
        for (local, places) in &b.carriers {
            let set = out.carriers.entry(*local).or_default();
            for p in places {
                if !set.contains(p) {
                    set.push(p.clone());
                }
            }
        }
        for (&local, owners) in &b.let_temporaries {
            out.carry_temporaries(local, owners.clone());
        }
        out.local_depth.extend(b.local_depth.iter());
        out.freeze_reported
            .extend(b.freeze_reported.iter().copied());
    }
}

fn merge_if_else(pre: State, then: State, els: State) -> State {
    let mut reported = pre.reported.clone();
    reported.extend(then.reported.iter().copied());
    reported.extend(els.reported.iter().copied());
    let (moves, diverged) = match (then.diverged, els.diverged) {
        (true, true) => (pre.moves.clone(), true),
        (true, false) => (els.moves.clone(), false),
        (false, true) => (then.moves.clone(), false),
        (false, false) => {
            let mut merged = HashMap::new();
            let mut all: HashSet<PlaceKey> = HashSet::new();
            all.extend(then.moves.keys().cloned());
            all.extend(els.moves.keys().cloned());
            for place in all {
                let t = then.moves.get(&place).copied();
                let e = els.moves.get(&place).copied();
                let info = match (t, e) {
                    (Some(a), Some(b)) => {
                        let kind = match (a.kind, b.kind) {
                            (MoveKind::Definite, MoveKind::Definite) => MoveKind::Definite,
                            _ => MoveKind::Maybe,
                        };
                        MoveInfo { kind, site: a.site }
                    },
                    (Some(a), None) | (None, Some(a)) => MoveInfo {
                        kind: MoveKind::Maybe,
                        site: a.site,
                    },
                    (None, None) => unreachable!(),
                };
                merged.insert(place, info);
            }
            (merged, false)
        },
    };
    let mut out = State {
        moves,
        reported,
        diverged,
        ..pre
    };
    join_freeze_state(&mut out, [&then, &els].into_iter());
    out
}

fn merge_match(pre: State, arms: Vec<State>) -> State {
    let mut reported = pre.reported.clone();
    for s in &arms {
        reported.extend(s.reported.iter().copied());
    }
    if arms.iter().all(|s| s.diverged) {
        let mut out = State {
            reported,
            diverged: true,
            ..pre
        };
        join_freeze_state(&mut out, arms.iter());
        return out;
    }
    let live: Vec<&State> = arms.iter().filter(|s| !s.diverged).collect();
    let mut all: HashSet<PlaceKey> = HashSet::new();
    for s in &live {
        all.extend(s.moves.keys().cloned());
    }
    let mut merged = HashMap::new();
    for place in all {
        let mut all_definite = true;
        let mut any_info: Option<MoveInfo> = None;
        let mut present_in_all_live = true;
        for s in &live {
            match s.moves.get(&place) {
                Some(info) => {
                    if any_info.is_none() {
                        any_info = Some(*info);
                    }
                    if matches!(info.kind, MoveKind::Maybe) {
                        all_definite = false;
                    }
                },
                None => {
                    all_definite = false;
                    present_in_all_live = false;
                },
            }
        }
        let info = any_info.expect("local was in at least one live arm");
        let kind = if all_definite && present_in_all_live {
            MoveKind::Definite
        } else {
            MoveKind::Maybe
        };
        merged.insert(
            place,
            MoveInfo {
                kind,
                site: info.site,
            },
        );
    }
    let mut out = State {
        moves: merged,
        reported,
        diverged: false,
        ..pre
    };
    join_freeze_state(&mut out, arms.iter());
    out
}

// ===== Loop shape detection =====

/// Does this loop body start with a conditional `break`? `while` and
/// `while-let` desugar to `loop { if !cond { break }; body }`; their HIR
/// body therefore begins with an `if`-stmt whose then-branch breaks.
///
/// `target` is the enclosing loop's own label, threaded through so the break
/// is attributed to *this* loop and not a nested one (G9).
fn loop_is_conditional(hir: &HirBody, body: &HirBlock, target: Option<&str>) -> bool {
    let Some(&first) = body.stmts.first() else {
        return false;
    };
    let HirStmt::Expr { expr, .. } = &hir.stmts[first] else {
        return false;
    };
    let HirExpr::If {
        then_body,
        else_body,
        ..
    } = &hir.exprs[*expr]
    else {
        return false;
    };
    // Either branch containing a break makes the loop body conditional
    // (it can exit on iteration 1 before the rest of the body runs).
    control_flow::block_contains_break_for(hir, then_body, target)
        || else_body
            .as_ref()
            .is_some_and(|b| control_flow::block_contains_break_for(hir, b, target))
}

// ===== Diagnostic emission =====

fn emit_move_diagnostic(
    cx: &BodyContext<'_>,
    diags: &mut Vec<AnalyzeDiagnostic>,
    info: MoveInfo,
    use_expr: HirExprId,
    use_span: kestrel_span::Span,
    name: &str,
) {
    let secondary_span = util::expr_span(cx.hir, info.site);
    let _ = use_expr; // use_span already captures the read
    match info.kind {
        MoveKind::Definite => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: DESCRIPTORS[0].id,
                severity: DESCRIPTORS[0].default_severity,
                message: format!("use of moved value '{name}'"),
                labels: vec![
                    DiagLabel {
                        span: use_span,
                        message: "value used here after move".into(),
                        is_primary: true,
                    },
                    DiagLabel {
                        span: secondary_span,
                        message: "value moved here".into(),
                        is_primary: false,
                    },
                ],
                notes: vec!["non-copyable values can only be used once".into()],
            });
        },
        MoveKind::Maybe => {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: DESCRIPTORS[1].id,
                severity: DESCRIPTORS[1].default_severity,
                message: format!("value '{name}' may have been moved"),
                labels: vec![
                    DiagLabel {
                        span: use_span,
                        message: "value used here, but may have been moved".into(),
                        is_primary: true,
                    },
                    DiagLabel {
                        span: secondary_span,
                        message: "value potentially moved here".into(),
                        is_primary: false,
                    },
                ],
                notes: vec!["value was moved in one branch but not another".into()],
            });
        },
    }
}

/// `deinit x` on an already-moved local — emit the standard use-after-move
/// shape with the statement's span as the use site.
fn emit_use_after_move(
    cx: &BodyContext<'_>,
    diags: &mut Vec<AnalyzeDiagnostic>,
    _local: LocalId,
    use_span: kestrel_span::Span,
    info: MoveInfo,
    name: &str,
) {
    let dummy_expr: HirExprId = info.site;
    emit_move_diagnostic(cx, diags, info, dummy_expr, use_span, name);
}

/// Pick a stable HirExprId to anchor the "value moved here" secondary label
/// for a `deinit` statement. The HIR arena's deinit-stmt doesn't have its
/// own expression, so we use the first expression whose span contains the
/// deinit token. Falls back to the first local-read of this name.
fn deinit_site(hir: &HirBody, local: LocalId) -> Option<HirExprId> {
    // Scan for any expression that reads this local — good enough as a span
    // anchor for downstream secondary labels.
    for (id, expr) in hir.exprs.iter() {
        if let HirExpr::Local(l, _) = expr
            && *l == local
        {
            return Some(id);
        }
    }
    // Fallback: the first expression in the arena, if the body has any.
    hir.exprs.iter().next().map(|(id, _)| id)
}

/// A parameter the body does not own: borrowed (the default) or `mutating`.
/// Moving or destroying it would release a value the caller still owns.
fn is_unowned_param(cx: &BodyContext<'_>, local: LocalId) -> bool {
    cx.hir.params.contains(&local) && !local_is_owned_place(cx, local)
}

/// A local of `consuming` closure type, plain or erased (`any consuming`,
/// which lowers to `ConsumingClosureBox`). Calling it consumes it; a borrowed
/// parameter of that type is already rejected at the signature (E625), so its
/// call is not reported again as a move out of a borrow.
fn is_consuming_closure_local(mcx: &MoveCtx<'_>, local: LocalId) -> bool {
    match mcx.cx.typed.local_types.get(&local) {
        Some(ResolvedTy::Function { kind, .. }) => *kind == kestrel_ast::FnTypeKind::Consuming,
        Some(ResolvedTy::Named { entity, .. }) => {
            mcx.cx.query.query(ResolveBuiltin {
                builtin: Builtin::ConsumingClosureBox,
                root: mcx.cx.root,
            }) == Some(*entity)
        },
        _ => false,
    }
}

/// A `mutating` parameter (or `mutating self`): the body may move its value
/// out, as long as it puts one back before returning (the caller still owns
/// the slot). Checked at each exit by `check_mutating_params_restored`.
fn is_mutating_param(cx: &BodyContext<'_>, local: LocalId) -> bool {
    if cx.hir.params.contains(&local) && cx.hir.locals[local].name.as_str() == "self" {
        return cx
            .query
            .get::<Callable>(cx.entity)
            .is_some_and(|c| matches!(c.receiver, Some(ReceiverKind::Mutating)));
    }
    declared_param(cx, local).is_some_and(|p| p.is_mut && !p.is_consuming)
}

/// A parameter declared `&T`, whose storage is the caller's.
fn is_ref_param(cx: &BodyContext<'_>, local: LocalId) -> bool {
    declared_param(cx, local).is_some_and(|p| p.by_ref)
}

/// The declaration behind a parameter local (not `self`).
fn declared_param<'a>(cx: &'a BodyContext<'_>, local: LocalId) -> Option<&'a AstParam> {
    if !cx.hir.params.contains(&local) {
        return None;
    }
    let name = cx.hir.locals[local].name.as_str();
    let callable = cx.query.get::<Callable>(cx.entity)?;
    callable.params.iter().find(|p| p.name == name)
}

/// At a function exit, every `mutating` parameter must hold a value again: a
/// value moved out and never replaced would leave the caller's slot empty
/// (and the caller would drop it a second time).
fn check_mutating_params_restored(
    mcx: &MoveCtx<'_>,
    state: &mut State,
    diags: &mut Vec<AnalyzeDiagnostic>,
    exit_span: kestrel_span::Span,
) {
    let cx = mcx.cx;
    for &local in &cx.hir.params {
        if !is_mutating_param(cx, local) {
            continue;
        }
        let Some(info) = state.moves.get(&PlaceKey::whole(local)).copied() else {
            continue;
        };
        if !state.reported.insert(local) {
            continue;
        }
        let name = cx.hir.locals[local].name.clone();
        diags.push(AnalyzeDiagnostic {
            descriptor_id: DESCRIPTORS[2].id,
            severity: DESCRIPTORS[2].default_severity,
            message: format!(
                "mutating parameter '{name}' is moved out and not replaced before returning"
            ),
            labels: vec![
                DiagLabel {
                    span: exit_span.clone(),
                    message: format!("returns while '{name}' holds no value"),
                    is_primary: true,
                },
                DiagLabel {
                    span: util::expr_span(cx.hir, info.site),
                    message: "moved out here".into(),
                    is_primary: false,
                },
            ],
            notes: vec![format!(
                "assign a new value to '{name}' before returning; the caller still owns it"
            )],
        });
    }
}

/// E503 for moving (`verb` = "move") or destroying a non-owned parameter.
fn unowned_param_move(
    cx: &BodyContext<'_>,
    local: LocalId,
    span: kestrel_span::Span,
    verb: &str,
) -> AnalyzeDiagnostic {
    let name = cx.hir.locals[local].name.clone();
    AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[2].id,
        severity: DESCRIPTORS[2].default_severity,
        message: format!("cannot {verb} parameter '{name}': it is borrowed, not owned"),
        labels: vec![DiagLabel {
            span,
            message: format!("'{name}' still belongs to the caller"),
            is_primary: true,
        }],
        notes: vec![format!(
            "mark the parameter `consuming` to take ownership of '{name}'"
        )],
    }
}
