//! THE place resolver (references "Option C"): one walk that turns a HIR
//! expression into a [`Place`] — where a value LIVES — instead of each
//! consumer (ref returns, `&` bindings, call-arg prep, assignment targets,
//! pattern scrutinees) re-deriving addresses ad hoc.
//!
//! Provenance is NOT duplicated here: `emit_field_addr` inherits its base's
//! root and the `alloc_value` funnel carries it, so a place's root is always
//! `body.value(v).root`. This module owns the SHAPE question only: address
//! vs view, and which projections are places at all.
//!
//! Resolves: var locals (Addr), SSA locals / params / named ref bindings
//! (View), captured projected places (View), plain stored-field chains over
//! those (Addr via FieldAddr; @guaranteed StructExtract views under
//! [`FieldViews::Allow`]), and ref-slot fields (the loaded ref IS the place
//! view). Everything else — computed members, accessor subscripts, statics,
//! calls — returns `None`; consumers compose their existing fallbacks
//! (accessor place fabrication, writeback, value lowering).

use kestrel_hir::body::{HirExpr, HirExprId};
use kestrel_mir::inst::InstKind;
use kestrel_mir::value::Ownership;
use kestrel_mir::{FieldIdx, MirTy, TyId, ValueId};

use super::{LocalBinding, OssaBodyCtx};

/// Whether stored-field chains may resolve through @guaranteed StructExtract
/// VIEWS when no address exists (e.g. a borrowing receiver's fields). Only
/// ret_borrow return sites allow views — that makes resolution total for
/// stored-field shapes there. Call-arg/assignment consumers forbid them so
/// Copyable-field snapshot semantics and clone counts stay byte-identical.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FieldViews {
    Forbid,
    Allow,
}

pub(crate) enum PlaceRepr {
    /// Real storage address: a `Pointer[pointee]`-typed value (var slot or
    /// FieldAddr chain). Borrow via `Begin(Mut)BorrowAddr`; stores write
    /// through it.
    Addr(ValueId),
    /// The value IS the place: an SSA local/param (@owned or @guaranteed),
    /// a named ref binding's @guaranteed value, a captured place's env
    /// value, or a @guaranteed extraction view.
    View(ValueId),
}

/// What a caller does with a place. Every place lookup names one, so a new
/// write path can't reach storage through the read door by accident.
/// `Write` refuses a path through an observed stored field: its writes must
/// run the observers, so the caller takes the writeback route instead
/// (get, mutate, observer setter). `validate::validate_observed_writes`
/// backstops this after lowering.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Access {
    Read,
    Write,
}

pub(crate) struct Place {
    pub repr: PlaceRepr,
    /// The place's value type (what a read yields; refs already peeled).
    pub pointee: TyId,
}

/// One step of a stored read: `slot` of `base`, holding a `ty`.
struct StoredProjection {
    base: HirExprId,
    slot: FieldIdx,
    in_tuple: bool,
    ty: TyId,
}

impl OssaBodyCtx<'_, '_> {
    /// Resolve an expression to a place, or `None` when it isn't one under
    /// this policy (rvalue, call, computed member, accessor subscript, …) —
    /// the caller composes its own fallback. Read-count-neutral: callers
    /// that meter named-binding reads keep doing so themselves.
    pub(crate) fn lower_place(
        &mut self,
        expr_id: HirExprId,
        views: FieldViews,
        access: Access,
    ) -> Option<Place> {
        if access == Access::Write && self.place_crosses_observer(expr_id) {
            return None;
        }
        self.lower_place_unchecked(expr_id, views)
    }

