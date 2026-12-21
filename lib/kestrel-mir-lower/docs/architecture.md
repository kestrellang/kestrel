# kestrel-mir-lower Architecture

Lowers typed HIR to OSSA (ownership-SSA) MIR. Consumes ECS declarations, `HirBody`, and inference results; produces a `MirModule` ready for the MIR pass pipeline (drop elaboration, monomorphization) in `kestrel-mir`.

## Pipeline Position

```
Source → Lex → Parse → AST Build → Name Res → HIR Lower → Type Infer → MIR Lower → MIR Passes/Mono → Codegen
                                                                          ^^^
                                                                       this crate
```

## Entry Point and Phases

`lower_module(world, root)` in `lib.rs` is the only entry point. Unlike the
upstream query-driven crates, lowering is mostly plain functions threading a
mutable `LowerCtx` through four phases:

1. **Items** — structs, enums, protocols, function signatures, statics (`items/`)
2. **Witnesses** — one `WitnessDef` per conformance source (`items/witness_lower.rs`)
3. **Static inits** — per-static init thunks + master init injected into main (`items/static_lower.rs`)
4. **Validate** — ICE backstop: no `MirTy::Error` may escape into the module (`validate.rs`)

Function bodies are lowered by `lower_function_body` (`body/mod.rs`), called
from signature lowering in phase 1 and for synthesized init thunks in phase 3.

## Core Types

| Type | Module | Description |
|------|--------|-------------|
| `LowerCtx` | `context.rs` | Module-wide state: world + query handle, `MirModule` under construction, type interner, synthetic-entity allocator |
| `OssaBodyCtx` | `body/mod.rs` | Per-body state: blocks, local map, scope stack, `LiveTracker` |
| `LiveTracker` | `body/mod.rs` | Tracks live @owned values so branches can thread them through block params (see AGENTS.md) |

## Queries

The crate's only HECS query. Everything else is non-memoized functions.

| Query | Input | Output | Purpose |
|-------|-------|--------|---------|
| `IsProtocolMethod` (`context.rs`) | `{ entity, root }` | `Option<Entity>` (the protocol) | Is this entity a protocol member — directly, or as a protocol-extension default? Replaces 8 scattered parent-chain walks with one memoized lookup; used to decide witness-dispatch lowering |

## Module Map

| File | Responsibility |
|------|---------------|
| `lib.rs` | `lower_module` entry point, phase orchestration |
| `context.rs` | `LowerCtx`, `IsProtocolMethod`, witness-key helpers |
| `ty.rs` | `HirTy`/`ResolvedTy` → interned `TyId` |
| `existential.rs` | Existential function tables: per-requirement thunks, the drop thunk, and vtable templates that mono instantiates |
| `ref_sources.rs` | Which call arguments a ref-carrying result may borrow from (MIR view of `ref_source_mask`) |
| `validate.rs` | Post-lowering `MirTy::Error` ICE backstop |
| `items/` | Declaration lowering: struct/enum/protocol/function-sig/static/witness |
| `body/` | Body lowering: expr, stmt, control flow, patterns (via `kestrel-pattern-matching` decision trees), closures, literals |
| `body/closure.rs` | Env struct, synthetic call function, `ApplyPartial` — both capture tiers (see below) |
| `body/closure_type.rs` | Literals with their own `Closure` type: the env-struct value, its `Callable`-family witnesses, capture binding per tier |
| `body/box_member.rs` | Box-entity helpers shared with `indirect.rs`: find a box member through its protocols, peel a handle to its raw pointer |
| `body/call/` | Call emission: arg binding, intrinsics, failable-init unwrapping |

## Closure Lowering Tiers

Captures always come from `ClosureCaptures`; the tier only decides how each
captured place is *represented*. There are two tiers, and they are told
apart by the literal's type, not by a `FnKind`.

