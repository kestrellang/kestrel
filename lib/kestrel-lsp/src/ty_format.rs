//! Render `ResolvedTy` to a human-readable string.
//!
//! `kestrel_type_infer::result::ResolvedTy` doesn't ship a `Display` impl
//! because it carries entities — formatting needs a `World` to look up
//! names. We do that here.

use kestrel_ast_builder::Name;
use kestrel_hecs::{Entity, World};
use kestrel_type_infer::result::ResolvedTy;

pub fn format_ty(world: &World, ty: &ResolvedTy) -> String {
    let mut out = String::new();
    write_ty(world, ty, &mut out);
    out
}

fn write_ty(world: &World, ty: &ResolvedTy, out: &mut String) {
    match ty {
        // A box over a raw existential reads as the `any` it was written as.
        ResolvedTy::Named { entity, args }
            if matches!(args.as_slice(), [ResolvedTy::RawExistential { .. }, ..]) =>
        {
            out.push_str("any[");
            out.push_str(&entity_path(world, *entity));
            out.push_str("] ");
            write_existential_bounds(world, &args[0], out);
        },
        ResolvedTy::RawExistential { .. } => {
            out.push_str("rawany ");
            write_existential_bounds(world, ty, out);
        },
        ResolvedTy::Named { entity, args } => {
            out.push_str(&entity_path(world, *entity));
            if !args.is_empty() {
                out.push('[');
                for (i, a) in args.iter().enumerate() {
                    if i > 0 {
                        out.push_str(", ");
                    }
                    write_ty(world, a, out);
                }
                out.push(']');
            }
        },
        ResolvedTy::Param { entity } => {
            out.push_str(&name_of(world, *entity).unwrap_or_else(|| "?".into()));
        },
        ResolvedTy::SelfType { .. } => out.push_str("Self"),
        ResolvedTy::Ref { pointee, mutating } => {
            out.push_str(if *mutating { "&mutating " } else { "&" });
            write_ty(world, pointee, out);
        },
        ResolvedTy::Tuple(elems) => {
            out.push('(');
            for (i, e) in elems.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                write_ty(world, e, out);
            }
            if elems.len() == 1 {
                out.push(',');
            }
            out.push(')');
        },
        ResolvedTy::Function {
            kind, params, ret, ..
        } => {
            // `FnTypeKind::prefix()` — empty for the unmarked `Normal` kind.
            out.push_str(kind.prefix());
            out.push('(');
            for (i, p) in params.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                write_ty(world, p, out);
            }
            out.push_str(") -> ");
            write_ty(world, ret, out);
        },
        // A closure literal's own type reads as the `some` it is held as.
        ResolvedTy::Closure { sig, .. } => {
            let ResolvedTy::Function {
                kind, params, ret, ..
            } = sig.as_ref()
            else {
                out.push_str("some ?");
                return;
            };
            out.push_str(kind.some_prefix());
            out.push('(');
            for (i, p) in params.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                write_ty(world, p, out);
            }
            out.push_str(") -> ");
            write_ty(world, ret, out);
        },
        ResolvedTy::AssocProjection { base, assoc } => {
            write_ty(world, base, out);
            out.push('.');
            out.push_str(&name_of(world, *assoc).unwrap_or_else(|| "?".into()));
        },
        ResolvedTy::Opaque {
            bounds,
            not_copyable,
            ..
        } => {
            out.push_str("some ");
            for (i, (proto, _)) in bounds.iter().enumerate() {
                if i > 0 {
                    out.push_str(" and ");
                }
                out.push_str(&entity_path(world, *proto));
            }
            if bounds.is_empty() {
                out.push('?');
            }
            if *not_copyable {
                out.push_str(" and not Copyable");
            }
        },
        ResolvedTy::Never => out.push('!'),
        ResolvedTy::Error => out.push_str("<error>"),
    }
}

fn name_of(world: &World, entity: Entity) -> Option<String> {
    world.get::<Name>(entity).map(|n| n.0.clone())
}

/// Build a dotted path from the root: `std.core.String`. Falls back to the
/// raw name if the chain is broken.
fn entity_path(world: &World, entity: Entity) -> String {
    let mut parts = Vec::new();
    let mut cur = Some(entity);
    while let Some(e) = cur {
        if let Some(n) = name_of(world, e) {
            if n == Name::ROOT {
                break;
            }
            parts.push(n);
        } else {
            break;
        }
        cur = world.parent_of(e);
    }
    parts.reverse();
    if parts.is_empty() {
        format!("?{:?}", entity)
    } else {
        parts.join(".")
    }
}

/// `P and Q[A = X]` for a raw existential.
fn write_existential_bounds(world: &World, ty: &ResolvedTy, out: &mut String) {
    let ResolvedTy::RawExistential { bounds, bindings } = ty else {
        return;
    };
    for (i, (proto, args)) in bounds.iter().enumerate() {
        if i > 0 {
            out.push_str(" and ");
        }
        out.push_str(&name_of(world, *proto).unwrap_or_else(|| "?".into()));
        let pins: Vec<&(Entity, ResolvedTy)> = bindings
            .iter()
            .filter(|(assoc, _)| world.parent_of(*assoc) == Some(*proto))
            .collect();
        if args.is_empty() && pins.is_empty() {
            continue;
        }
        out.push('[');
        let mut first = true;
        for a in args {
            if !first {
                out.push_str(", ");
            }
            first = false;
            write_ty(world, a, out);
        }
        for (assoc, t) in pins {
            if !first {
                out.push_str(", ");
            }
            first = false;
            out.push_str(&name_of(world, *assoc).unwrap_or_else(|| "?".into()));
            out.push_str(" = ");
            write_ty(world, t, out);
        }
        out.push(']');
    }
}
