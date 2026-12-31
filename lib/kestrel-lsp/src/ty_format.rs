//! Render `ResolvedTy` the way the user would write the type.
//!
//! The one type printer of the server: hover, inlay hints and completion all
//! go through it. It says what the compiler's own diagnostics say (see
//! `describe_tyvar` in `kestrel-type-infer`, which prints types that are still
//! being inferred): plain names, no arguments that equal their parameter's
//! default, `any P` for a box.

use kestrel_ast_builder::{LangModule, Name, TypeParams};
use kestrel_hecs::{Entity, World};
use kestrel_hir::Builtin;
use kestrel_hir::ty::HirTy;
use kestrel_hir_lower::LowerTypeAnnotation;
use kestrel_name_res::ResolveBuiltin;
use kestrel_type_infer::result::ResolvedTy;

pub fn format_ty(world: &World, root: Entity, ty: &ResolvedTy) -> String {
    Printer { world, root }.ty(ty)
}

/// The declarations a type mentions, outermost first, each once: `Optional`
/// and `Point` for `Point?`.
pub fn named_entities(ty: &ResolvedTy) -> Vec<Entity> {
    let mut out = Vec::new();
    collect_named(ty, &mut out);
    out
}

fn collect_named(ty: &ResolvedTy, out: &mut Vec<Entity>) {
    let mut add = |entity: Entity| {
        if !out.contains(&entity) {
            out.push(entity);
        }
    };
    match ty {
        ResolvedTy::Named { entity, args } => {
            add(*entity);
            args.iter().for_each(|a| collect_named(a, out));
        },
        ResolvedTy::Param { entity } | ResolvedTy::SelfType { entity } => add(*entity),
        ResolvedTy::AssocProjection { base, .. } => collect_named(base, out),
        ResolvedTy::Tuple(elements) => elements.iter().for_each(|e| collect_named(e, out)),
        ResolvedTy::Function { params, ret, .. } => {
            params.iter().for_each(|p| collect_named(p, out));
            collect_named(ret, out);
        },
        ResolvedTy::Closure { sig, .. } => collect_named(sig, out),
        ResolvedTy::RawExistential { bounds, bindings }
        | ResolvedTy::Opaque {
            bounds, bindings, ..
        } => {
            for (protocol, args) in bounds {
                if !out.contains(protocol) {
                    out.push(*protocol);
                }
                args.iter().for_each(|a| collect_named(a, out));
            }
            bindings.iter().for_each(|(_, ty)| collect_named(ty, out));
        },
        ResolvedTy::Ref { pointee, .. } => collect_named(pointee, out),
        ResolvedTy::Never | ResolvedTy::Error => {},
    }
}

struct Printer<'a> {
    world: &'a World,
    root: Entity,
}