    /// [`Self::lower_place`] without the write guard; only its own walk
    /// recurses through here (the guard already covered the whole chain).
    fn lower_place_unchecked(&mut self, expr_id: HirExprId, views: FieldViews) -> Option<Place> {
        // Captured projected place (`self.cap` in a closure). Checked first,
        // like `lower_expr_for_borrow`. A snapshot capture's env value IS the
        // view; a VIEW capture's env field is a `Pointer[T]` into the frame,
        // so the place is that address — reads/writes go through it at each
        // use, which is what makes a normal closure see later writes and a
        // `mutating` one write back.
        if let Some(pc) = self.captured_place_value(expr_id) {
            return Some(match pc {
                super::PlaceCapture::Value(v) => {
                    let pointee = self.body.value(v).ty;
                    Place {
                        repr: PlaceRepr::View(v),
                        pointee,
                    }
                },
                super::PlaceCapture::Addr(addr) => {
                    let pointee = self.place_capture_pointee(addr);
                    Place {
                        repr: PlaceRepr::Addr(addr),
                        pointee,
                    }
                },
            });
        }
        let expr = self.hir.exprs[expr_id].clone();
        match expr {
            HirExpr::Local(hir_local, _) => match self.local_map.get(&hir_local).copied() {
                Some(LocalBinding::Var(addr)) => {
                    let pointee = self.resolve_local_type(hir_local);
                    Some(Place {
                        repr: PlaceRepr::Addr(addr),
                        pointee,
                    })
                },
                // SSA local / param / named ref binding: the value is the
                // place (raw — owned SSA locals must come back unborrowed;
                // borrowing is `borrow_place`'s job).
                _ => {
                    let v = self.map_local(hir_local);
                    let pointee = self.body.value(v).ty;
                    Some(Place {
                        repr: PlaceRepr::View(v),
                        pointee,
                    })
                },
            },
            HirExpr::Field { base, ref name, .. } => {
                let field_name = name.as_str_or_empty().to_string();
                self.lower_field_place(expr_id, base, &field_name, views)
            },
            HirExpr::TupleIndex { base, index, .. } => {
                self.lower_tuple_place(expr_id, base, index, views)
            },
            // Module-level global / `static var`: the GlobalRef IS the storage
            // address (same shape `lower_assign`'s Def arm stores through).
            // Resolving it as an Addr place lets a `&mutating` borrow — and so
            // the `g += 1` compound-assign receiver — write through the real
            // global instead of `lower_expr`'s loaded snapshot, which stranded
            // the mutation on a throwaway copy (#140). See `is_stored_global_def`
            // for why the criterion is by AST shape, not `module.statics`.
            HirExpr::Def(entity, _, _) => {
                if !self.is_stored_global_def(entity) {
                    return None;
                }
                self.ctx.register_name(entity);
                let pointee = self.resolve_expr_type(expr_id);
                let addr = self.emit_global_ref(entity, pointee);
                Some(Place {
                    repr: PlaceRepr::Addr(addr),
                    pointee,
                })
            },
            _ => None,
        }
    }

    /// The place a projection's base resolves to. Under `Forbid` only an
    /// address can carry the projection, so only the pure address walk runs:
    /// resolving a view here and then refusing it left the base's calls
    /// evaluated, for the caller's fallback to evaluate again.
    fn lower_base_place(&mut self, base: HirExprId, views: FieldViews) -> Option<Place> {
        if views == FieldViews::Allow {
            return self.lower_place_unchecked(base, views);
        }
        let addr = self.field_addr_chain_unchecked(base)?;
        Some(Place {
            repr: PlaceRepr::Addr(addr),
            pointee: self.resolve_expr_type(base),
        })
    }

