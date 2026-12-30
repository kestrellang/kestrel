//! Seeds the `lang` module with synthetic entities for built-in types
//! and intrinsic functions.
//!
//! The `lang` module contains compiler-known primitive types (`i8`, `i64`,
//! `str`, `ptr[T]`, etc.) and intrinsic functions (`i64_add`, `cast_i64_i32`,
//! `ptr_read[T]`, etc.) that are resolved through normal name resolution.
//!
//! Types are seeded as `NodeKind::Struct` with `Intrinsic` marker.
//! Functions are seeded as `NodeKind::Function` with `Intrinsic` marker,
//! `Callable` (parameter types), and `TypeAnnotation` (return type).

use kestrel_ast::{AstType, PathSegment};
use kestrel_hecs::{Entity, World};
use kestrel_span::Span;

use crate::components::*;

/// Create the `lang` module and its built-in type and function entities.
///
/// Must be called once during world initialization, before any source files
/// are processed. The `lang` module becomes a child of `root`.
///
/// Returns the `lang` module entity.
pub fn seed_lang_module(world: &mut World, root: Entity) -> Entity {
    let lang = world.spawn();
    world.set(lang, NodeKind::Module);
    world.set(lang, Name("lang".into()));
    world.set(lang, LangModule);
    world.set_parent(lang, root);

    // Primitive types
    seed_scalar(world, lang, LangType::I1);
    seed_scalar(world, lang, LangType::I8);
    seed_scalar(world, lang, LangType::I16);
    seed_scalar(world, lang, LangType::I32);
    seed_scalar(world, lang, LangType::I64);
    // No uN types — signedness is determined by the operation, not the type.
    // Both signed and unsigned integers use iN representation.
    seed_scalar(world, lang, LangType::F16);
    seed_scalar(world, lang, LangType::F32);
    seed_scalar(world, lang, LangType::F64);
    seed_scalar(world, lang, LangType::Str);
    seed_ptr(world, lang);
    seed_slice(world, lang);
    // Structural singletons. `()` and `!` have no nominal entity of their own,
    // so seed synthetic ones (named "()" / "!") to make them extension targets.
    // MIR lowering maps these entities back to `MirTy::Tuple([])` / `MirTy::Never`
    // (see `try_lang_primitive`), so witnesses/uses agree on the structural repr.
    seed_scalar(world, lang, LangType::Unit);
    seed_scalar(world, lang, LangType::Never);
    // Reference types `&T` / `&mutating T` are likewise structural — these
    // generic synthetic entities (seed_ptr pattern) make them extension
    // targets (`extend &T: Equatable where T: Equatable`). The type layer
    // never uses the entities: every chokepoint maps them back to
    // `HirTy::Ref` / `TyKind::Ref` / `MirTy::Ref` (see `try_lang_primitive`).
    seed_ref(world, lang, false);
    seed_ref(world, lang, true);
    // Tuples `(A, B, …)` likewise: one generic synthetic entity per arity
    // (args = the elements) makes `extend (X, Y): P where …` a target. The
    // type layer maps them back to `HirTy::Tuple` / `TyKind::Tuple` /
    // `MirTy::Tuple`; `lang_tuple_arity` is the reverse detector.
    for arity in 2..=MAX_EXTENDABLE_TUPLE_ARITY {
        seed_tuple(world, lang, arity);
    }
    // Function types `kind (P…) -> R` likewise, per kind and arity, so std
    // can conform them to the calling protocols (`extend (A) -> R:
    // Callable`). `lang_function_type` is the reverse detector.
    for kind in EXTENDABLE_FN_KINDS {
        for arity in 0..=MAX_EXTENDABLE_FN_ARITY {
            seed_function(world, lang, kind, arity);
        }
    }

    // Intrinsic functions
    seed_integer_ops(world, lang);
    seed_float_ops(world, lang);
    seed_cast_ops(world, lang);
    seed_pointer_ops(world, lang);
    seed_string_ops(world, lang);
    seed_misc_ops(world, lang);
    seed_crypto_ops(world, lang);
    mark_unsafe_intrinsics(world, lang);

    lang
}

