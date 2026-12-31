//! Which arguments a call's ref-carrying result can borrow from.
//!
//! A callee can only hand back a borrow of something its arguments hold, so
//! an argument whose type cannot contain any type the result points at is
//! never a source: in `xs.slice(from: 0, count: 2)`, an `Int64` can't hold
//! an `Array`, so the result borrows `xs` alone.
//!
//! Decided on the call's INSTANCE types (a generic subscript's `I.SeqOutput`
//! is only known there). One algorithm, run over each layer's own type
//! representation through [`RefSourceLayer`]: HIR types for the analyzers
//! (E509) and MIR types for lowering (E494 roots), so the two checks agree.

use std::collections::HashSet;

use kestrel_ast_builder::{LangType, TypeParams};
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::HirTy;
use kestrel_name_res::extensions::resolve_lang_type;
use kestrel_span::Span;

use crate::collect_child_types;

/// How [`ref_source_mask`] sees one type.
pub enum RefShape<T> {
    /// A reference to `T`.
    Ref(T),
    /// A nominal instance. `fields` are its stored fields / payloads with the
    /// type args substituted (`None` when its storage isn't visible, e.g. a
    /// builtin); `args` are the type args.
    Nominal {
        entity: Entity,
        fields: Option<Vec<T>>,
        args: Vec<T>,
    },
    Tuple(Vec<T>),
    /// A raw pointer to `T`: may reach a `T`, but carries no reference.
    Pointer(T),
    /// An unsized run of `T` elements in place (`lang.slice[T]`, the tail of
    /// `Slice[T]`). A reference to it reaches elements that some holder
    /// keeps behind a `Pointer[T]` (an `Array`'s storage).
    Elements(T),
    /// Generic, opaque, existential or closure: may hold or carry anything.
    Opaque,
    /// A primitive or other type holding nothing else.
    Leaf,
}

/// One compiler layer's view of its types, for [`ref_source_mask`].
pub trait RefSourceLayer {
    type Ty: Clone;
    fn shape(&mut self, ty: &Self::Ty) -> RefShape<Self::Ty>;
    /// Structural equality (used for leaves).
    fn same(&self, a: &Self::Ty, b: &Self::Ty) -> bool;
    /// `Pointer[elem]`, when the layer can name it: what a reference to
    /// [`RefShape::Elements`] borrows from.
    fn pointer_to(&mut self, _elem: &Self::Ty) -> Option<Self::Ty> {
        None
    }
}

/// Per argument: may a call returning `result` hand back a borrow of it?
/// Over-approximates (every `true` when the result's pointees are unknown).
pub fn ref_source_mask<L: RefSourceLayer>(
    layer: &mut L,
    result: &L::Ty,
    args: &[L::Ty],
) -> Vec<bool> {
    let mut pointees = Vec::new();
    if !ref_pointees(layer, result, &mut pointees, &mut HashSet::new()) {
        return vec![true; args.len()];
    }
    args.iter()
        .map(|a| {
            pointees
                .iter()
                .any(|p| may_hold(layer, a, p, true, &mut HashSet::new()))
        })
        .collect()
}

/// Whether a value of type `holder` may come to hold a value of type
/// `value` (inline, behind a pointer, or through a stored reference). A
/// call's writable destination whose type can't hold an argument's type is
/// not where that argument comes to rest.
pub fn may_contain<L: RefSourceLayer>(layer: &mut L, holder: &L::Ty, value: &L::Ty) -> bool {
    may_hold(layer, holder, value, true, &mut HashSet::new())
}

/// Whether `holder` declares a reference that could point at (or into) a
/// `value`. A generic or opaque part of `holder` doesn't count: code that only
/// knows it as a `T` has no way to build one around a reference of its own.
pub fn declares_ref_to<L: RefSourceLayer>(layer: &mut L, holder: &L::Ty, value: &L::Ty) -> bool {
    let mut pointees = Vec::new();
    ref_pointees(layer, holder, &mut pointees, &mut HashSet::new());
    pointees
        .iter()
        .any(|p| may_hold(layer, value, p, false, &mut HashSet::new()))
}

/// Whether a `result` built from a borrowed `arg` may point into `arg`'s own
/// storage, not just at what `arg` already refers to: `View { r: &Int64 }`
/// owns no `Int64`, so a `View` made from it can only share its reference.
pub fn may_point_into<L: RefSourceLayer>(layer: &mut L, result: &L::Ty, arg: &L::Ty) -> bool {
    let mut pointees = Vec::new();
    !ref_pointees(layer, result, &mut pointees, &mut HashSet::new())
        || pointees
            .iter()
            .any(|p| may_hold(layer, arg, p, false, &mut HashSet::new()))
}