    /// The `TupleIndex` arm of `lower_place`: positional element of a tuple,
    /// the structural analogue of `lower_field_place` (tuples have no computed
    /// or static members, so the plain-stored guard is unnecessary).
    fn lower_tuple_place(
        &mut self,
        expr_id: HirExprId,
        base: HirExprId,
        index: u32,
        views: FieldViews,
    ) -> Option<Place> {
        let base_ty = self.resolve_expr_type(base);
        let field_idx = FieldIdx::new(index as usize);

        // Ref-typed element: the place is the POINTEE the slot points at —
        // extract the ref (a load of the stored address); the @guaranteed
        // result IS the place view (see the Field arm).
        let slot_tys = self.tuple_elem_tys(base_ty);
        if let Some(&slot_ty) = slot_tys.get(index as usize)
            && matches!(self.ctx.module.ty_arena.get(slot_ty), MirTy::Ref { .. })
        {
            let base_val = self.lower_expr_for_ref_return(base);
            let v = self.emit_tuple_extract(base_val, index, slot_ty);
            let pointee = self.body.value(v).ty;
            return Some(Place {
                repr: PlaceRepr::View(v),
                pointee,
            });
        }

        // Address route: project the element's address off an addressable base.
        if let Some(base_place) = self.lower_base_place(base, views) {
            match base_place.repr {
                PlaceRepr::Addr(base_addr) => {
                    let elem_addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    let pointee = match self.ctx.module.ty_arena.get(self.body.value(elem_addr).ty)
                    {
                        MirTy::Pointer(inner) => *inner,
                        _ => unreachable!("FieldAddr result must be Pointer-typed"),
                    };
                    return Some(Place {
                        repr: PlaceRepr::Addr(elem_addr),
                        pointee,
                    });
                },
                PlaceRepr::View(base_val) => {
                    let result_ty = self.resolve_expr_type(expr_id);
                    let v = self.extract_tuple_view(base_val, index, result_ty);
                    return Some(Place {
                        repr: PlaceRepr::View(v),
                        pointee: result_ty,
                    });
                },
            }
        }
        if views == FieldViews::Allow {
            let base_val = self.lower_expr_for_borrow(base);
            let result_ty = self.resolve_expr_type(expr_id);
            let v = self.extract_tuple_view(base_val, index, result_ty);
            return Some(Place {
                repr: PlaceRepr::View(v),
                pointee: result_ty,
            });
        }
        None
    }

    /// Tuple analogue of `extract_field_view`: borrow an owned base in place
    /// and `TupleExtract` a @guaranteed view (never a Copyable snapshot).
    fn extract_tuple_view(&mut self, base_val: ValueId, index: u32, result_ty: TyId) -> ValueId {
        let base_ref = if self.body.value(base_val).ownership == Ownership::Owned {
            self.emit_begin_borrow(base_val)
        } else {
            base_val
        };
        let result = self.alloc_guaranteed(result_ty, base_ref);
        self.push_inst(InstKind::TupleExtract {
            result,
            operand: base_ref,
            index,
        });
        result
    }

    /// Whether field access `expr_id` names plain storage, not a computed or
    /// static member.
    fn is_plain_stored(&self, expr_id: HirExprId) -> bool {
        let resolved = self
            .typed
            .as_ref()
            .and_then(|t| t.resolutions.get(&expr_id));
        resolved.is_none_or(|&e| {
            let world = self.ctx.world;
            world.get::<kestrel_ast_builder::Callable>(e).is_none()
                && world.get::<kestrel_ast_builder::Static>(e).is_none()
        })
    }