/// Intrinsics that read, write or drop through a pointer. Using one needs an
/// unsafe context; making, offsetting, casting or comparing a pointer does
/// not. Read through `UnsafetyOf`, like any `unsafe func`.
pub const UNSAFE_INTRINSICS: &[&str] = &[
    "ptr_read",
    "ptr_take",
    "ptr_write",
    "ptr_ref",
    "ptr_mut_ref",
    "ptr_mut_borrow",
    "drop_in_place",
    "clone_val_into",
    "sizeof_val",
    "alignof_val",
    "aes_round",
    "aes_last_round",
    "sha256_block",
];

fn mark_unsafe_intrinsics(world: &mut World, lang: Entity) {
    let unsafe_fns: Vec<Entity> = world
        .children_of(lang)
        .iter()
        .copied()
        .filter(|&e| {
            world.get::<NodeKind>(e) == Some(&NodeKind::Function)
                && world
                    .get::<Name>(e)
                    .is_some_and(|n| UNSAFE_INTRINSICS.contains(&n.0.as_str()))
        })
        .collect();
    debug_assert_eq!(
        unsafe_fns.len(),
        UNSAFE_INTRINSICS.len(),
        "every listed intrinsic is seeded"
    );
    for e in unsafe_fns {
        world.set(e, IsUnsafe);
    }
}

// ===== Type seeding =====

/// Create a scalar type entity (no type parameters).
fn seed_scalar(world: &mut World, lang: Entity, ty: LangType) {
    let e = world.spawn();
    world.set(e, NodeKind::Struct);
    world.set(e, Name(ty.name()));
    world.set(e, ty);
    world.set(e, Vis::Public);
    world.set(e, Typed);
    world.set(e, Intrinsic);
    world.set_parent(e, lang);
}

/// Create `lang.ptr[T]` — a generic intrinsic pointer type.
fn seed_ptr(world: &mut World, lang: Entity) {
    let ptr = world.spawn();
    world.set(ptr, NodeKind::Struct);
    world.set(ptr, Name(LangType::Ptr.name()));
    world.set(ptr, LangType::Ptr);
    world.set(ptr, Vis::Public);
    world.set(ptr, Typed);
    world.set(ptr, Intrinsic);
    world.set_parent(ptr, lang);

    let t = world.spawn();
    world.set(t, NodeKind::TypeParameter);
    world.set(t, Name("T".into()));
    world.set_parent(t, ptr);

    world.set(ptr, TypeParams(vec![t]));
}

/// Create `lang.slice[T]` — a run of `T`s whose count is known only at
/// runtime. Unsized (`kestrel_semantics::sizedness`): it is only ever held
/// behind a pointer or ref, which is two words, (data, count).
fn seed_slice(world: &mut World, lang: Entity) {
    let slice = world.spawn();
    world.set(slice, NodeKind::Struct);
    world.set(slice, Name(LangType::Slice.name()));
    world.set(slice, LangType::Slice);
    world.set(slice, Vis::Public);
    world.set(slice, Typed);
    world.set(slice, Intrinsic);
    world.set_parent(slice, lang);

    let t = world.spawn();
    world.set(t, NodeKind::TypeParameter);
    world.set(t, Name("T".into()));
    world.set_parent(t, slice);

    world.set(slice, TypeParams(vec![t]));
}

/// Create `lang.&` / `lang.&mutating` — generic synthetic entities for the
/// reference types, pointee type param named `T`. Extension LHS args bind by
/// NAME against the target's declared params (resolve_extension_type_param),
/// so ref extensions spell the pointee `T`: `extend &T: P where T: P`.
/// The largest tuple arity an extension can target (`extend (A, …, L)`).
pub const MAX_EXTENDABLE_TUPLE_ARITY: usize = 12;

/// The name of the synthetic `lang` entity for tuples of `arity` (≥ 2):
/// `(,)`, `(,,)`, …. THE naming — seeding and every lookup use it.
pub fn lang_tuple_name(arity: usize) -> String {
    format!("({})", ",".repeat(arity.saturating_sub(1)))
}

/// The largest function-type arity an extension can target.
pub const MAX_EXTENDABLE_FN_ARITY: usize = 6;