/// Collects the pointee of every reference a `ty` value carries. `false` =
/// some are unknowable (a closure's captures, an opaque or generic part); the
/// ones that are visible are collected all the same.
fn ref_pointees<L: RefSourceLayer>(
    layer: &mut L,
    ty: &L::Ty,
    out: &mut Vec<L::Ty>,
    expanding: &mut HashSet<Entity>,
) -> bool {
    match layer.shape(ty) {
        RefShape::Ref(inner) => {
            out.push(inner.clone());
            // `&View` also reaches whatever `View` borrows.
            ref_pointees(layer, &inner, out, expanding)
        },
        RefShape::Nominal {
            entity,
            fields,
            args,
        } => {
            if !expanding.insert(entity) {
                return true; // a cycle adds no new reference on its own
            }
            // Args matter only through the fields they're substituted into.
            let members = fields.unwrap_or(args);
            let ok = members
                .iter()
                .fold(true, |ok, m| ref_pointees(layer, m, out, expanding) && ok);
            expanding.remove(&entity);
            ok
        },
        RefShape::Tuple(elems) => elems
            .iter()
            .fold(true, |ok, e| ref_pointees(layer, e, out, expanding) && ok),
        RefShape::Opaque => false,
        RefShape::Elements(elem) => match layer.pointer_to(&elem) {
            Some(p) => {
                out.push(p);
                true
            },
            None => false,
        },
        RefShape::Pointer(_) | RefShape::Leaf => true,
    }
}

/// Whether a value of `ty` may hold (inline, behind a pointer, or, with
/// `through_refs`, behind a stored reference) a value of type `target`. Nominals match by head
/// (`Array[Int64]` may be `Array[T]`).
fn may_hold<L: RefSourceLayer>(
    layer: &mut L,
    ty: &L::Ty,
    target: &L::Ty,
    through_refs: bool,
    expanding: &mut HashSet<Entity>,
) -> bool {
    let target_head = match layer.shape(target) {
        RefShape::Nominal { entity, .. } => Some(entity),
        RefShape::Opaque => return true,
        _ => None,
    };
    match layer.shape(ty) {
        RefShape::Nominal {
            entity,
            fields,
            args,
        } => {
            if target_head == Some(entity) {
                return true;
            }
            if !expanding.insert(entity) {
                return false;
            }
            let found = fields
                .into_iter()
                .flatten()
                .chain(args)
                .any(|m| may_hold(layer, &m, target, through_refs, expanding));
            expanding.remove(&entity);
            found
        },
        RefShape::Ref(inner) => {
            through_refs && may_hold(layer, &inner, target, through_refs, expanding)
        },
        RefShape::Elements(inner) => may_hold(layer, &inner, target, through_refs, expanding),
        RefShape::Pointer(inner) => {
            layer.same(ty, target) || may_hold(layer, &inner, target, through_refs, expanding)
        },
        RefShape::Tuple(elems) => {
            layer.same(ty, target)
                || elems
                    .iter()
                    .any(|e| may_hold(layer, e, target, through_refs, expanding))
        },
        RefShape::Opaque => true,
        RefShape::Leaf => layer.same(ty, target),
    }
}

/// [`RefSourceLayer`] over `HirTy` (the analyzers' instance types).
pub struct HirRefSources<'a, 'q> {
    pub ctx: &'a QueryContext<'q>,
    pub root: Entity,
}

impl RefSourceLayer for HirRefSources<'_, '_> {
    type Ty = HirTy;

    fn shape(&mut self, ty: &HirTy) -> RefShape<HirTy> {
        match ty {
            HirTy::Ref { inner, .. } => RefShape::Ref((**inner).clone()),
            HirTy::Struct { entity, args, .. } | HirTy::Enum { entity, args, .. } => {
                match (self.ctx.get::<LangType>(*entity), args.first()) {
                    (Some(LangType::Ptr), Some(elem)) => return RefShape::Pointer(elem.clone()),
                    (Some(LangType::Slice), Some(elem)) => return RefShape::Elements(elem.clone()),
                    _ => {},
                }
                let params = self
                    .ctx
                    .get::<TypeParams>(*entity)
                    .map(|tp| tp.0.clone())
                    .unwrap_or_default();
                let subs: Vec<(Entity, HirTy)> =
                    params.into_iter().zip(args.iter().cloned()).collect();
                let fields: Vec<HirTy> = collect_child_types(self.ctx, *entity, self.root)
                    .into_iter()
                    .map(|(_, t)| t.substitute_params(&subs))
                    .collect();
                RefShape::Nominal {
                    entity: *entity,
                    fields: (!fields.is_empty()).then_some(fields),
                    args: args.clone(),
                }
            },
            HirTy::Tuple(elems, _) => RefShape::Tuple(elems.clone()),
            HirTy::Alias { expanded, .. } => self.shape(expanded),
            HirTy::Never(_) => RefShape::Leaf,
            _ => RefShape::Opaque,
        }
    }

    fn same(&self, a: &HirTy, b: &HirTy) -> bool {
        a.same_type(b)
    }

    fn pointer_to(&mut self, elem: &HirTy) -> Option<HirTy> {
        Some(HirTy::Struct {
            entity: resolve_lang_type(self.ctx, self.root, LangType::Ptr)?,
            args: vec![elem.clone()],
            span: Span::new(0, 0..0),
        })
    }
}