**View tier (`(A) -> R` / `mutating (A) -> R`).** The value is a 2-word
`FuncThick` (`FUNC_THICK_WORDS`): a code pointer and an env pointer. Every
captured place is captured by ADDRESS: the env field is `Pointer[T]` into
the enclosing frame, and the body binds each capture the way a `MutBorrow`
param is bound. Reads load through the pointer at each use, so a write
between calls is observed, and a `mutating` body's writes store back into
the original. The env owns nothing, and the value stays frame-bound (E494).
`CoerceFnKind` survives only as the Normal → Mutating relabel of this one
layout.

**Owning tier (a literal headed for `any` or an owning `some`).** Type
inference gives the literal its own `TyKind::Closure { owned: true }`
(`closure_type.rs`). The env struct *is* the value and holds captures by
value (bit-copy a Copyable capture, `clone()` a Cloneable one, move a
non-Copyable one). The literal conforms to `Callable` / `MutatingCallable`
/ `ConsumingCallable` through synthesized witnesses whose prologue unpacks
the `Args` tuple and binds captures per tier (`bind_concrete_captures`).
An `any (A) -> R` slot is an ordinary existential,
`ClosureBox[RawExistential{Callable, Args, Result}]`, so boxing, dropping,
cloning and calling all go through the existential path below. There is no
separate closure box layout and no retain/release shims.

Std's `extend any consuming (…) -> R: ConsumingCallable` blocks are
type-level only: `items::is_one_shot_signature` skips lowering their
members and witnesses, because no MIR value ever has a bare one-shot
function type.

## Existentials

- **Tables and thunks** (`existential.rs`): one template per box and
  protocol (or composition), generic over the payload; requirement, drop,
  clone, discard and take thunks are synthetic generic functions. Mono
  instantiates a template wherever an `ImmediateKind::VTable` literal names
  it.
- **Conversions and calls** (`body/existential.rs`): Box / Unsize / Upcast
  from `TypedBody::existential_conversions`; a requirement on a raw
  existential is a load from the table and a thin call.
- **Type tests** (`body/pattern.rs` + `body/existential.rs`): an `is T`
  switch is a test chain (shared with string literals, `emit_test_chain`).
  Each test compares the box's table pointer with the table literal at `T`
  (tables are interned per payload); `PathElement::Payload` views the data
  word as `&T`. Type-test patterns always lower in place mode.
  `TakePayload` frees the box through `consumeValue` with the take thunk.

## What Lives Elsewhere

- **Layout and mangling** are in `kestrel-mir`, not here — this crate emits
  abstract `MirTy`s; layout is computed by the MIR pass pipeline.
- **Closure captures** come from the `ClosureCaptures` query in
  `kestrel-type-infer`; this crate consumes the plan, never recomputes it.
- **Closure kinds** are decided in `kestrel-type-infer` and read back off the
  resolved type (`ty::to_mir_fn_kind`). `TypedBody.kind_coercions` records
  accepted CROSS-kind cells for replay here. The only view cell,
  `normal → mutating`, keeps the 2-word layout and lowers to a
  `CoerceFnKind` relabel; owning conversions are existential conversions.
- Ownership rules and lowering invariants (live-value threading,
  `value_forwarding` resolution, var_locals) are catalogued in this crate's
  `AGENTS.md`.

## Dependencies

| Crate | Usage |
|-------|-------|
| `kestrel-mir` | `MirModule`, `MirTy`, instructions, terminators — the output IR |
| `kestrel-hecs` | World, `QueryContext`, `QueryFn` |
| `kestrel-hir` / `kestrel-hir-lower` | `HirBody` input + type-annotation lowering queries |
| `kestrel-type-infer` | `InferBody` results, `ResolvedTy`, `ClosureCaptures` |
| `kestrel-ast` / `kestrel-ast-builder` | Decl components (`Callable`, `NodeKind`, …), arg binding |
| `kestrel-name-res` | `ExtensionTargetEntity` and friends |
| `kestrel-pattern-matching` | Match decision trees |
| `kestrel-semantics` / `kestrel-reporting` / `kestrel-span` | Copy semantics, diagnostics, spans |