/// The function-type kinds an extension can target. `@extern(.C)` function
/// types are not Kestrel callables.
pub const EXTENDABLE_FN_KINDS: [kestrel_ast::FnTypeKind; 3] = [
    kestrel_ast::FnTypeKind::Normal,
    kestrel_ast::FnTypeKind::Mutating,
    kestrel_ast::FnTypeKind::Consuming,
];

/// The name of the synthetic `lang` entity for `kind` function types of
/// `arity`: `(_,_)->`, `mutating (_)->`, `any consuming ()->`, …. THE naming.
pub fn lang_function_name(kind: kestrel_ast::FnTypeKind, arity: usize) -> String {
    format!("{}({})->", kind.prefix(), vec!["_"; arity].join(","))
}

/// Create the generic synthetic entity for `kind` function types of `arity`:
/// one type parameter per parameter, then the result.
fn seed_function(world: &mut World, lang: Entity, kind: kestrel_ast::FnTypeKind, arity: usize) {
    let func = world.spawn();
    world.set(func, NodeKind::Struct);
    world.set(func, Name(lang_function_name(kind, arity)));
    world.set(func, LangType::Function { kind, arity });
    world.set(func, Vis::Public);
    world.set(func, Typed);
    world.set(func, Intrinsic);
    world.set_parent(func, lang);

    let params = (0..=arity)
        .map(|i| {
            let p = world.spawn();
            world.set(p, NodeKind::TypeParameter);
            world.set(
                p,
                Name(if i == arity {
                    "R".into()
                } else {
                    format!("P{i}")
                }),
            );
            world.set_parent(p, func);
            p
        })
        .collect();
    world.set(func, TypeParams(params));
}

/// Create the generic synthetic entity for `arity`-tuples, with one type
/// parameter per element. An extension binds the names it writes to these
/// positionally (`ExtensionLhsParams`); the parameter names never surface.
fn seed_tuple(world: &mut World, lang: Entity, arity: usize) {
    let tuple = world.spawn();
    world.set(tuple, NodeKind::Struct);
    world.set(tuple, Name(lang_tuple_name(arity)));
    world.set(tuple, LangType::Tuple(arity));
    world.set(tuple, Vis::Public);
    world.set(tuple, Typed);
    world.set(tuple, Intrinsic);
    world.set_parent(tuple, lang);

    let params = (0..arity)
        .map(|i| {
            let p = world.spawn();
            world.set(p, NodeKind::TypeParameter);
            world.set(p, Name(format!("T{i}")));
            world.set_parent(p, tuple);
            p
        })
        .collect();
    world.set(tuple, TypeParams(params));
}

fn seed_ref(world: &mut World, lang: Entity, mutating: bool) {
    let ty = LangType::Ref { mutating };
    let r = world.spawn();
    world.set(r, NodeKind::Struct);
    world.set(r, Name(ty.name()));
    world.set(r, ty);
    world.set(r, Vis::Public);
    world.set(r, Typed);
    world.set(r, Intrinsic);
    world.set_parent(r, lang);

    let t = world.spawn();
    world.set(t, NodeKind::TypeParameter);
    world.set(t, Name("T".into()));
    world.set_parent(t, r);

    world.set(r, TypeParams(vec![t]));
}

// ===== AstType helpers =====

/// `lang.<name>` type reference (e.g., `lang.i64`).
fn lang_ty(name: &str) -> AstType {
    AstType::Named {
        segments: vec![
            PathSegment {
                name: "lang".into(),
                type_args: vec![],
                span: Span::synthetic(0),
            },
            PathSegment {
                name: name.into(),
                type_args: vec![],
                span: Span::synthetic(0),
            },
        ],
        span: Span::synthetic(0),
    }
}

/// Bare type parameter reference (e.g., `T`).
fn param_ty(name: &str) -> AstType {
    AstType::Named {
        segments: vec![PathSegment {
            name: name.into(),
            type_args: vec![],
            span: Span::synthetic(0),
        }],
        span: Span::synthetic(0),
    }
}

