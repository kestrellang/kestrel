//! Function, initializer, and deinit declaration builders.

use kestrel_ast::{AstType, Builtin, PathSegment};
use kestrel_hecs::{Entity, World};
use kestrel_span::Span;
use kestrel_syntax_tree::SyntaxNode;
use kestrel_syntax_tree::SyntaxNodePtr;
use kestrel_syntax_tree::ast::{self, AstNode, HasName, HasStatic, HasUnsafe};
use kestrel_syntax_tree::utils::get_decl_span;

use super::helpers::*;
use super::params::extract_params;
use super::type_param::build_type_parameters;
use crate::ast_type::lower_opt_type;
use crate::components::*;

/// Build a function declaration entity from CST.
///
/// Components: NodeKind::Function, Name, FileId, Vis, Callable,
/// [TypeAnnotation (return)], [Valued (body)], [Static],
/// [TypeParams], [WhereClause], [Attributes], [Documentation]
pub fn build_function(
    world: &mut World,
    node: &ast::FunctionDeclaration,
    parent: Entity,
    file_entity: Entity,
    file_id: usize,
) {
    let syntax = node.syntax();
    let entity = world.spawn();

    world.set(entity, NodeKind::Function);
    world.set(entity, FileId(file_entity));
    world.set(entity, DeclSpan(get_decl_span(syntax, file_id)));
    world.set(entity, CstNode(SyntaxNodePtr::new(syntax)));
    world.set_parent(entity, parent);

    if let Some(name) = node.name_text() {
        world.set(entity, Name(name));
    }

    // Non-static functions inside type declarations are methods. An explicit
    // `mutating`/`consuming` picks the receiver; the default is Borrowing.
    let is_static = node.is_static();
    let parent_is_type = world
        .get::<NodeKind>(parent)
        .is_some_and(NodeKind::is_type_scope);
    let receiver = if is_static || !parent_is_type {
        None
    } else if node.mutating_token().is_some() {
        Some(ReceiverKind::Mutating)
    } else if node.consuming_token().is_some() {
        Some(ReceiverKind::Consuming)
    } else {
        Some(ReceiverKind::Borrowing)
    };

    // Parameters (creates child entities for default value expressions)
    let params = extract_params(world, node.parameter_list(), entity, file_entity, file_id);
    world.set(entity, Callable { params, receiver });

    if let Some(ty) = node
        .return_type()
        .and_then(|r| lower_opt_type(r.ty(), file_id))
    {
        world.set(entity, TypeAnnotation(ty));
    }

    // `{ … }` or `= expr`
    if let Some(body) = node.function_body() {
        if let Some(code_block) = body.code_block() {
            set_block_body(world, entity, &code_block);
        } else {
            world.set(entity, Valued(SyntaxNodePtr::new(body.syntax())));
        }
    }

    if is_static {
        world.set(entity, Static);
    }

    set_visibility(world, entity, node);
    set_attributes(world, entity, node, file_id);
    if node.is_unsafe() {
        world.set(entity, IsUnsafe);
    }
    set_documentation(world, entity, syntax);
    set_where_clause(world, entity, node, file_id);
    build_type_parameters(world, entity, node, file_entity, file_id);
    desugar_opaque_params(world, entity, file_entity, syntax);
    mark_closure_params(world, entity);
}

/// Flag each parameter typed by a generic with a function-type bound
/// (`f: F` with `where F: (T) -> U`, or a desugared `some (T) -> U`), so a
/// trailing closure may fill it even when it is labeled, as for a
/// parameter spelled with a function type. Runs once the where clause is
/// final, after `some` params are desugared.
fn mark_closure_params(world: &mut World, entity: Entity) {
    let (Some(callable), Some(where_clause)) = (
        world.get::<Callable>(entity),
        world.get::<WhereClause>(entity),
    ) else {
        return;
    };
    let bounded: Vec<&str> = where_clause
        .0
        .iter()
        .filter_map(|c| match c {
            WhereConstraint::CallableSignature { subject, .. } => single_name(subject),
            _ => None,
        })
        .collect();
    let receiver = callable.receiver.clone();
    if bounded.is_empty() {
        return;
    }
    let mut params = callable.params.clone();
    let mut changed = false;
    for param in &mut params {
        if let Some(name) = param.ty.as_ref().and_then(single_name)
            && bounded.contains(&name)
        {
            param.closure_bound = true;
            changed = true;
        }
    }
    if changed {
        world.set(entity, Callable { params, receiver });
    }
}

/// The name of a one-segment path type without type arguments (`F`).
fn single_name(ty: &AstType) -> Option<&str> {
    match ty {
        AstType::Named { segments, .. }
            if segments.len() == 1 && segments[0].type_args.is_empty() =>
        {
            Some(segments[0].name.as_str())
        },
        _ => None,
    }
}

/// Point the entity's `Valued` body at a `{ … }` block.
fn set_block_body(world: &mut World, entity: Entity, block: &ast::CodeBlock) {
    world.set(entity, Valued(SyntaxNodePtr::new(block.syntax())));
}

