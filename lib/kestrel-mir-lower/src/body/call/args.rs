use kestrel_ast_builder::arg_binding::{BindArg, BindParam, Binding, bind_arguments};
use kestrel_ast_builder::attrs::attrs_of;
use kestrel_ast_builder::{Callable, DeclSpan, NodeKind};
use kestrel_hecs::Entity;
use kestrel_hir::body::{HirCallArg, HirExpr, HirExprId};
use kestrel_hir_lower::LowerBody;
use kestrel_mir::inst::CallArg;
use kestrel_mir::item::witness::WitnessMethodKey;
use kestrel_mir::{Immediate, MirTy, ParamConvention, TyId, ValueId};
use kestrel_reporting::{Diagnostic, Label};
use kestrel_span::Span;
use kestrel_type_infer::{InferBody, InitFlow};

use crate::body::{HirRef, LocalBinding, OssaBodyCtx, TypedRef};
use crate::items::function_sig::receiver_convention;
use crate::ty::resolve_type_annotation;
use kestrel_hir::res::LocalId as HirLocalId;
use kestrel_type_infer::captures::CaptureKind;

pub(crate) fn conventions_from_callable(
    callable: &Callable,
    is_extern: bool,
) -> Vec<ParamConvention> {
    let mut convs = Vec::new();
    if let Some(recv) = &callable.receiver {
        convs.push(receiver_convention(recv));
    }
    for param in &callable.params {
        convs.push(crate::items::function_sig::param_convention(
            param, is_extern,
        ));
    }
    convs
}

thread_local! {
    /// Default-argument entities whose bodies are being inlined right now; a
    /// re-entry is a self-referential default.
    static INLINING_DEFAULTS: std::cell::RefCell<Vec<Entity>> =
        const { std::cell::RefCell::new(Vec::new()) };
}

impl OssaBodyCtx<'_, '_> {
    /// Lower call args with the callee's resolved conventions.
    /// `offset` skips receiver slots in `conventions` (e.g. 1 if
    /// conventions[0] is the receiver, and `args` are the non-receiver params).
    pub(crate) fn lower_call_args(
        &mut self,
        args: &[HirCallArg],
        conventions: &[ParamConvention],
        offset: usize,
    ) -> Vec<CallArg> {
        let convs: Vec<ParamConvention> = (0..args.len())
            .map(|i| {
                conventions
                    .get(offset + i)
                    .copied()
                    .unwrap_or(ParamConvention::Borrow)
            })
            .collect();
        self.prepare_closure_arg_snapshots(None, args, &convs);
        args.iter()
            .enumerate()
            .map(|(i, arg)| {
                let conv = conventions
                    .get(offset + i)
                    .copied()
                    .unwrap_or(ParamConvention::Borrow);
                self.prepare_bound_call_arg(arg.value, conv)
            })
            .collect()
    }

    /// Lower a call's explicit arguments AND fill in defaults, producing one
    /// `CallArg` per (non-receiver) parameter in declaration order.
    ///
    /// Unlike `lower_call_args` + `expand_default_args`, this uses
    /// `arg_binding::bind_arguments`, so defaulted parameters may be skipped
    /// anywhere (leading/middle/trailing), not just at the trailing end. Each
    /// explicit argument is lowered with the convention of the parameter it
    /// actually binds to. Explicit arguments are evaluated in source order
    /// (left-to-right); defaults are lowered afterward, in their slots.
    ///
    /// `conventions`/`conv_offset` index the callee's full convention list,
    /// `conv_offset` skipping any receiver slot.
    pub(crate) fn lower_call_args_bound(
        &mut self,
        args: &[HirCallArg],
        callee_entity: Entity,
        conventions: &[ParamConvention],
        conv_offset: usize,
        callee_type_args: &[TyId],
    ) -> Vec<CallArg> {
        self.lower_call_args_instantiated(
            args,
            callee_entity,
            conventions,
            conv_offset,
            callee_type_args,
            callee_type_args,
        )
    }

