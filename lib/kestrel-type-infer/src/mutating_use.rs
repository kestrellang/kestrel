//! Which operands an expression uses mutably — the one definition shared by
//! closure capture planning (a mutated capture is a `Write` capture, which is
//! what E603 rejects in a normal closure) and the access-mode analyzer
//! (E203–E207: a mutated operand must be a mutable place).
//!
//! A write is not only `x = v`. A call mutates its receiver when the method is
//! `mutating` (`xs.append(1)`, and `x += 1`, which desugars to a `mutating`
//! protocol requirement), an argument passed to a `mutating` parameter, and
//! the base of a `modifying` member read. Two hand-written walks that each
//! knew only `Assign` let all three slip past E603.

use kestrel_ast::AstType;
use kestrel_ast_builder::arg_binding::{BindArg, BindParam, Binding, bind_arguments};
use kestrel_ast_builder::{Callable, MutatingRead, Name, NodeKind, ReceiverKind, TypeAnnotation};
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::body::{HirBody, HirCallArg, HirExpr, HirExprId};

use crate::result::{ResolvedTy, TypedBody};

/// How an operand is used mutably.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MutatingOperand {
    /// The receiver of a `mutating` method. A temporary receiver is fine
    /// (the call owns it); a named place must be mutable.
    Receiver,
    /// The base of a `modifying` field or subscript read (`c.next`, `c(i)`).
    ModifyingBase,
    /// An argument to a `mutating` parameter. It must be a mutable place.
    Arg,
}

/// The declaration a call expression dispatches to: the callee of a `Call` (the
/// chosen init for a construction, the struct itself for a memberwise one), the
/// resolved method of a `MethodCall`, the requirement of a `ProtocolCall`, or
/// the case or static member of an implicit member call.
pub fn call_target(
    world: &QueryContext<'_>,
    typed: &TypedBody,
    hir: &HirBody,
    root: Entity,
    expr: HirExprId,
) -> Option<Entity> {
    match &hir.exprs[expr] {
        HirExpr::Call { callee, .. } => {
            if let Some(&entity) = typed.resolutions.get(&expr) {
                return Some(entity);
            }
            // `s.mk()()` calls the closure `mk` returned; what is recorded on
            // the callee is the inner call's own target.
            if is_call(hir, *callee) {
                return None;
            }
            match &hir.exprs[*callee] {
                HirExpr::Def(entity, _, _) => Some(*entity),
                _ => typed.resolutions.get(callee).copied(),
            }
        },
        HirExpr::MethodCall { .. } | HirExpr::ImplicitMember { .. } => {
            typed.resolutions.get(&expr).copied()
        },
        HirExpr::ProtocolCall { .. } => protocol_call_method(world, typed, hir, root, expr),
        _ => None,
    }
}

/// Whether `expr` is itself a call.
pub fn is_call(hir: &HirBody, expr: HirExprId) -> bool {
    match &hir.exprs[expr] {
        HirExpr::Sugar { inner, .. } => is_call(hir, *inner),
        HirExpr::Call { .. } | HirExpr::MethodCall { .. } | HirExpr::ProtocolCall { .. } => true,
        _ => false,
    }
}

/// The requirement a `ProtocolCall` (`expr`) dispatches through. A `?.`
/// bind's is the mode inference settled on; a tagged desugaring names its
/// own; only an untagged call (no stdlib tag) is matched by written name AND
/// call-site labels.
pub fn protocol_call_method(
    world: &QueryContext<'_>,
    typed: &TypedBody,
    hir: &HirBody,
    root: Entity,
    expr: HirExprId,
) -> Option<Entity> {
    let HirExpr::ProtocolCall {
        protocol,
        method,
        requirement,
        args,
        ..
    } = &hir.exprs[expr]
    else {
        return None;
    };
    if let Some(builtin) = typed.chain_requirement(expr) {
        return world.query(kestrel_name_res::ResolveBuiltin { builtin, root });
    }
    if let Some(requirement) = requirement {
        return Some(*requirement);
    }
    let name = method.as_str_or_empty();
    let labels: Vec<Option<String>> = args.iter().map(|a| a.label.clone()).collect();
    world.children_of(*protocol).iter().copied().find(|&c| {
        world.get::<NodeKind>(c) == Some(&NodeKind::Function)
            && world.get::<Name>(c).is_some_and(|n| n.0 == name)
            && world.get::<Callable>(c).is_some_and(|callable| {
                callable
                    .params
                    .iter()
                    .map(|p| p.label.clone())
                    .eq(labels.iter().cloned())
            })
    })
}

