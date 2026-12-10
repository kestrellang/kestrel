//! A box binding's members and handle shape, for the compiler-emitted code
//! that manages a box it did not write (an indirect enum payload's
//! `@builtin(.IndirectBox)`, see `indirect.rs`).
//!
//! The compiler emits NO allocate/release sequence of its own: it calls the
//! binding's `@builtin`-tagged requirements, so editing the binding alias
//! retargets every boxing site.

use kestrel_hecs::Entity;
use kestrel_hir::Builtin;
use kestrel_mir::{FieldIdx, MirTy, TyId};

use super::OssaBodyCtx;

/// One wrapper struct between a box handle and its raw pointer word.
#[derive(Clone)]
pub(crate) struct HandleLayer {
    /// The wrapper struct type.
    pub ty: TyId,
    /// The field leading down to the pointer. Every other field is an empty
    /// struct (a stateless allocator).
    pub ptr_field: FieldIdx,
}

/// Turn a requirement search into the single answer it must have, panicking
/// loudly otherwise.
///
/// Every caller reaches here only AFTER the box type itself resolved, so
/// "requirement missing" and "requirement ambiguous" both mean the stdlib
/// binding is broken — there is no legitimate `None` left to fall back on.
/// Returning `Option` here is what let a mis-selected member reach codegen as
/// a forged pointer; a `debug_assert!` would not do, because the corruption
/// this guards happens in release builds.
fn exactly_one_box_member<T: Copy>(matches: &[T], requirement: &str) -> T {
    match matches {
        [one] => *one,
        [] => panic!(
            "ICE: box binding is missing its required member `{requirement}` — \
             the box resolved but does not implement \
             the requirement"
        ),
        many => panic!(
            "ICE: box binding has {} members matching `{requirement}` — the \
             requirement must select exactly one; picking arbitrarily silently \
             corrupts every boxed value",
            many.len()
        ),
    }
}

impl OssaBodyCtx<'_, '_> {
    /// Peel wrapper structs off `handle_ty` until a raw `MirTy::Pointer` is
    /// reached, returning `(wrappers outermost-first, raw pointer type)`.
    /// `RcBox[E, A]` → `std.memory.Pointer[RcBoxStorage[E]]` →
    /// `MirTy::Pointer(RcBoxStorage[E])`. Each wrapper holds exactly one
    /// non-empty field, the next step down; its other fields must be empty
    /// structs (a stateless allocator), which add nothing to the word.
    pub(crate) fn unwrap_handle_to_pointer(
        &mut self,
        handle_ty: TyId,
    ) -> Option<(Vec<HandleLayer>, TyId)> {
        let mut wrappers = Vec::new();
        let mut cur = handle_ty;
        // Small bound: a handle is a thin wrapper, not a deep tower.
        for _ in 0..4 {
            let fields = match self.ctx.module.ty_arena.get(cur) {
                MirTy::Pointer(_) => return Some((wrappers, cur)),
                MirTy::Named { .. } => self.struct_field_tys_at(cur)?,
                _ => return None,
            };
            let mut non_empty = (0..fields.len()).filter(|&i| !self.is_empty_struct(fields[i]));
            let (Some(ptr), None) = (non_empty.next(), non_empty.next()) else {
                return None;
            };
            wrappers.push(HandleLayer {
                ty: cur,
                ptr_field: FieldIdx::new(ptr),
            });
            cur = fields[ptr];
        }
        None
    }

    /// The field types of struct type `ty`, substituted at its type args.
    fn struct_field_tys_at(&mut self, ty: TyId) -> Option<Vec<TyId>> {
        let MirTy::Named { entity, type_args } = self.ctx.module.ty_arena.get(ty).clone() else {
            return None;
        };
        let sdef = self.ctx.module.structs.get(&entity)?;
        let field_tys: Vec<TyId> = sdef.fields.iter().map(|f| f.ty).collect();
        let mut subst = kestrel_mir::SubstMap::new();
        for (tp, &arg) in sdef.type_params.iter().zip(type_args.iter()) {
            subst.type_params.insert(tp.entity, arg);
        }
        Some(
            field_tys
                .into_iter()
                .map(|f| kestrel_mir::substitute(&mut self.ctx.module.ty_arena, f, &subst))
                .collect(),
        )
    }

    /// A struct with no fields (`SystemAllocator`): no bytes, nothing owned.
    fn is_empty_struct(&self, ty: TyId) -> bool {
        match self.ctx.module.ty_arena.get(ty) {
            MirTy::Named { entity, .. } => self
                .ctx
                .module
                .structs
                .get(entity)
                .is_some_and(|s| s.fields.is_empty()),
            _ => false,
        }
    }

    /// The binding's member for the `@builtin`-tagged `tag`: the tagged
    /// entity itself when it sits on the binding (or an extension of it),
    /// else the ONE binding member carrying the tagged
    /// PROTOCOL requirement's witness key (`SharedBox.sharedMutRef`, whose
    /// implementation lives on whichever type is the swappable binding).
    ///
    /// Infallible by construction: by the time this runs the box TYPE is
    /// already resolved (the `ResolveBuiltin` query succeeded and the handle
    /// peeled to a raw pointer), so a missing tag or a missing / duplicated
    /// member is a broken stdlib, never the legitimate "no box available"
    /// case. See [`exactly_one_box_member`].
    pub(crate) fn find_box_member(&mut self, entity: Entity, tag: Builtin) -> Entity {
        let what = tag.name();
        let Some(requirement) = self.ctx.query.query(kestrel_name_res::ResolveBuiltin {
            builtin: tag,
            root: self.ctx.root,
        }) else {
            return exactly_one_box_member::<Entity>(&[], what);
        };
        // Collect ALL matches rather than taking the first: "first hit wins"
        // is what made the selection depend on declaration order (F4). The
        // tag sitting on the binding itself is its own (sole) witness.
        let matches = self.ctx.witness_candidates(entity, requirement);
        if matches.contains(&requirement) {
            return requirement;
        }
        exactly_one_box_member(&matches, what)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_matching_members_are_rejected_not_guessed() {
        let err = std::panic::catch_unwind(|| exactly_one_box_member(&[0usize, 1], "init"))
            .expect_err("an ambiguous requirement must panic, not pick one");
        let msg = err
            .downcast_ref::<String>()
            .expect("ICE panics carry a formatted String");
        assert!(msg.contains("ICE"), "unexpected panic message: {msg}");
        assert!(msg.contains("2 members"), "unexpected panic message: {msg}");
    }

    #[test]
    fn a_missing_requirement_is_rejected_not_silently_skipped() {
        let err = std::panic::catch_unwind(|| exactly_one_box_member::<usize>(&[], "init"))
            .expect_err("a missing requirement must panic, not return None");
        let msg = err
            .downcast_ref::<String>()
            .expect("ICE panics carry a formatted String");
        assert!(msg.contains("ICE"), "unexpected panic message: {msg}");
        assert!(msg.contains("missing"), "unexpected panic message: {msg}");
    }
}