    /// The `Field` arm of `lower_place`: plain stored fields only.
    fn lower_field_place(
        &mut self,
        expr_id: HirExprId,
        base: HirExprId,
        field_name: &str,
        views: FieldViews,
    ) -> Option<Place> {
        // Computed members and statics aren't storage — accessors/globals
        // (the consumers' fallbacks) own them.
        if !self.is_plain_stored(expr_id) {
            return None;
        }
        let base_ty = self.resolve_expr_type(base);
        let struct_entity = match self.ctx.module.ty_arena.get(base_ty) {
            MirTy::Named { entity, .. } => Some(*entity),
            _ => None,
        };
        let field_idx = struct_entity.and_then(|e| self.ctx.resolve_field_idx(e, field_name))?;

        // Ref slot (stage 2b): the place is the POINTEE storage the slot
        // points at — extract the ref (a load of the stored address); the
        // @guaranteed result IS the place view, rooted at the aggregate.
        let slot_tys = self.struct_field_tys(base_ty);
        if let Some(&slot_ty) = slot_tys.get(field_idx.index())
            && matches!(self.ctx.module.ty_arena.get(slot_ty), MirTy::Ref { .. })
        {
            let base_val = self.lower_expr_for_ref_return(base);
            let v = self.emit_struct_extract(base_val, field_idx, slot_ty);
            let pointee = self.body.value(v).ty;
            return Some(Place {
                repr: PlaceRepr::View(v),
                pointee,
            });
        }

        // Address route: project the field's address off an addressable base.
        if let Some(base_place) = self.lower_base_place(base, views) {
            match base_place.repr {
                PlaceRepr::Addr(base_addr) => {
                    let field_addr = self.emit_field_addr(base_addr, base_ty, field_idx);
                    let pointee = match self.ctx.module.ty_arena.get(self.body.value(field_addr).ty)
                    {
                        MirTy::Pointer(inner) => *inner,
                        _ => unreachable!("FieldAddr result must be Pointer-typed"),
                    };
                    return Some(Place {
                        repr: PlaceRepr::Addr(field_addr),
                        pointee,
                    });
                },
                PlaceRepr::View(base_val) => {
                    let result_ty = self.resolve_expr_type(expr_id);
                    let v = self.extract_field_view(base_val, field_idx, result_ty);
                    return Some(Place {
                        repr: PlaceRepr::View(v),
                        pointee: result_ty,
                    });
                },
            }
        }
        // Base isn't a Local/Field place (call result, …): under Allow,
        // resolution stays total — borrow whatever the base lowers to and
        // project a view (ret_borrow's historical recursion tail).
        if views == FieldViews::Allow {
            let base_val = self.lower_expr_for_borrow(base);
            let result_ty = self.resolve_expr_type(expr_id);
            let v = self.extract_field_view(base_val, field_idx, result_ty);
            return Some(Place {
                repr: PlaceRepr::View(v),
                pointee: result_ty,
            });
        }
        None
    }

    /// No-copy @guaranteed field projection: borrow an owned base in place
    /// and `StructExtract` a view (never the Copyable-field snapshot —
    /// that's `read_place`'s value-context job).
    fn extract_field_view(
        &mut self,
        base_val: ValueId,
        field: FieldIdx,
        result_ty: TyId,
    ) -> ValueId {
        let base_ref = if self.body.value(base_val).ownership == Ownership::Owned {
            self.emit_begin_borrow(base_val)
        } else {
            base_val
        };
        let result = self.alloc_guaranteed(result_ty, base_ref);
        self.push_inst(InstKind::StructExtract {
            result,
            operand: base_ref,
            field,
        });
        result
    }

    // NOTE: there is deliberately no `borrow_place` helper. How a place is
    // borrowed is the CONSUMER's semantic: call args go through
    // `prepare_call_arg` (sub-borrows protect named-binding multi-use;
    // @guaranteed mutating receivers pass through), ret_borrow returns
    // borrow Addr results directly and forward Views. A one-size helper
    // papered over exactly that difference.

    /// Value-context read of a place. Addr + Copyable = the LOAD-BEARING
    /// snapshot (`let v = self.x; self.x += 1` must see the old value);
    /// Addr + non-Copyable = an in-place view (copying is illegal); views
    /// read as themselves.
    pub(crate) fn read_place(&mut self, place: &Place) -> ValueId {
        match place.repr {
            PlaceRepr::Addr(addr) => {
                if self.is_non_copyable(place.pointee) {
                    self.emit_begin_borrow_addr(addr, place.pointee)
                } else {
                    self.emit_copy_addr(addr, place.pointee)
                }
            },
            PlaceRepr::View(v) => v,
        }
    }