    /// [`Self::lower_call_args_bound`] with the callee's full instantiation
    /// (`instantiation`, aligned with its MIR type params) given apart from
    /// the default-argument substitution args: an init's own default args
    /// stay unsubstituted, but its owner's params still decide which
    /// arguments are refs.
    pub(crate) fn lower_call_args_instantiated(
        &mut self,
        args: &[HirCallArg],
        callee_entity: Entity,
        conventions: &[ParamConvention],
        conv_offset: usize,
        callee_type_args: &[TyId],
        instantiation: &[TyId],
    ) -> Vec<CallArg> {
        // Snapshot the parameter shape (owned) so the world borrow is released
        // before we lower any argument expressions.
        let shape: Option<Vec<kestrel_ast_builder::AstParam>> = self
            .ctx
            .world
            .get::<Callable>(callee_entity)
            .map(|c| c.params.clone());
        let Some(shape) = shape else {
            // No parameter metadata: lower in source order (no defaults to fill).
            return self.lower_call_args(args, conventions, conv_offset);
        };

        let bind_params: Vec<BindParam> = shape.iter().map(BindParam::of).collect();
        let arg_labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
        let plan = match bind_arguments(&bind_params, &arg_labels) {
            Ok(plan) => plan,
            // Binding was already validated during inference; if it somehow fails
            // here, fall back to the legacy positional path rather than panic.
            Err(_) => {
                let mut ca = self.lower_call_args(args, conventions, conv_offset);
                self.expand_default_args(
                    &mut ca,
                    callee_entity,
                    args.len(),
                    conventions,
                    conv_offset,
                    callee_type_args,
                );
                return ca;
            },
        };

        // For each explicit (source) arg, the parameter slot it binds to — used
        // to pick its convention. `bind_arguments` forbids reordering, so source
        // order maps to slots monotonically.
        let mut arg_slot = vec![0usize; args.len()];
        for (pi, binding) in plan.iter().enumerate() {
            if let Binding::Arg(ai) = binding {
                arg_slot[*ai] = pi;
            }
        }

        let arg_convs =
            self.explicit_arg_conventions(args, Some(callee_entity), conventions, conv_offset);
        self.prepare_closure_arg_snapshots(None, args, &arg_convs);

        // Lower explicit args in source order, each with its bound param's convention.
        let mut prepared = Vec::with_capacity(args.len());
        for (ai, (arg, &conv)) in args.iter().zip(&arg_convs).enumerate() {
            let slot = conv_offset + arg_slot[ai];
            if self.param_instantiated_at_ref(callee_entity, slot, instantiation) {
                prepared.push(self.prepare_ref_instantiated_arg(arg.value, conv));
                continue;
            }
            prepared.push(self.prepare_bound_call_arg(arg.value, conv));
        }

        // Assemble in parameter order: explicit args via a source-order cursor,
        // defaults lowered into their slots.
        let mut prepared = prepared.into_iter();
        let mut result = Vec::with_capacity(plan.len());
        for (pi, binding) in plan.iter().enumerate() {
            match binding {
                Binding::Arg(_) => {
                    if let Some(arg) = prepared.next() {
                        result.push(arg);
                    }
                },
                Binding::Default => {
                    let Some(default_entity) = shape[pi].default_entity else {
                        continue; // required-but-missing: impossible post-typecheck
                    };
                    let conv = conventions
                        .get(conv_offset + pi)
                        .copied()
                        .unwrap_or(ParamConvention::Borrow);
                    result.push(self.lower_default_call_arg(
                        default_entity,
                        callee_type_args,
                        conv,
                    ));
                },
            }
        }
        result
    }