/// Build an initializer declaration entity from CST.
///
/// Components: NodeKind::Initializer, FileId, Vis, Callable,
/// [InitEffect], [TypeAnnotation (return)],
/// [Valued (body)], [TypeParams], [WhereClause], [Attributes], [Documentation]
pub fn build_initializer(
    world: &mut World,
    node: &ast::InitializerDeclaration,
    parent: Entity,
    file_entity: Entity,
    file_id: usize,
) {
    let syntax = node.syntax();
    let entity = world.spawn();

    world.set(entity, NodeKind::Initializer);
    world.set(entity, FileId(file_entity));
    world.set(entity, DeclSpan(get_decl_span(syntax, file_id)));
    world.set(entity, CstNode(SyntaxNodePtr::new(syntax)));
    world.set_parent(entity, parent);

    let params = extract_params(world, node.parameter_list(), entity, file_entity, file_id);
    // Inits always have a `self` receiver (mutating — they're building the instance)
    world.set(
        entity,
        Callable {
            params,
            receiver: Some(ReceiverKind::Mutating),
        },
    );

    // Init effect: `?` (failable) or `throws E` (throwing). The body's
    // return type becomes `()?` or `() throws E`.
    if let Some(effect) = node.init_effect() {
        let effect_span = get_decl_span(effect.syntax(), file_id);
        let unit_ty = AstType::Unit(effect_span.clone());
        if effect.question_token().is_some() {
            world.set(entity, InitEffect::Failable);
            world.set(
                entity,
                TypeAnnotation(AstType::Optional(Box::new(unit_ty), effect_span)),
            );
        } else if let Some(err_ty) = lower_opt_type(effect.ty(), file_id) {
            world.set(entity, InitEffect::Throwing);
            world.set(
                entity,
                TypeAnnotation(AstType::Result {
                    ok: Box::new(unit_ty),
                    err: Box::new(err_ty),
                    span: effect_span,
                }),
            );
        }
    }

    if let Some(block) = node.function_body().and_then(|b| b.code_block()) {
        set_block_body(world, entity, &block);
    }

    set_visibility(world, entity, node);
    set_attributes(world, entity, node, file_id);
    if node.is_unsafe() {
        world.set(entity, IsUnsafe);
    }
    set_documentation(world, entity, syntax);
    set_where_clause(world, entity, node, file_id);
    build_type_parameters(world, entity, node, file_entity, file_id);
    // `init(text: some Str)` is generic exactly like a function's `some P`
    // param; without this the param kept the bare `some` type, so the body
    // couldn't look up members (E106) and no call matched (E113).
    desugar_opaque_params(world, entity, file_entity, syntax);
    mark_closure_params(world, entity);
}

/// Build a deinit declaration entity from CST.
///
/// Components: NodeKind::Deinit, FileId, [Valued (body)], [Attributes]
pub fn build_deinit(
    world: &mut World,
    node: &ast::DeinitDeclaration,
    parent: Entity,
    file_entity: Entity,
    file_id: usize,
) {
    let syntax = node.syntax();
    let entity = world.spawn();

    world.set(entity, NodeKind::Deinit);
    world.set(entity, FileId(file_entity));
    world.set(entity, DeclSpan(get_decl_span(syntax, file_id)));
    world.set(entity, CstNode(SyntaxNodePtr::new(syntax)));
    world.set_parent(entity, parent);

    // Deinits receive &var self. The caller owns the memory and handles
    // deallocation after the deinit body runs cleanup.
    world.set(
        entity,
        Callable {
            params: Vec::new(),
            receiver: Some(ReceiverKind::Mutating),
        },
    );

    if let Some(block) = node.function_body().and_then(|b| b.code_block()) {
        set_block_body(world, entity, &block);
    }
    set_attributes(world, entity, node, file_id);
}

/// Split a bound list into its protocol bounds and the extra constraints its
/// function-type bounds desugar to. `some (A) -> R` names a calling protocol
/// by the function type's kind (`Callable`, `MutatingCallable` for
/// `mutating`, `ConsumingCallable` for `consuming`), pins its `Args` /
/// `Result`, and relaxes the implicit `Static` and `Copyable` bounds: a
/// closure that borrows its frame, or a move-only one (`any consuming`, a
/// `mutating` view), can be passed — the generic is a parameter the body
/// calls, never stores or copies.
pub(crate) fn split_fn_bounds(
    subject: &AstType,
    bounds: &[AstType],
    node: SyntaxNodePtr,
) -> (Vec<AstType>, Vec<WhereConstraint>) {
    let mut protocols = Vec::new();
    let mut extra = Vec::new();
    for bound in bounds {
        let AstType::Function {
            kind,
            erased: false,
            params,
            param_conventions,
            return_type,
            span,
        } = bound
        else {
            protocols.push(bound.clone());
            continue;
        };
        protocols.push(AstType::Builtin(kind.calling_protocol(), span.clone()));
        for relaxed in [Builtin::Static, Builtin::Copyable] {
            extra.push(WhereConstraint::NegativeBound {
                subject: subject.clone(),
                protocol: AstType::Builtin(relaxed, span.clone()),
                node,
            });
        }
        extra.push(WhereConstraint::CallableSignature {
            subject: subject.clone(),
            args: callable_args_tuple(params, param_conventions, span),
            result: return_type.as_ref().clone(),
            written: bound.clone(),
            node,
        });
    }
    (protocols, extra)
}