/// `&T` / `&mutating T` return type (stage 1 — Return is the carved-out
/// position, so a seeded ref-returning intrinsic lowers like any user
/// `-> &T` signature).
fn ref_of(inner: AstType, mutating: bool) -> AstType {
    AstType::Ref {
        inner: Box::new(inner),
        mutating,
        span: Span::synthetic(0),
    }
}

/// `lang.ptr[T]` type reference.
fn ptr_of(inner: AstType) -> AstType {
    AstType::Named {
        segments: vec![
            PathSegment {
                name: "lang".into(),
                type_args: vec![],
                span: Span::synthetic(0),
            },
            PathSegment {
                name: "ptr".into(),
                type_args: vec![inner],
                span: Span::synthetic(0),
            },
        ],
        span: Span::synthetic(0),
    }
}

/// Unit type `()`.
fn unit_ty() -> AstType {
    AstType::Tuple(vec![], Span::synthetic(0))
}

// ===== Function seeding helpers =====

/// Seed a non-generic intrinsic function: `NodeKind::Function` + `Intrinsic`.
fn seed_fn(world: &mut World, lang: Entity, name: &str, params: &[(&str, AstType)], ret: AstType) {
    let e = world.spawn();
    world.set(e, NodeKind::Function);
    world.set(e, Name(name.into()));
    world.set(e, Vis::Public);
    world.set(e, Intrinsic);
    world.set(
        e,
        Callable {
            params: params
                .iter()
                .map(|(n, ty)| AstParam {
                    label: None,
                    name: n.to_string(),
                    ty: Some(ty.clone()),
                    default_entity: None,
                    pattern: None,
                    is_mut: false,
                    is_consuming: false,
                    by_ref: false,
                    closure_bound: false,
                })
                .collect(),
            receiver: None,
        },
    );
    world.set(e, TypeAnnotation(ret));
    world.set_parent(e, lang);
}

/// Seed a generic intrinsic function with one type parameter `T`.
fn seed_generic_fn(
    world: &mut World,
    lang: Entity,
    name: &str,
    params: &[(&str, AstType)],
    ret: AstType,
) {
    seed_generic_fn_multi(world, lang, name, &["T"], params, ret);
}

/// Seed a generic intrinsic function with an explicit list of type parameters.
/// Each name becomes a `TypeParameter` entity in declaration order; parameter
/// and return types may refer to them with `param_ty("Name")`.
fn seed_generic_fn_multi(
    world: &mut World,
    lang: Entity,
    name: &str,
    type_param_names: &[&str],
    params: &[(&str, AstType)],
    ret: AstType,
) {
    let e = world.spawn();
    world.set(e, NodeKind::Function);
    world.set(e, Name(name.into()));
    world.set(e, Vis::Public);
    world.set(e, Intrinsic);

    let type_params: Vec<Entity> = type_param_names
        .iter()
        .map(|tp_name| {
            let t = world.spawn();
            world.set(t, NodeKind::TypeParameter);
            world.set(t, Name((*tp_name).into()));
            world.set_parent(t, e);
            t
        })
        .collect();
    world.set(e, TypeParams(type_params));

    world.set(
        e,
        Callable {
            params: params
                .iter()
                .map(|(n, ty)| AstParam {
                    label: None,
                    name: n.to_string(),
                    ty: Some(ty.clone()),
                    default_entity: None,
                    pattern: None,
                    is_mut: false,
                    is_consuming: false,
                    by_ref: false,
                    closure_bound: false,
                })
                .collect(),
            receiver: None,
        },
    );
    world.set(e, TypeAnnotation(ret));
    world.set_parent(e, lang);
}

// ===== Intrinsic function categories =====