    /// Whether the callee's param `slot` is one of its type params that this
    /// call instantiates at a ref (`take[&mutating StringBuilder](r)`).
    /// `type_args` must be the callee's whole instantiation, aligned with its
    /// MIR type params (an init's include its owner's); any other list is
    /// ignored rather than misread.
    fn param_instantiated_at_ref(&self, callee: Entity, slot: usize, type_args: &[TyId]) -> bool {
        let Some(f) = self.ctx.module.functions.get(&callee) else {
            return false;
        };
        if type_args.is_empty() || type_args.len() != f.type_params.len() {
            return false;
        }
        let Some(param_ty) = f.params.get(slot).map(|p| p.ty) else {
            return false;
        };
        let MirTy::TypeParam(tp) = *self.ctx.module.ty_arena.get(param_ty) else {
            return false;
        };
        let Some(index) = f.type_params.iter().position(|p| p.entity == tp) else {
            return false;
        };
        matches!(
            self.ctx.module.ty_arena.get(type_args[index]),
            MirTy::Ref { .. }
        )
    }

    /// An argument for a type param instantiated at a ref: the argument IS
    /// the ref, so pass the binding's view of its pointee as-is, like a ref
    /// struct slot (`prep_ref_slot_element`). The value path would copy the
    /// POINTEE, and the callee would then write to the copy.
    fn prepare_ref_instantiated_arg(&mut self, expr: HirExprId, conv: ParamConvention) -> CallArg {
        let value = self.lower_expr_for_borrow(expr);
        CallArg {
            value,
            convention: conv,
        }
    }

    /// The convention each EXPLICIT argument binds to, in source order —
    /// the same label binding `lower_call_args_bound` uses (defaults may be
    /// skipped anywhere); positional when the callee has no parameter shape.
    pub(crate) fn explicit_arg_conventions(
        &self,
        args: &[HirCallArg],
        callee_entity: Option<Entity>,
        conventions: &[ParamConvention],
        conv_offset: usize,
    ) -> Vec<ParamConvention> {
        let conv_at = |slot: usize| {
            conventions
                .get(conv_offset + slot)
                .copied()
                .unwrap_or(ParamConvention::Borrow)
        };
        let plan = callee_entity
            .and_then(|e| self.ctx.world.get::<Callable>(e))
            .and_then(|c| {
                let params: Vec<BindParam> = c.params.iter().map(BindParam::of).collect();
                let labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
                bind_arguments(&params, &labels).ok()
            });
        let Some(plan) = plan else {
            return (0..args.len()).map(conv_at).collect();
        };
        let mut convs = vec![ParamConvention::Borrow; args.len()];
        for (pi, binding) in plan.iter().enumerate() {
            if let Binding::Arg(ai) = binding {
                convs[*ai] = conv_at(pi);
            }
        }
        convs
    }

    /// Call-time value semantics for a closure literal argument that reads a
    /// local which a `mutating` argument (or receiver) of the SAME call
    /// borrows: `two(x, { x })`. The plain-argument rule
    /// (`snapshot_overlapping_borrows`) gives a borrowed argument the value
    /// at the call; a view closure reads later, inside the callee, so it gets
    /// a copy of the local taken now — BEFORE any argument opens its mutable
    /// borrow (reading the slot after that is the exclusivity violation that
    /// used to ICE, fuzz H12). The copy lives in a scope-tracked slot like a
    /// `let`; `lower_closure_expr` captures it in place of the local.
    ///
    /// Same exemptions as plain arguments: a `not Copyable` or mono-dependent
    /// type keeps the alias. Idempotent per closure, so a site that already
    /// ran it with the receiver can call the arg lowerers afterwards.
    pub(crate) fn prepare_closure_arg_snapshots(
        &mut self,
        receiver: Option<(HirExprId, ParamConvention)>,
        args: &[HirCallArg],
        arg_convs: &[ParamConvention],
    ) {
        let items: Vec<(HirExprId, ParamConvention)> = receiver
            .into_iter()
            .chain(args.iter().map(|a| a.value).zip(arg_convs.iter().copied()))
            .collect();
        let mut_roots: Vec<HirLocalId> = items
            .iter()
            .filter(|(_, c)| *c == ParamConvention::MutBorrow)
            .filter_map(|&(e, _)| self.hir_place_root(e))
            .collect();
        if mut_roots.is_empty() {
            return;
        }
        for &(expr, conv) in &items {
            if conv == ParamConvention::MutBorrow
                || self.closure_arg_snapshots.contains_key(&expr)
                || !matches!(self.hir.exprs[expr], HirExpr::Closure { .. })
            {
                continue;
            }
            let mut locals: Vec<HirLocalId> = self
                .captures
                .get(expr)
                .iter()
                .filter(|cp| cp.kind == CaptureKind::Read && mut_roots.contains(&cp.key.root))
                .map(|cp| cp.key.root)
                .collect();
            locals.dedup();
            let snaps: Vec<(HirLocalId, ValueId)> = locals
                .into_iter()
                .filter_map(|local| self.snapshot_local(local).map(|copy| (local, copy)))
                .collect();
            if !snaps.is_empty() {
                self.closure_arg_snapshots.insert(expr, snaps);
            }
        }
    }