impl Printer<'_> {
    fn ty(&self, ty: &ResolvedTy) -> String {
        match ty {
            ResolvedTy::Named { entity, args } => self.named(*entity, args),
            ResolvedTy::RawExistential { bounds, bindings } => {
                format!("rawany {}", self.bounds(bounds, bindings))
            },
            ResolvedTy::Param { entity } => self.name(*entity),
            ResolvedTy::SelfType { .. } => "Self".into(),
            ResolvedTy::Ref { pointee, mutating } => {
                let prefix = if *mutating { "&mutating " } else { "&" };
                format!("{prefix}{}", self.ty(pointee))
            },
            ResolvedTy::Tuple(elements) if elements.len() == 1 => {
                format!("({},)", self.ty(&elements[0]))
            },
            ResolvedTy::Tuple(elements) => format!("({})", self.list(elements)),
            // `FnTypeKind::prefix()` is empty for the unmarked `Normal` kind.
            ResolvedTy::Function {
                kind, params, ret, ..
            } => format!(
                "{}({}) -> {}",
                kind.prefix(),
                self.list(params),
                self.ty(ret)
            ),
            // A closure literal's own type reads as the `some` it is held as.
            ResolvedTy::Closure { sig, .. } => match sig.as_ref() {
                ResolvedTy::Function {
                    kind, params, ret, ..
                } => format!(
                    "{}({}) -> {}",
                    kind.some_prefix(),
                    self.list(params),
                    self.ty(ret)
                ),
                _ => "some ?".into(),
            },
            ResolvedTy::AssocProjection { base, assoc } => {
                format!("{}.{}", self.ty(base), self.name(*assoc))
            },
            ResolvedTy::Opaque {
                bounds,
                bindings,
                not_copyable,
                ..
            } => {
                let suffix = if *not_copyable {
                    " and not Copyable"
                } else {
                    ""
                };
                format!("some {}{suffix}", self.bounds(bounds, bindings))
            },
            ResolvedTy::Never => "Never".into(),
            ResolvedTy::Error => "_".into(),
        }
    }

    fn named(&self, entity: Entity, args: &[ResolvedTy]) -> String {
        // A box over a raw existential reads as the `any` it was written as.
        if let Some(ResolvedTy::RawExistential { bounds, bindings }) = args.first() {
            let bounds = self.bounds(bounds, bindings);
            let default_box = self.world.query_context().query(ResolveBuiltin {
                builtin: Builtin::AnyBox,
                root: self.root,
            });
            return if default_box == Some(entity) {
                format!("any {bounds}")
            } else {
                format!("any[{}] {bounds}", self.name(entity))
            };
        }
        let name = self.name(entity);
        match &args[..self.written_arg_count(entity, args)] {
            [] => name,
            shown => format!("{name}[{}]", self.list(shown)),
        }
    }

    /// `P and Q[Item = Int64]`: each bound, with the associated types it pins.
    fn bounds(
        &self,
        bounds: &[(Entity, Vec<ResolvedTy>)],
        bindings: &[(Entity, ResolvedTy)],
    ) -> String {
        if bounds.is_empty() {
            return "?".into();
        }
        let bound = |(protocol, args): &(Entity, Vec<ResolvedTy>)| {
            let pins = bindings
                .iter()
                .filter(|(assoc, _)| self.world.parent_of(*assoc) == Some(*protocol))
                .map(|(assoc, ty)| format!("{} = {}", self.name(*assoc), self.ty(ty)));
            let inner: Vec<String> = args.iter().map(|a| self.ty(a)).chain(pins).collect();
            let name = self.name(*protocol);
            if inner.is_empty() {
                name
            } else {
                format!("{name}[{}]", inner.join(", "))
            }
        };
        bounds.iter().map(bound).collect::<Vec<_>>().join(" and ")
    }

    fn list(&self, types: &[ResolvedTy]) -> String {
        types
            .iter()
            .map(|ty| self.ty(ty))
            .collect::<Vec<_>>()
            .join(", ")
    }

    /// The name as source writes it: bare, except that a primitive is only
    /// reachable as `lang.i64`.
    fn name(&self, entity: Entity) -> String {
        let name = self.world.get::<Name>(entity).map_or("?", |n| n.0.as_str());
        let parent = self.world.parent_of(entity);
        if parent.is_some_and(|p| self.world.has::<LangModule>(p)) {
            return format!("lang.{name}");
        }
        name.to_string()
    }

    /// How many of `entity`'s `args` to show: trailing ones that equal their
    /// parameter's default are left off, as the user leaves them off
    /// (`String`, not `String[SystemAllocator]`).
    fn written_arg_count(&self, entity: Entity, args: &[ResolvedTy]) -> usize {
        let Some(params) = self.world.get::<TypeParams>(entity) else {
            return args.len();
        };
        let ctx = self.world.query_context();
        let is_default = |(arg, param): &(&ResolvedTy, &Entity)| {
            let default = ctx.query(LowerTypeAnnotation {
                entity: **param,
                root: self.root,
            });
            default.is_some_and(|default| is_hir_ty(arg, &default))
        };
        // Extra or missing arguments are an error elsewhere; show them all.
        if params.0.len() != args.len() {
            return args.len();
        }
        let defaulted = args.iter().zip(&params.0).rev().take_while(is_default);
        args.len() - defaulted.count()
    }
}

/// Whether `ty` is the nominal type `hir` names. Only concrete struct and enum
/// defaults compare; anything else counts as different.
fn is_hir_ty(ty: &ResolvedTy, hir: &HirTy) -> bool {
    let (
        ResolvedTy::Named { entity, args },
        HirTy::Struct {
            entity: hir_entity,
            args: hir_args,
            ..
        }
        | HirTy::Enum {
            entity: hir_entity,
            args: hir_args,
            ..
        },
    ) = (ty, hir)
    else {
        return false;
    };
    entity == hir_entity
        && args.len() == hir_args.len()
        && args.iter().zip(hir_args).all(|(a, h)| is_hir_ty(a, h))
}