/// Integer arithmetic, comparison, bitwise, and unary ops for i8/i16/i32/i64,
/// plus the boolean ops on i1.
///
/// **`i1` is deliberately not an integer width here.** It is the boolean type,
/// and it gets exactly the four ops below. Running it through the integer
/// matrix generated 39 names — `i1_add`, `i1_signed_div`, `i1_popcount`,
/// `i1_clz`, the overflow predicates, all four orderings — of which mir-lower
/// has only ever had arms for these four. The other 35 were callable from
/// source and ICEd at post-mono verify ("Callee::Direct not resolved").
///
/// Seed a name only if `kestrel-mir-lower`'s intrinsic table can lower it. The
/// coverage test in `mir-lower/src/body/call/intrinsic.rs` enforces this: this
/// function is generative and that table is hand-enumerated, so nothing else
/// keeps the two in step.
///
/// `i1_xor` and `i1_ne` are meaningful but omitted — there is no `Op::BoolXor`
/// or `Op::BoolNe`, and `a != b` on booleans is `i1_not(i1_eq(a, b))`. Add the
/// ops and the backend arms first if you want the names.
fn seed_integer_ops(world: &mut World, lang: Entity) {
    let int_types = ["i8", "i16", "i32", "i64"];
    let i1 = lang_ty("i1");

    for op in ["and", "or", "eq"] {
        seed_fn(
            world,
            lang,
            &format!("i1_{op}"),
            &[("a", i1.clone()), ("b", i1.clone())],
            i1.clone(),
        );
    }
    seed_fn(world, lang, "i1_not", &[("a", i1.clone())], i1.clone());
    // Whether `+ - *` trap on overflow in this build (on at -O0 by default).
    seed_fn(world, lang, "overflow_checks", &[], i1.clone());

    for ty_name in int_types {
        let ty = lang_ty(ty_name);

        // Binary ops returning same type
        for op in ["add", "sub", "mul", "and", "or", "xor", "shl"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }

        // Binary comparison ops returning i1
        for op in ["eq", "ne"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                i1.clone(),
            );
        }

        // Signed binary ops: arithmetic returns same type, comparison returns i1
        for op in ["div", "rem", "shr"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_signed_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }
        // Unchecked signed div/rem: same signature, no safety guards (UB on
        // divide-by-zero / min/-1). Back `divideUnchecked`/`remainderUnchecked`.
        for op in ["div", "rem"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_signed_{op}_unchecked"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }
        for op in ["lt", "le", "gt", "ge"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_signed_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                i1.clone(),
            );
        }

        // Unsigned binary ops: same pattern as signed
        for op in ["div", "rem", "shr"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_unsigned_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }
        // Unchecked unsigned div/rem (only the divide-by-zero check differs).
        for op in ["div", "rem"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_unsigned_{op}_unchecked"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }
        for op in ["lt", "le", "gt", "ge"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_unsigned_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                i1.clone(),
            );
        }

        // Overflow predicates: signed/unsigned add/sub/mul, return i1 (true if
        // the wrapping op overflows the type). Back the `*Checked` stdlib helpers.
        for sign in ["signed", "unsigned"] {
            for op in ["add", "sub", "mul"] {
                seed_fn(
                    world,
                    lang,
                    &format!("{ty_name}_{sign}_{op}_overflows"),
                    &[("a", ty.clone()), ("b", ty.clone())],
                    i1.clone(),
                );
            }
        }

        // High half of the double-width product (signed or unsigned), same
        // type as the operands. Backs `multiplyFull`.
        for sign in ["signed", "unsigned"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{sign}_mul_high"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }

        // Unary ops returning same type. `bswap` is skipped for i8: reversing
        // the bytes of a single byte is the identity, so there is nothing to
        // lower — the stdlib's Int8/UInt8 `byteSwapped` already returns `self`
        // rather than calling it.
        let unary: &[&str] = if ty_name == "i8" {
            &["neg", "not", "popcount", "clz", "ctz"]
        } else {
            &["neg", "not", "popcount", "clz", "ctz", "bswap"]
        };
        for op in unary {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone())],
                ty.clone(),
            );
        }
    }
}