    /// The local a place expression (`x`, `x.a.b`, `x.0`, `&x`) is rooted at.
    fn hir_place_root(&self, mut expr: HirExprId) -> Option<HirLocalId> {
        loop {
            match &self.hir.exprs[expr] {
                HirExpr::Local(local, _) => return Some(*local),
                HirExpr::Field { base, .. } | HirExpr::TupleIndex { base, .. } => expr = *base,
                HirExpr::Borrow { inner, .. } => expr = *inner,
                _ => return None,
            }
        }
    }

    /// Copy an address-bound local into a fresh scope-tracked slot; `None`
    /// when the local has no slot or its type must not be duplicated here.
    fn snapshot_local(&mut self, local: HirLocalId) -> Option<ValueId> {
        let Some(LocalBinding::Var(addr)) = self.local_map.get(&local).copied() else {
            return None;
        };
        let ty = self.resolve_local_type(local);
        if self.is_non_copyable(ty) || self.copy_behavior_is_mono_dependent(ty) {
            return None;
        }
        let src = self.whole_slot_addr(addr);
        let value = self.emit_load(src, ty);
        let copy = self.emit_uninit(ty);
        self.emit_store_init(copy, value);
        let flag = self.maybe_alloc_var_flag(ty);
        self.track_var(copy, ty, None, flag);
        Some(copy)
    }

    /// Lower call args with Borrow convention for all params.
    /// Used for indirect/closure calls where the callee's conventions
    /// aren't known at the call site.
    ///
    /// Goes through `prepare_call_arg_for_expr` like every other arg path.
    /// Lowering the expression to a VALUE first and borrowing the result is
    /// wrong for a local held in an address slot: the value read is a
    /// *consuming* read, so it takes the local out of its slot and leaves it
    /// uninit, and the call then borrows the temporary rather than the slot.
    /// Any later use of that local reads vacated storage — the shape behind
    /// `Slice.first(where:)`'s `predicate(elem)` followed by `.Some(elem)`.
    /// The place path borrows the slot in place and never vacates it.
    pub(crate) fn lower_call_args_default(&mut self, args: &[HirCallArg]) -> Vec<CallArg> {
        args.iter()
            .map(|arg| self.prepare_call_arg_for_expr(arg.value, ParamConvention::Borrow))
            .collect()
    }