/// The `Args` tuple of a function-type bound: each parameter, behind a
/// reference when it takes one (`mutating A` is `&mutating A`). `()` for no
/// parameters, `(A,)` for one.
fn callable_args_tuple(
    params: &[AstType],
    conventions: &[kestrel_ast::ParamConvention],
    span: &Span,
) -> AstType {
    if params.is_empty() {
        return AstType::Unit(span.clone());
    }
    let elems = params
        .iter()
        .enumerate()
        .map(|(i, p)| match conventions.get(i) {
            Some(kestrel_ast::ParamConvention::MutBorrow) => AstType::Ref {
                inner: Box::new(p.clone()),
                mutating: true,
                span: span.clone(),
            },
            Some(kestrel_ast::ParamConvention::Borrow) => AstType::Ref {
                inner: Box::new(p.clone()),
                mutating: false,
                span: span.clone(),
            },
            _ => p.clone(),
        })
        .collect();
    AstType::Tuple(elems, span.clone())
}

/// Desugar `some P` in parameter types to synthetic type parameters.
///
/// `func draw(shape: some Drawable)` becomes:
/// `func draw[__opaque_0: Drawable](shape: __opaque_0)`
///
/// Runs for functions and initializers.
/// Each `some` creates an independent synthetic type parameter.
fn desugar_opaque_params(
    world: &mut World,
    func_entity: Entity,
    file_entity: Entity,
    cst_node: &SyntaxNode,
) {
    let callable = match world.get::<Callable>(func_entity) {
        Some(c) => c.clone(),
        None => return,
    };

    let mut opaque_index = 0u32;
    let mut synthetic_params: Vec<Entity> = Vec::new();
    let mut new_where_constraints: Vec<WhereConstraint> = Vec::new();
    let mut new_callable_params = callable.params.clone();
    let mut changed = false;

    for param in &mut new_callable_params {
        if let Some(AstType::Some {
            bounds,
            negative,
            span,
        }) = &param.ty
        {
            let tp_name = format!("__opaque_{}", opaque_index);
            let tp_span = span.clone();
            opaque_index += 1;

            let tp = world.spawn();
            world.set(tp, NodeKind::TypeParameter);
            world.set(tp, OpaqueTypeParam);
            world.set(tp, Name(tp_name.clone()));
            world.set(tp, FileId(file_entity));
            world.set(tp, DeclSpan(tp_span.clone()));
            world.set(tp, CstNode(SyntaxNodePtr::new(cst_node)));
            world.set_parent(tp, func_entity);
            synthetic_params.push(tp);

            let tp_ast = AstType::Named {
                segments: vec![PathSegment {
                    name: tp_name,
                    type_args: Vec::new(),
                    span: tp_span.clone(),
                }],
                span: tp_span,
            };

            let node = SyntaxNodePtr::new(cst_node);
            let (protocols, signatures) = split_fn_bounds(&tp_ast, bounds, node);
            new_where_constraints.push(WhereConstraint::Bound {
                subject: tp_ast.clone(),
                protocols,
                node: SyntaxNodePtr::new(cst_node),
            });
            new_where_constraints.extend(signatures);

            // `some P and not Copyable` in param position desugars to the
            // existing `where __opaque_N: not Copyable` machinery.
            for negative in negative {
                new_where_constraints.push(WhereConstraint::NegativeBound {
                    subject: tp_ast.clone(),
                    protocol: negative.clone(),
                    node: SyntaxNodePtr::new(cst_node),
                });
            }

            param.ty = Some(tp_ast);
            changed = true;
        }
    }

    if !changed {
        return;
    }

    world.set(
        func_entity,
        Callable {
            params: new_callable_params,
            receiver: callable.receiver,
        },
    );

    if !synthetic_params.is_empty() {
        let combined = match world.get::<TypeParams>(func_entity) {
            Some(existing) => {
                let mut out = existing.0.clone();
                out.extend(synthetic_params);
                out
            },
            None => synthetic_params,
        };
        world.set(func_entity, TypeParams(combined));
    }

    if !new_where_constraints.is_empty() {
        let combined = match world.get::<WhereClause>(func_entity) {
            Some(existing) => {
                let mut out = existing.0.clone();
                out.extend(new_where_constraints);
                out
            },
            None => new_where_constraints,
        };
        world.set(func_entity, WhereClause(combined));
    }
}