/// Float arithmetic, comparison, math, constants, and predicates for f32/f64.
fn seed_float_ops(world: &mut World, lang: Entity) {
    let float_types = ["f32", "f64"];
    let i1 = lang_ty("i1");

    for ty_name in float_types {
        let ty = lang_ty(ty_name);

        // Binary arithmetic → same type
        for op in ["add", "sub", "mul", "div"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                ty.clone(),
            );
        }

        // Binary comparison → i1
        for op in ["eq", "ne", "lt", "le", "gt", "ge"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone()), ("b", ty.clone())],
                i1.clone(),
            );
        }

        // Unary
        seed_fn(
            world,
            lang,
            &format!("{ty_name}_neg"),
            &[("a", ty.clone())],
            ty.clone(),
        );

        // Constants (0-ary)
        for op in ["infinity", "nan"] {
            seed_fn(world, lang, &format!("{ty_name}_{op}"), &[], ty.clone());
        }

        // Predicates → i1
        for op in ["is_nan", "is_infinite"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone())],
                i1.clone(),
            );
        }

        // Math functions → same type
        for op in ["floor", "ceil", "round", "trunc", "sqrt"] {
            seed_fn(
                world,
                lang,
                &format!("{ty_name}_{op}"),
                &[("a", ty.clone())],
                ty.clone(),
            );
        }

        // Ternary: fma(a, b, c) → same type
        seed_fn(
            world,
            lang,
            &format!("{ty_name}_fma"),
            &[("a", ty.clone()), ("b", ty.clone()), ("c", ty.clone())],
            ty.clone(),
        );

        // copysign(a, b) → same type
        seed_fn(
            world,
            lang,
            &format!("{ty_name}_copysign"),
            &[("a", ty.clone()), ("b", ty.clone())],
            ty.clone(),
        );

        // Bit reinterpretation: float ↔ same-width integer (exact, no value
        // conversion). f64 ↔ i64, f32 ↔ i32. Used for IEEE-754 decomposition.
        let int_ty = lang_ty(match ty_name {
            "f32" => "i32",
            _ => "i64",
        });
        seed_fn(
            world,
            lang,
            &format!("{ty_name}_to_bits"),
            &[("a", ty.clone())],
            int_ty.clone(),
        );
        seed_fn(
            world,
            lang,
            &format!("{ty_name}_from_bits"),
            &[("a", int_ty.clone())],
            ty.clone(),
        );
    }
}

/// Map unsigned type names to their intrinsic iN representation.
/// uN types don't exist as separate intrinsics; signedness is per-operation.
fn intrinsic_ty(name: &str) -> &str {
    match name {
        "u8" => "i8",
        "u16" => "i16",
        "u32" => "i32",
        "u64" => "i64",
        other => other,
    }
}

/// Cast intrinsics: `cast_<from>_<to>(value) -> to_type` for all primitive pairs.
/// Includes uN names for stdlib compatibility (e.g. `cast_u8_i32` accepts lang.i8).
fn seed_cast_ops(world: &mut World, lang: Entity) {
    let all_types = [
        "i1", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64",
    ];

    for from in &all_types {
        for to in &all_types {
            // Skip identity (same name) and also skip where both map to same intrinsic
            // (e.g. cast_u8_i8 is a no-op since both are i8)
            if from == to || intrinsic_ty(from) == intrinsic_ty(to) {
                continue;
            }
            // No MIR `Op` yet for unsigned <-> float or for casts to/from `i1`
            // (what `cast_i64_i1` should mean is undecided). Declaring them
            // anyway made every call an ICE at post-mono verify;
            // `every_seeded_intrinsic_has_a_lowering` (mir-lower) keeps the
            // two sides in step.
            let unsigned_float = (from.starts_with('u') && to.starts_with('f'))
                || (from.starts_with('f') && to.starts_with('u'));
            if *from == "i1" || *to == "i1" || unsigned_float {
                continue;
            }
            seed_fn(
                world,
                lang,
                &format!("cast_{from}_{to}"),
                &[("value", lang_ty(intrinsic_ty(from)))],
                lang_ty(intrinsic_ty(to)),
            );
        }
    }
}