    /// Fill in missing default arguments by inline-lowering each default
    /// expression into the current function body.
    /// `conventions` and `conv_offset` index into the callee's param
    /// conventions so defaults get the right Borrow/Consuming treatment.
    pub(crate) fn expand_default_args(
        &mut self,
        call_args: &mut Vec<CallArg>,
        callee_entity: Entity,
        explicit_count: usize,
        conventions: &[ParamConvention],
        conv_offset: usize,
        callee_type_args: &[TyId],
    ) {
        let Some(callable) = self.ctx.world.get::<Callable>(callee_entity) else {
            return;
        };
        if explicit_count >= callable.params.len() {
            return;
        }

        let defaults: Vec<Entity> = callable.params[explicit_count..]
            .iter()
            .filter_map(|p| p.default_entity)
            .collect();

        for (di, default_entity) in defaults.into_iter().enumerate() {
            let conv = conventions
                .get(conv_offset + explicit_count + di)
                .copied()
                .unwrap_or(ParamConvention::Borrow);
            let arg = self.lower_default_call_arg(default_entity, callee_type_args, conv);
            call_args.push(arg);
        }
    }

    /// One defaulted argument, inline-lowered and prepared for `conv`. A
    /// default that peeled through `Indirection` is already the borrowed
    /// view; anything else is prepared like a written argument.
    fn lower_default_call_arg(
        &mut self,
        default_entity: Entity,
        callee_type_args: &[TyId],
        conv: ParamConvention,
    ) -> CallArg {
        let param_ty = resolve_type_annotation(self.ctx, default_entity);
        let (value, peeled) =
            self.lower_default_arg_inline(default_entity, param_ty, callee_type_args, conv);
        if peeled {
            return CallArg {
                value,
                convention: conv,
            };
        }
        self.prepare_call_arg(value, conv)
    }

    /// Build the type substitution (#148) mapping the callee's type params to a
    /// call site's concrete type args, for inline-lowering a default-argument
    /// expression. `default_entity` is the defaulted PARAM; its parent is the
    /// callee, whose `TypeParams` are zipped positionally with `callee_type_args`.
    /// Returns `None` (no substitution) when the callee is non-generic or no
    /// args were supplied.
    fn default_arg_subst_map(
        &self,
        default_entity: Entity,
        callee_type_args: &[TyId],
    ) -> Option<kestrel_mir::SubstMap> {
        if callee_type_args.is_empty() {
            return None;
        }
        let callee = self.ctx.world.parent_of(default_entity)?;
        let tps = self
            .ctx
            .world
            .get::<kestrel_ast_builder::TypeParams>(callee)?;
        let mut subst = kestrel_mir::SubstMap::new();
        for (&tp, &arg) in tps.0.iter().zip(callee_type_args.iter()) {
            subst.type_params.insert(tp, arg);
        }
        (!subst.type_params.is_empty()).then_some(subst)
    }