/// The operands `expr` uses mutably, with how. Empty for anything that isn't
/// a call or a `modifying` member read.
pub fn mutating_operands(
    world: &QueryContext<'_>,
    typed: &TypedBody,
    hir: &HirBody,
    root: Entity,
    expr: HirExprId,
) -> Vec<(HirExprId, MutatingOperand)> {
    let mut out = Vec::new();
    let (receiver, args) = match &hir.exprs[expr] {
        HirExpr::Call { callee, args, .. } => {
            // A read of a `modifying` subscript (`c(i)`) mutates its base.
            if is_modifying_read(world, typed, expr) {
                out.push((*callee, MutatingOperand::ModifyingBase));
            }
            (None, args)
        },
        HirExpr::MethodCall { receiver, args, .. }
        | HirExpr::ProtocolCall { receiver, args, .. } => (Some(*receiver), args),
        HirExpr::ImplicitMember {
            args: Some(args), ..
        } => (None, args),
        // A read of a `modifying` member (`c.next`) mutates its base.
        HirExpr::Field { base, .. } => {
            if is_modifying_read(world, typed, expr) {
                out.push((*base, MutatingOperand::ModifyingBase));
            }
            return out;
        },
        _ => return out,
    };
    let Some(target) = call_target(world, typed, hir, root, expr) else {
        return out;
    };
    // A method-call-shaped `modifying` read (`x.items(i)`) has a `mutating`
    // receiver on its `Callable`, so the receiver check below covers it.
    let Some(callable) = world.get::<Callable>(target) else {
        out.extend(mutating_field_args(world, target, args));
        return out;
    };
    if let Some(recv) = receiver
        && matches!(callable.receiver, Some(ReceiverKind::Mutating))
    {
        out.push((recv, MutatingOperand::Receiver));
    }
    let params: Vec<BindParam> = callable.params.iter().map(BindParam::of).collect();
    let labels: Vec<BindArg> = args.iter().map(BindArg::from).collect();
    // Arguments that don't bind are reported by inference.
    let Ok(plan) = bind_arguments(&params, &labels) else {
        return out;
    };
    for (param, binding) in callable.params.iter().zip(plan) {
        let Binding::Arg(i) = binding else {
            continue;
        };
        let arg = args[i].value;
        // A `mutating` closure-typed parameter means the callee calls the
        // closure exclusively, not that it writes the caller's binding: the
        // mutable place is the closure's own environment (E625's pairing).
        let closure_value = matches!(
            typed.expr_types.get(&arg),
            Some(ResolvedTy::Function { .. } | ResolvedTy::Closure { .. })
        );
        let mutated = param.is_mut && !param.is_consuming && !closure_value;
        // An enum case keeps its payload's `&mutating T` type as written.
        if mutated || param.ty.as_ref().is_some_and(is_mutating_ref) {
            out.push((arg, MutatingOperand::Arg));
        }
    }
    out
}

fn is_mutating_ref(ty: &AstType) -> bool {
    matches!(ty.param_ref(), Some((_, true)))
}

/// The memberwise-init arguments stored in `&mutating T` fields: the struct
/// writes through them later, so each must be a mutable place now.
fn mutating_field_args(
    world: &QueryContext<'_>,
    target: Entity,
    args: &[HirCallArg],
) -> Vec<(HirExprId, MutatingOperand)> {
    if world.get::<NodeKind>(target) != Some(&NodeKind::Struct) {
        return Vec::new();
    }
    let fields = world.children_of(target);
    let mutably_lent = |label: &str| {
        fields.iter().any(|&f| {
            world.get::<NodeKind>(f) == Some(&NodeKind::Field)
                && world.get::<Name>(f).is_some_and(|n| n.0 == label)
                && world
                    .get::<TypeAnnotation>(f)
                    .is_some_and(|t| is_mutating_ref(&t.0))
        })
    };
    args.iter()
        .filter(|a| a.label.as_deref().is_some_and(mutably_lent))
        .map(|a| (a.value, MutatingOperand::Arg))
        .collect()
}

/// Is `expr` a read of a `modifying` field or subscript (one whose getter
/// mutates its receiver)?
pub fn is_modifying_read(world: &QueryContext<'_>, typed: &TypedBody, expr: HirExprId) -> bool {
    typed.resolutions.get(&expr).is_some_and(|&member| {
        world.has::<MutatingRead>(member)
            && matches!(
                world.get::<NodeKind>(member),
                Some(NodeKind::Field | NodeKind::Subscript)
            )
    })
}