    /// Lower an argument for a field or payload of type `slot_ty`. A ref slot
    /// stores the address of the argument's place, which is borrowed by the
    /// slot's type as a `&T` parameter borrows its argument; lowering it as a
    /// value stored a copy's bits where the pointer belongs.
    pub(crate) fn lower_slot_value(
        &mut self,
        expr_id: HirExprId,
        slot_ty: Option<TyId>,
    ) -> ValueId {
        let Some(&MirTy::Ref { mutating, .. }) = slot_ty.map(|t| self.ctx.module.ty_arena.get(t))
        else {
            return self.lower_expr(expr_id);
        };
        if self.has_value_conversion(expr_id) {
            return self.lower_expr(expr_id);
        }
        let access = if mutating {
            Access::Write
        } else {
            Access::Read
        };
        let v = match self.lower_place(expr_id, FieldViews::Allow, access) {
            Some(Place {
                repr: PlaceRepr::Addr(addr),
                pointee,
            }) => {
                let borrow = if mutating {
                    self.emit_begin_mut_borrow_addr(addr, pointee)
                } else {
                    self.emit_begin_borrow_addr(addr, pointee)
                };
                self.ref_results.insert(borrow);
                return borrow;
            },
            Some(Place {
                repr: PlaceRepr::View(v),
                ..
            }) => v,
            None => self.lower_expr(expr_id),
        };
        if self.body.value(v).ownership == Ownership::Guaranteed {
            return v;
        }
        let borrow = if mutating {
            self.emit_begin_mut_borrow(v)
        } else {
            self.emit_begin_borrow(v)
        };
        // Like any unnamed ref, it ends once it is stored.
        self.ref_results.insert(borrow);
        borrow
    }

    /// The base and slot of a read that projects plain storage: a stored
    /// field or a tuple element. `None` for whatever is reached another way
    /// (an accessor, a static, a captured place, an `Indirection` peel, a ref
    /// slot). Pure: emits nothing.
    fn stored_projection(&mut self, expr_id: HirExprId) -> Option<StoredProjection> {
        if self.captured_place_value(expr_id).is_some()
            || self.indirection_peels_of(expr_id).is_some()
        {
            return None;
        }
        let (base, slot, in_tuple) = match self.hir.exprs[expr_id].clone() {
            HirExpr::Field { base, name, .. } => {
                if !self.is_plain_stored(expr_id) {
                    return None;
                }
                let base_ty = self.resolve_expr_type(base);
                let MirTy::Named { entity, .. } = *self.ctx.module.ty_arena.get(base_ty) else {
                    return None;
                };
                let slot = self.ctx.resolve_field_idx(entity, name.as_str_or_empty())?;
                (base, slot, false)
            },
            HirExpr::TupleIndex { base, index, .. } => (base, FieldIdx::new(index as usize), true),
            _ => return None,
        };
        let base_ty = self.resolve_expr_type(base);
        let slot_tys = if in_tuple {
            self.tuple_elem_tys(base_ty)
        } else {
            self.struct_field_tys(base_ty)
        };
        if self.slot_is_ref(&slot_tys, slot.index()) {
            return None;
        }
        Some(StoredProjection {
            base,
            slot,
            in_tuple,
            ty: self.resolve_expr_type(expr_id),
        })
    }

    /// Value-context read of a stored projection (`p.t.id`), or `None` when
    /// `expr_id` isn't one. The whole chain is walked in place, so only the
    /// part that is read is copied, never the fields on the way to it.
    pub(crate) fn read_stored_projection(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        let outer = self.stored_projection(expr_id)?;
        let pointee = outer.ty;
        // Var-rooted: read through the address.
        if let Some(addr) = self.field_addr_chain(expr_id, Access::Read) {
            return Some(self.read_place(&Place {
                repr: PlaceRepr::Addr(addr),
                pointee,
            }));
        }
        let mut root = outer.base;
        let mut chain = vec![outer];
        while !self.has_value_conversion(root)
            && let Some(inner) = self.stored_projection(root)
        {
            root = inner.base;
            chain.push(inner);
        }
        let root_val = self.lower_expr_for_borrow(root);
        let owned = self.body.value(root_val).ownership == Ownership::Owned;
        let base = if owned {
            self.emit_begin_borrow(root_val)
        } else {
            root_val
        };
        let view = chain.iter().rev().fold(base, |v, p| {
            if p.in_tuple {
                self.extract_tuple_view(v, p.slot.index() as u32, p.ty)
            } else {
                self.extract_field_view(v, p.slot, p.ty)
            }
        });
        // A non-Copyable part can't be duplicated: hand back the view, whose
        // borrow stays open until scope exit.
        if owned && !self.is_non_copyable(pointee) {
            let value = self.emit_copy_value(view);
            self.emit_end_borrow(base);
            return Some(value);
        }
        Some(view)
    }