    pub(crate) fn lower_default_arg_inline(
        &mut self,
        default_entity: Entity,
        _param_ty: TyId,
        callee_type_args: &[TyId],
        conv: ParamConvention,
    ) -> (ValueId, bool) {
        let Some(default_hir) = self.ctx.query.query(LowerBody {
            entity: default_entity,
            root: self.ctx.root,
        }) else {
            // The parameter has a default value but no lowerable body — a
            // structural inconsistency (a type error would still yield a body
            // with error nodes), so surface it instead of silently substituting
            // a garbage value.
            let span = self
                .ctx
                .world
                .get::<DeclSpan>(default_entity)
                .map(|s| s.0.clone())
                .unwrap_or_else(|| Span::synthetic(0));
            self.ctx.query.accumulate(
                Diagnostic::error()
                    .with_message("could not lower the default argument value")
                    .with_labels(vec![
                        Label::primary(span.file_id, span.range())
                            .with_message("default value could not be lowered to MIR"),
                    ]),
            );
            return (self.emit_literal(Immediate::error()), false);
        };
        // A default whose expression calls its own function relying on that
        // same default (`func f(x: Int64 = f()) -> Int64`) would inline
        // forever. Report the cycle once and substitute an error value.
        if INLINING_DEFAULTS.with(|s| s.borrow().contains(&default_entity)) {
            let span = default_hir
                .tail_expr
                .map(|e| crate::body::expr_span(&default_hir, e))
                .unwrap_or_else(|| Span::synthetic(0));
            self.ctx.query.accumulate(
                Diagnostic::error()
                    .with_code("E631")
                    .with_message("default argument value depends on itself")
                    .with_labels(vec![
                        Label::primary(span.file_id, span.range()).with_message(
                            "evaluating this default calls the function with the same default",
                        ),
                    ])
                    .with_notes(vec![
                        "pass the argument explicitly in the recursive call".into(),
                    ]),
            );
            return (self.emit_literal(Immediate::error()), false);
        }
        INLINING_DEFAULTS.with(|s| s.borrow_mut().push(default_entity));
        let _inlining = kestrel_hecs::guard::OnDrop::new(|| {
            INLINING_DEFAULTS.with(|s| {
                s.borrow_mut().pop();
            });
        });
        let default_typed = self.ctx.query.query(InferBody {
            entity: default_entity,
            root: self.ctx.root,
        });

        let tail = default_hir.tail_expr;

        let saved_hir = std::mem::replace(&mut self.hir, HirRef::Owned(default_hir));
        let saved_typed = std::mem::replace(&mut self.typed, default_typed.map(TypedRef::Owned));
        let default_flow = self.ctx.query.query(InitFlow {
            entity: default_entity,
            root: self.ctx.root,
        });
        let saved_flow = std::mem::replace(&mut self.init_flow, default_flow);
        let saved_local_map = std::mem::take(&mut self.local_map);
        // The default body was inferred against the callee's generic type params;
        // substitute them to this call's concrete args so the callee's TypeParam
        // doesn't leak into the caller's body (#148). Nested default lowering is
        // not possible (a default expr can't itself call with defaults mid-lower
        // in a way that re-enters here before restore), so a plain save/restore
        // of the scalar field is sufficient.
        let saved_subst = self.default_arg_subst.replace(
            self.default_arg_subst_map(default_entity, callee_type_args)
                .unwrap_or_default(),
        );

        // Create values for the default body's HIR locals
        let default_locals: Vec<_> = self
            .hir
            .locals
            .iter()
            .map(|(id, l)| (id, l.clone()))
            .collect();
        for (hir_id, _local) in &default_locals {
            let ty = self.resolve_local_type(*hir_id);
            let val = self.alloc_value_auto(ty);
            self.local_map
                .insert(*hir_id, crate::body::LocalBinding::Ssa(val));
        }

        // A borrowed param's default may peel through `Indirection`, like a
        // written argument (`prepare_bound_call_arg`).
        let peels = tail.and_then(|t| self.arg_indirection_peels_of(t).map(|p| (t, p)));
        let result = match (tail, peels) {
            (_, Some((tail_id, peels))) => (
                self.lower_indirection_chain(tail_id, &peels, conv == ParamConvention::MutBorrow),
                true,
            ),
            (Some(tail_id), None) => (self.lower_expr(tail_id), false),
            (None, None) => (self.emit_literal(Immediate::unit()), false),
        };

        self.hir = saved_hir;
        self.typed = saved_typed;
        self.init_flow = saved_flow;
        self.local_map = saved_local_map;
        self.default_arg_subst = saved_subst;

        result
    }

    /// Look up param conventions for a callee from its FunctionDef or ECS Callable.
    pub(crate) fn collect_conventions(&self, callee_entity: Entity) -> Vec<ParamConvention> {
        // Try MIR FunctionDef first
        if let Some(callee) = self.ctx.module.functions.get(&callee_entity) {
            return callee.params.iter().map(|p| p.convention).collect();
        }
        // ECS fallback
        let Some(callable) = self.ctx.world.get::<Callable>(callee_entity) else {
            return Vec::new();
        };
        let attrs = attrs_of(&self.ctx.query, callee_entity);
        conventions_from_callable(callable, attrs.is_extern() || attrs.is_export())
    }