/// Pointer intrinsics — generic over pointee type T.
fn seed_pointer_ops(world: &mut World, lang: Entity) {
    let i64_ty = lang_ty("i64");
    let i1_ty = lang_ty("i1");
    let t = param_ty("T");
    let ptr_t = ptr_of(t.clone());

    // Generic pointer ops with type parameter T
    seed_generic_fn(world, lang, "ptr_null", &[], ptr_t.clone());
    seed_generic_fn(
        world,
        lang,
        "ptr_from_address",
        &[("addr", i64_ty.clone())],
        ptr_t.clone(),
    );
    seed_generic_fn(
        world,
        lang,
        "ptr_to",
        &[("value", t.clone())],
        ptr_t.clone(),
    );
    seed_generic_fn(
        world,
        lang,
        "ptr_read",
        &[("ptr", ptr_t.clone())],
        t.clone(),
    );
    // Consuming bitwise move-out of the pointee (`Pointer.take`). Lowers to a
    // MIR `Take`, which produces an @owned value with no `Copyable` requirement
    // — unlike `ptr_read` (a @guaranteed view). Caller owns the result and must
    // not read/drop the pointee again until it is re-initialised.
    seed_generic_fn(
        world,
        lang,
        "ptr_take",
        &[("ptr", ptr_t.clone())],
        t.clone(),
    );
    // Mutable by-reference view of the pointee (used by `Pointer.withMut`).
    // Lowers to `BeginMutBorrowAddr`; the result is passed as a `mutating`
    // closure arg so the pointee is mutated in place.
    seed_generic_fn(
        world,
        lang,
        "ptr_mut_borrow",
        &[("ptr", ptr_t.clone())],
        t.clone(),
    );
    // Stage-1 reference bridge (`Pointer.value` / `.mutatingValue`): borrow
    // views of the pointee with root_provenance = PointerDerived — the
    // escape-checker root that may legally escape returns ("inherits the
    // pointer's contract"). Distinct from ptr_read/ptr_mut_borrow, whose
    // value-typed signatures with/withMut/COW modify depend on.
    seed_generic_fn(
        world,
        lang,
        "ptr_ref",
        &[("ptr", ptr_t.clone())],
        ref_of(t.clone(), false),
    );
    seed_generic_fn(
        world,
        lang,
        "ptr_mut_ref",
        &[("ptr", ptr_t.clone())],
        ref_of(t.clone(), true),
    );
    seed_generic_fn(
        world,
        lang,
        "ptr_write",
        &[("ptr", ptr_t.clone()), ("value", t.clone())],
        unit_ty(),
    );
    seed_generic_fn(
        world,
        lang,
        "drop_in_place",
        &[("ptr", ptr_t.clone())],
        unit_ty(),
    );
    seed_generic_fn(
        world,
        lang,
        "ptr_offset",
        &[("ptr", ptr_t.clone()), ("offset", i64_ty.clone())],
        ptr_t.clone(),
    );
    // cast_ptr reinterprets a ptr[From] as ptr[To]. Callers supply `From`
    // as `_` to let inference fill it from the argument: the canonical form
    // is `lang.cast_ptr[_, To](p)`.
    seed_generic_fn_multi(
        world,
        lang,
        "cast_ptr",
        &["From", "To"],
        &[("ptr", ptr_of(param_ty("From")))],
        ptr_of(param_ty("To")),
    );
    seed_generic_fn(world, lang, "sizeof", &[], i64_ty.clone());
    seed_generic_fn(world, lang, "alignof", &[], i64_ty.clone());
    // Whether copying a `T` is a plain byte copy (no clone, not move-only).
    seed_generic_fn(world, lang, "is_bitwise", &[], lang_ty("i1"));
    // Size / alignment of the value at an address — the only way to measure
    // an unsized pointee, whose layout lives in its function table
    // (existentials). For a sized `T` they are `sizeof` / `alignof`.
    seed_generic_fn(
        world,
        lang,
        "sizeof_val",
        &[("ptr", ptr_t.clone())],
        i64_ty.clone(),
    );
    seed_generic_fn(
        world,
        lang,
        "alignof_val",
        &[("ptr", ptr_t.clone())],
        i64_ty.clone(),
    );
    // `addr`'s address with `from`'s table: how a pointer computed through
    // raw address arithmetic gets back an unsized pointee's table
    // (`RcBox.valuePtr`). For a sized `T` it is just `addr`.
    seed_generic_fn_multi(
        world,
        lang,
        "ptr_with_meta",
        &["T", "U"],
        &[
            ("addr", ptr_of(param_ty("T"))),
            ("from", ptr_of(param_ty("U"))),
        ],
        ptr_of(param_ty("T")),
    );

    // Clone `*src` into the uninitialized `*dst`. An unsized pointee clones
    // through its function table (existentials); a sized one through its
    // `Cloneable` witness. Only for `T: Cloneable` payloads.
    seed_generic_fn(
        world,
        lang,
        "clone_val_into",
        &[("src", ptr_t.clone()), ("dst", ptr_t.clone())],
        unit_ty(),
    );

    // Slices: pack a thin pointer and a count into a fat `ptr[slice[T]]`,
    // and read the count back. The data pointer is `cast_ptr[_, T]`, which
    // reads a fat pointer's first word.
    let slice_ptr = ptr_of(AstType::Named {
        segments: vec![
            PathSegment {
                name: "lang".into(),
                type_args: vec![],
                span: Span::synthetic(0),
            },
            PathSegment {
                name: "slice".into(),
                type_args: vec![t.clone()],
                span: Span::synthetic(0),
            },
        ],
        span: Span::synthetic(0),
    });
    seed_generic_fn(
        world,
        lang,
        "slice_from_parts",
        &[("ptr", ptr_t.clone()), ("count", i64_ty.clone())],
        slice_ptr.clone(),
    );
    seed_generic_fn(
        world,
        lang,
        "slice_count",
        &[("ptr", slice_ptr)],
        i64_ty.clone(),
    );

    // Pointer queries (generic — work on any ptr[T])
    seed_generic_fn(world, lang, "ptr_is_null", &[("ptr", ptr_t.clone())], i1_ty);
    seed_generic_fn(
        world,
        lang,
        "ptr_to_address",
        &[("ptr", ptr_t.clone())],
        i64_ty,
    );
}