    /// The var-rooted ADDRESS of a `Local`/`Field`/`TupleIndex` chain, or
    /// `None` when there is none. A `Write` refuses a chain through an
    /// observed stored field (see [`Access`]); callers then fall back to
    /// [`Self::write_place_addr`] or their own writeback.
    pub(crate) fn field_addr_chain(
        &mut self,
        expr_id: HirExprId,
        access: Access,
    ) -> Option<ValueId> {
        if access == Access::Write && self.place_crosses_observer(expr_id) {
            return None;
        }
        self.field_addr_chain_unchecked(expr_id)
    }

    /// [`Self::field_addr_chain`]'s walk, unguarded. Stops at
    /// ref slots: a `&T` field's storage is its POINTEE, not the slot — a
    /// FieldAddr there would alias the stored pointer's BITS as the pointee
    /// (the lost-write/corruption class); callers' fallbacks route through
    /// `emit_struct_extract`'s ref arm instead.
    fn field_addr_chain_unchecked(&mut self, expr_id: HirExprId) -> Option<ValueId> {
        // Inside a closure body, a view-captured place IS an address into the
        // defining frame (`p.b` captured on its own, not all of `p`).
        if let Some(super::PlaceCapture::Addr(addr)) = self.captured_place_value(expr_id) {
            return Some(addr);
        }
        let expr = self.hir.exprs[expr_id].clone();
        match expr {
            HirExpr::Local(hir_local, _) => match self.local_map.get(&hir_local).copied() {
                Some(LocalBinding::Var(addr)) => Some(addr),
                _ => None,
            },
            HirExpr::Field { base, name, .. } => {
                let base_addr = self.field_addr_chain_unchecked(base)?;
                let base_ty = self.resolve_expr_type(base);
                let field_name = name.as_str_or_empty();
                let struct_entity = match self.ctx.module.ty_arena.get(base_ty) {
                    MirTy::Named { entity, .. } => Some(*entity),
                    _ => None,
                };
                let field_idx =
                    struct_entity.and_then(|e| self.ctx.resolve_field_idx(e, field_name))?;
                let slot_tys = self.struct_field_tys(base_ty);
                if self.slot_is_ref(&slot_tys, field_idx.index()) {
                    return None;
                }
                Some(self.emit_field_addr(base_addr, base_ty, field_idx))
            },
            // Tuple element through a var-rooted chain (`t.0 = v`,
            // `t.0.1 = v`): same FieldAddr projection as a stored field,
            // FieldIdx = the positional index. Ref-typed elements stop here
            // (their storage is the pointee, not the slot — see the Field arm).
            HirExpr::TupleIndex { base, index, .. } => {
                let base_addr = self.field_addr_chain_unchecked(base)?;
                let base_ty = self.resolve_expr_type(base);
                let slot_tys = self.tuple_elem_tys(base_ty);
                if self.slot_is_ref(&slot_tys, index as usize) {
                    return None;
                }
                Some(self.emit_field_addr(base_addr, base_ty, FieldIdx::new(index as usize)))
            },
            // Global / `static var` root: its GlobalRef is the storage address,
            // as in `lower_place`'s Def arm. Without it `gpos.x = v` fell back
            // to writing a loaded copy of the global.
            HirExpr::Def(entity, _, _) if self.is_stored_global_def(entity) => {
                self.ctx.register_name(entity);
                let ty = self.resolve_expr_type(expr_id);
                Some(self.emit_global_ref(entity, ty))
            },
            _ => None,
        }
    }
}