    /// Look up param conventions for a witness (protocol method) call.
    pub(crate) fn collect_witness_conventions(
        &self,
        protocol: Entity,
        method: &WitnessMethodKey,
    ) -> Vec<ParamConvention> {
        let Some(method_entity) = self.find_protocol_method_entity(protocol, method) else {
            return Vec::new();
        };
        let Some(callable) = self.ctx.world.get::<Callable>(method_entity) else {
            return Vec::new();
        };
        conventions_from_callable(callable, false)
    }

    /// The witness key and requirement entity a `ProtocolCall` dispatches
    /// through — the ONE derivation shared by call lowering and the move
    /// checker. A desugaring that names its `requirement` is keyed by that
    /// requirement; only an untagged call (no stdlib tag) falls back to its
    /// written name and call-site labels.
    /// The requirement entity of a `?.` bind's settled mode, if `expr` is one.
    pub(crate) fn chain_requirement(&self, expr: HirExprId) -> Option<Entity> {
        let builtin = self.typed.as_ref()?.chain_requirement(expr)?;
        self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin,
            root: self.ctx.root,
        })
    }

    pub(crate) fn protocol_call_target(
        &self,
        requirement: Option<Entity>,
        protocol: Entity,
        method_name: &str,
        args: &[HirCallArg],
    ) -> (WitnessMethodKey, Option<Entity>) {
        if let Some(requirement) = requirement {
            return (self.ctx.witness_method_key(requirement), Some(requirement));
        }
        kestrel_debug::ktrace!(
            "witness-bind",
            "untagged protocol call `{method_name}`: keyed by written name + labels"
        );
        let labels = args.iter().map(|a| a.label.clone()).collect();
        let key = WitnessMethodKey::new(method_name, labels);
        let entity = self.find_protocol_method_entity(protocol, &key);
        (key, entity)
    }

    pub(crate) fn find_protocol_method_entity(
        &self,
        protocol: Entity,
        method: &WitnessMethodKey,
    ) -> Option<Entity> {
        // A ref accessor slot (`value.ref`) names the requirement's
        // RefAccessor child, which carries the ref return.
        if let Some((member, mutating)) = crate::context::parse_ref_witness_name(&method.name) {
            let key = WitnessMethodKey::new(member.to_string(), method.labels.clone());
            let parent = self.find_protocol_method_entity(protocol, &key)?;
            return self.ctx.find_ref_accessor_child(parent, mutating);
        }
        // Unfiltered: type inference already checked visibility, and a
        // root-context filter hides `internal`/`fileprivate` extension
        // methods, losing their conventions (a `mutating` receiver lowered
        // as a borrow).
        let map = self.ctx.query.query(kestrel_name_res::ProtocolMembers {
            protocol,
            root: self.ctx.root,
        });
        for member in map.named(&method.name) {
            if let Some(callable) = self.ctx.world.get::<Callable>(member.entity) {
                let member_labels: Vec<Option<&str>> =
                    callable.params.iter().map(|p| p.label.as_deref()).collect();
                let key_labels: Vec<Option<&str>> =
                    method.labels.iter().map(|l| l.as_deref()).collect();
                if member_labels == key_labels {
                    return Some(member.entity);
                }
            } else if method.labels.is_empty() {
                return Some(member.entity);
            }
        }
        None
    }

    /// The member of a protocol EXTENSION that `method` names — an
    /// extension-only place or method, which a witness table also carries
    /// but [`Self::find_protocol_method_entity`] (requirements only) can't
    /// see. A ref slot (`alias.ref`) answers with its RefAccessor child.
    pub(crate) fn find_protocol_extension_member(
        &self,
        protocol: Entity,
        method: &WitnessMethodKey,
    ) -> Option<Entity> {
        if let Some((member, mutating)) = crate::context::parse_ref_witness_name(&method.name) {
            let key = WitnessMethodKey::new(member.to_string(), method.labels.clone());
            let parent = self.find_protocol_extension_member(protocol, &key)?;
            return self.ctx.find_ref_accessor_child(parent, mutating);
        }
        let extensions = self
            .ctx
            .query
            .query(kestrel_name_res::extensions::ExtensionsFor {
                target: protocol,
                root: self.ctx.root,
            });
        extensions.iter().find_map(|&ext| {
            self.ctx
                .world
                .children_of(ext)
                .iter()
                .copied()
                .find(|&child| {
                    kestrel_name_res::helpers::member_lookup_name(&self.ctx.query, child)
                        == Some(method.name.as_str())
                        && self
                            .ctx
                            .world
                            .get::<Callable>(child)
                            .map_or(method.labels.is_empty(), |c| {
                                c.params.iter().map(|p| &p.label).eq(method.labels.iter())
                            })
                })
        })
    }

    /// Unified type-arg resolution for calls.
    pub(crate) fn resolve_call_type_args(
        &mut self,
        expr_id: HirExprId,
        callee_expr: HirExprId,
        callee_entity: Entity,
        is_init: bool,
    ) -> Vec<TyId> {
        let mut type_args = self.resolve_type_args(expr_id);

        let callee_is_call = matches!(self.hir.exprs[callee_expr], HirExpr::Call { .. });
        if type_args.is_empty() && !is_init && !callee_is_call {
            type_args = self.resolve_type_args(callee_expr);
        }

        // Inference records every call's type args (owner's then own); an
        // `Error` arg is a failed inference already diagnosed — drop it.
        type_args.retain(|&a| !matches!(self.ctx.module.ty_arena.get(a), MirTy::Error));

        if type_args.is_empty() {
            type_args = self.infer_parent_type_args(callee_entity, expr_id, callee_expr);
        }

        type_args
    }

    fn infer_parent_type_args(
        &mut self,
        func_entity: Entity,
        expr_id: HirExprId,
        callee_expr: HirExprId,
    ) -> Vec<TyId> {
        let _parent = if let Some(func_def) = self.ctx.module.functions.get(&func_entity) {
            if func_def.type_params.is_empty() {
                return Vec::new();
            }
            match &func_def.kind {
                kestrel_mir::item::function::FunctionKind::StaticMethod { parent }
                | kestrel_mir::item::function::FunctionKind::Method { parent, .. }
                | kestrel_mir::item::function::FunctionKind::Initializer { parent } => *parent,
                _ => return Vec::new(),
            }
        } else {
            let Some(parent) = self.ctx.world.parent_of(func_entity) else {
                return Vec::new();
            };
            match self.ctx.world.get::<NodeKind>(parent) {
                Some(NodeKind::Struct | NodeKind::Enum) => parent,
                Some(NodeKind::Extension) => {
                    match self
                        .ctx
                        .query
                        .query(kestrel_name_res::ExtensionTargetEntity {
                            extension: parent,
                            root: self.ctx.root,
                        }) {
                        Some(target) => target,
                        None => return Vec::new(),
                    }
                },
                _ => return Vec::new(),
            }
        };

        let result_ty = self.resolve_expr_type(expr_id);
        match self.ctx.module.ty_arena.get(result_ty) {
            MirTy::Named { type_args, .. } if !type_args.is_empty() => type_args.clone(),
            _ => {
                let callee_ty = self.resolve_expr_type(callee_expr);
                match self.ctx.module.ty_arena.get(callee_ty) {
                    MirTy::Named { type_args, .. } if !type_args.is_empty() => type_args.clone(),
                    _ => Vec::new(),
                }
            },
        }
    }

    pub(crate) fn is_init_function(&self, entity: Entity) -> Option<Entity> {
        if let Some(f) = self.ctx.module.functions.get(&entity) {
            match f.kind {
                kestrel_mir::item::function::FunctionKind::Initializer { parent } => Some(parent),
                _ => None,
            }
        } else if self.ctx.world.get::<NodeKind>(entity) == Some(&NodeKind::Initializer) {
            self.ctx.world.parent_of(entity)
        } else {
            None
        }
    }
}