/// String intrinsics — raw pointer and length queries on `lang.str`.
/// MIR lowering recognizes these by name (see body_lower.rs).
fn seed_string_ops(world: &mut World, lang: Entity) {
    let str_ty = lang_ty("str");
    let i64_ty = lang_ty("i64");
    let ptr_i8 = ptr_of(lang_ty("i8"));

    seed_fn(world, lang, "str_ptr", &[("s", str_ty.clone())], ptr_i8);
    seed_fn(world, lang, "str_len", &[("s", str_ty)], i64_ty);
}

/// AES, carry-less multiply and SHA-256 instructions. Only for code that has
/// checked `aes_instructions()` or `sha256_instructions()`: without them, the
/// others trap.
fn seed_crypto_ops(world: &mut World, lang: Entity) {
    let i64_ty = lang_ty("i64");
    let ptr_i8 = ptr_of(lang_ty("i8"));

    seed_fn(world, lang, "aes_instructions", &[], lang_ty("i1"));
    seed_fn(world, lang, "sha256_instructions", &[], lang_ty("i1"));
    for (name, target, source) in [
        ("aes_round", "block", "key"),
        ("aes_last_round", "block", "key"),
        ("sha256_block", "state", "block"),
    ] {
        seed_fn(
            world,
            lang,
            name,
            &[(target, ptr_i8.clone()), (source, ptr_i8.clone())],
            unit_ty(),
        );
    }
    for name in ["i64_clmul_low", "i64_clmul_high"] {
        seed_fn(
            world,
            lang,
            name,
            &[("a", i64_ty.clone()), ("b", i64_ty.clone())],
            i64_ty.clone(),
        );
    }
}

/// Misc intrinsics: panic, atomics.
fn seed_misc_ops(world: &mut World, lang: Entity) {
    let str_ty = lang_ty("str");

    // panic() → Never (diverging bare trap). Takes no message: the stdlib
    // caller (`fatalError`) prints the message via the normal I/O path before
    // invoking the trap, so the intrinsic itself is argument-free.
    let never = AstType::Never(Span::synthetic(0));
    seed_fn(world, lang, "panic", &[], never.clone());
    seed_fn(world, lang, "panic_unwind", &[("message", str_ty)], never);

    // Atomic ops — generic over value type
    let t = param_ty("T");
    let ptr_t = ptr_of(t.clone());
    seed_generic_fn(
        world,
        lang,
        "atomic_add",
        &[("ptr", ptr_t.clone()), ("value", t.clone())],
        t.clone(),
    );
    seed_generic_fn(
        world,
        lang,
        "atomic_sub",
        &[("ptr", ptr_t), ("value", t.clone())],
        t,
    );
}
