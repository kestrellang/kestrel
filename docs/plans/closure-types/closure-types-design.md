# Closure Types Design

**Status: proposed (2026-12-10).** Not implemented. This design builds on
[docs/design/closures.md](../../design/closures.md), the shipped four-kind
design, and replaces its type syntax. The capture, freeze, copy and drop rules
of that document stay as they are unless a section below says otherwise.

## Overview

Today a closure's *kind* (`normal`, `mutating`, `consuming`, `escaping`) mixes
two independent questions:

- how the closure may be **called**: shared, exclusive, or once;
- how it is **held**: a borrowed view, an erased box, or a concrete value.

There is no unboxed owning closure at all. Every `consuming` and `escaping`
closure that captures something allocates, and generic code has no way to
take "some callable" without erasing it.

This design splits the two axes. The holding axis reuses the `some`/`any`
vocabulary that protocols already have. The result is eight closure forms,
and the coercions between them come from two small rules instead of a
per-pair table. `escaping` goes away; erased closures are spelled `any`.

## Syntax

```kestrel
// Views: borrowed, frame-bound, never allocate. Unchanged from today.
(A) -> R
mutating (A) -> R

// Erased: boxed existentials, may outlive the frame.
any (A) -> R               // was `escaping (A) -> R`
any mutating (A) -> R      // new
any consuming (A) -> R     // was `consuming (A) -> R`; move-only

// Concrete: the closure's own type, no box, static dispatch.
some (A) -> R
some mutating (A) -> R
some consuming (A) -> R
```

The `some` forms are sugar over three builtin-tagged protocols, which refine
each other the way Rust's `Fn: FnMut: FnOnce` do:

```kestrel
@builtin(.ConsumingCallable)
public protocol ConsumingCallable[Args, Result] {
    consuming func call(_ args: Args) -> Result
}

@builtin(.MutatingCallable)
public protocol MutatingCallable[Args, Result]: ConsumingCallable[Args, Result] {
    mutating func call(_ args: Args) -> Result
}

@builtin(.Callable)
public protocol Callable[Args, Result]: MutatingCallable[Args, Result] {
    func call(_ args: Args) -> Result
}
```

| written | means |
|---|---|
| `f: some (A) -> R` | `f: F` with `F: Callable[(A), R]` |
| `f: some mutating (A) -> R` | `F: MutatingCallable[(A), R]` |
| `f: some consuming (A) -> R` | `F: ConsumingCallable[(A), R]` |
| `where F: (A) -> R` | `where F: Callable[(A), R]` |
| `any mutating (A) -> R` | `any MutatingCallable[(A), R]` in `ClosureBox` |
| `any consuming (A) -> R` | `any ConsumingCallable[(A), R]` in `ConsumingClosureBox` |

The spelled-out protocol form stays legal, so code that needs the protocol by
name (an explicit conformance, a `where` clause with other bounds) can use it.

Examples:

```kestrel
func forEach(_ body: (Element) -> ()) { ... }                 // view
func repeat(_ n: Int, mutating _ step: mutating () -> ()) { ... }
func map[U](_ f: some (Element) -> U) -> Array[U] { ... }      // static dispatch
func spawn(consuming _ work: some consuming () -> ()) { ... }

struct Button { var onTap: any () -> () }
struct Task { var run: any consuming () -> () }                // run once, later

func makeCounter() -> some () -> Int {                         // no allocation
    var n = 0
    { n += 1; n }
}

let inc = { (x: Int) in x + 1 }                                // concrete type
```

## Semantics

### The eight forms

| form | env lives | captures | copy class | outlives frame | calls | allocates | dispatch |
|---|---|---|---|---|---|---|---|
| `(A) -> R` | frame | views | Copyable | no | many, shared | never | indirect |
| `mutating (A) -> R` | frame | `&mutating` views | not Copyable | no | many, exclusive | never | indirect |
| `any (A) -> R` | `ClosureBox` (shared) | by value | Cloneable (retain) | yes | many, shared | once, if it captures | indirect |
| `any mutating (A) -> R` | `ClosureBox` (shared) | by value | Cloneable (retain) | yes | many, exclusive | once, if it captures | indirect |
| `any consuming (A) -> R` | `ConsumingClosureBox` (owned) | by value | not Copyable | yes | once | once, if it captures | indirect |
| `some (A) -> R` | inline struct | see capture rule | fold of captures | if it holds no views | many, shared | never | static |
| `some mutating (A) -> R` | inline struct | see capture rule | fold of captures | if it holds no views | many, exclusive | never | static |
| `some consuming (A) -> R` | inline struct | see capture rule | fold of captures | if it holds no views | once | never | static |

There is no consuming *view*. A view borrows its environment from the frame,
so a one-shot call that moves captures out would leave the frame holding
moved-from storage that it then drops again. One-shot closures are always
`some consuming` or `any consuming`.

A capture-free closure, a named function and an enum case constructor have no
environment. They satisfy every form, and boxing them into `any` never
allocates. This is today's `kind_flex` behaviour, kept unchanged.

### Closure literal types

Every closure literal has its own anonymous nominal type. It is a struct of
its captures and conforms to the strongest calling protocol its body allows:

- a body that only reads its captures conforms to `Callable`, and so to all
  three protocols;
- a body that writes a capture conforms to `MutatingCallable`;
- a body that moves a capture out conforms only to `ConsumingCallable`.

The `call` witnesses are synthesized. With no expected type, the literal keeps
its own type, so `let f = { ... }` is concrete. Two distinct literals never
share a type: `var f = { a }` followed by `f = { b }` is a type mismatch, and
the diagnostic suggests `var f: any () -> ()`. An expected type converts the
literal at its creation site, using the coercion rules below.

### Capture rule

This is today's rule, unchanged. A literal captures **by reference** (as views)
unless its destination needs ownership. The destination is decided by the
expected type at the literal:

| destination | captures |
|---|---|
| a view type, or a `some` parameter | by reference: frame-bound, sources frozen (E507) |
| no expected type (`let f = { ... }`) | by reference |
| `any ...` (all three) | by value: copied, cloned or moved in at creation |
| a `some` return type, or a stored `some` field of a generic struct | by value |

One case is added because `some consuming` is now unboxed. A `some consuming`
literal moves in the captures its body moves out, and views the rest, which is
the same as Rust's `FnOnce` inference. If it holds any views it is
frame-bound like any other view.

A concrete closure that holds views carries their provenance. Moving it
anywhere that outlives the viewed places is E494 or E507, exactly as for a view
today. Boxing it into `any` is rejected, which is the view → `any` cell of the
coercion grid.

### Coercions

Every coercion is allowed exactly when both of these rules allow it.

**Rule 1: calling only gets weaker.** normal → `mutating` → `consuming`.

| have ↓ / want → | normal | `mutating` | `consuming` |
|---|---|---|---|
| normal | ✓ | ✓ | ✓ |
| `mutating` | ✗ | ✓ | ✓ |
| `consuming` | ✗ | ✗ | ✓ |

**Rule 2: holding only loosens.** This rule decides what the coercion costs.

| have ↓ / want → | view | `any` | `some` |
|---|---|---|---|
| view | free | ✗ not owned | free (generic) |
| `any` | borrow | retain | free (generic) |
| `some` | borrow | box (one allocation) | free (generic) |

The product of the two rules has one hole: the consuming view does not exist.
A view passed to a `some consuming` parameter is fine, because calling a
read-only or mutating body once never needs to move its captures out. The one
cell whose cost is still open is `any` → `any consuming` (see Open questions,
item 1).

Only Rule 2 costs anything, and the only allocating coercion is boxing a
concrete closure that captures by value into an `any` form.

### Calling-convention pairing

This is E625, kept as it is. A `mutating`-calling parameter (`mutating (A) -> R`,
`some mutating`, `any mutating`) must be declared `mutating`. A
`consuming`-calling one must be declared `consuming`.

### Generics, protocols and extensions

- A `some` closure parameter is an ordinary generic. It monomorphizes per
  closure type, so `map { ... }` inlines its body.
- User types may conform to `Callable` and friends by hand. Call syntax `f(x)`
  on a value of a conforming type resolves to `call`.
- Extensions on the calling protocols work as they do for any protocol.
- An `any` closure is an ordinary existential. It reuses the `any P` path:
  `RawExistential` in type-infer, and vtables, thunks and drop thunks in
  mir-lower. The bespoke 4-word `{fn, env, retain, release}` layout and the
  `CoerceFnKind` instruction are deleted, so there is one erased mechanism.

## Pipeline impact

| Stage | Change |
|---|---|
| Lexer | None. `some`, `mutating` and `consuming` are tokens, and `any` is contextual. `escaping` stops being recognized. |
| Parser / CST | `some_bound` and `any_bound` accept a function type: an optional `mutating`/`consuming` followed by `TyList -> Ty`. `at_any_type` gains lookahead for `(`, `mutating` and `consuming`. `kinded_fn` drops `escaping`. A bare `consuming (A) -> R` still parses, so it can get a targeted error. |
| Decls (ECS) | `FnTypeKind` loses `Escaping` and `Consuming`, keeping `Normal`, `Mutating` and `C`. `AnyBound`/`some` bounds gain a function-type bound, which the ast-builder desugars to `Callable*[Args, Result]` through `AstType::Builtin`. Closure literal types are anonymous nominal entities, created in HIR lowering, conforming to the calling protocols. |
| std | The three protocols go in `lang/std/core/callable.ks`, with new `Builtin` tags. `box_bindings.ks` is unchanged: `ClosureBox` boxes `any` and `any mutating`, and `ConsumingClosureBox` boxes `any consuming`. `escaping` uses are renamed to `any`, and `consuming` closure types to `some consuming` or `any consuming`. |
| Name Res | None. |
| HIR | `HirExpr::Closure` gets the literal's type entity. `HirTy::Function` keeps only view kinds. |
| Type Infer | A literal is typed as its own closure type, not as `TyKind::Function`. The literal-retrofit half of `reconcile_fn_kinds` and `set_function_kind` goes away, replaced by a coercion from closure type to the expected type driven by Rules 1 and 2. View targets keep the current shape. `some` targets become ordinary conformance checks against `Callable*`. `any` targets become ordinary existential Box conversions. `kind_flex` stays for bare functions. `kind_passes` is replaced by the two-rule check. |
| Analyzers | E624 is rephrased as the two rules. E626 (view closure in a field) is unchanged. E648 and E649 are new (below). The E494 fix-it says `any` instead of `escaping`. |
| MIR / Codegen | View lowering is unchanged. `some` closures lower as plain structs with a synthesized `call` witness. `any` closures lower through `existential.rs`. `FnKind` loses `Escaping` and `Consuming`, and the mangle tags `e` and `c` are retired. `closure_box.rs` keeps the `Optional[E]` once-slot for the `any consuming` call. |

## Error cases

| Condition | Diagnostic (full expected message) |
|---|---|
| `escaping (A) -> R` written | **E648** `the 'escaping' closure kind was removed; write 'any (A) -> R'` |
| `consuming (A) -> R` with no `some`/`any` | **E649** `a consuming closure cannot be a view; write 'some consuming (A) -> R' for a parameter or 'any consuming (A) -> R' to store it` |
| view or view-holding `some` into `any` | **E624** `cannot box a closure that borrows from its frame into 'any (A) -> R'` |
| calling capability strengthened (e.g. `mutating` → normal) | **E624** `expected a closure callable as 'normal', found one that is only 'mutating'` (existing `kind_mismatch_note` wording) |
| two distinct literals into one unannotated `var` | E200 type mismatch, with the note `each closure literal has its own type; annotate the variable as 'any (A) -> R' to hold either` |
| `some consuming` param not declared `consuming` | **E625** (existing) |
| `any consuming` called twice | **E500** use after move (existing) |

E648 and E649 take the next free E6xx codes, per `lib/kestrel-analyze/AGENTS.md`.
They are migration diagnostics, so they can be retired after a release.

## Edge cases

- **Ternary or `if` of two literals with no expected type.** The literals have
  distinct types, so there is no join. This is E200 with the `any` note.
  Capture-free literals join as a bare function pointer, as today.
- **Recursion.** A closure cannot name its own type, so a recursive local
  closure needs `any`. This is unchanged in practice, since recursion through
  a local closure already needs `escaping`.
- **Returning `some (A) -> R`.** Uses the existing opaque-return machinery
  (`TyKind::Opaque`). Captures are by value, and a view capture is E494.
- **Stored concrete closures.** A field cannot be `some (A) -> R`. Write a
  generic struct, `struct S[F: (A) -> R] { f: F }`. A literal stored there
  captures by value.
- **Optional closures.** `Optional[any () -> ()]` works as it does today.
  `Optional[some () -> ()]` is only legal where `some` is (parameters and
  returns).
- **Labels and parameter conventions.** Function types have no labels. A
  per-parameter `mutating`/`consuming` convention is carried in the `Args`
  tuple's element conventions (see Open questions, item 2).
- **`@extern(.C)` function types.** `FnTypeKind::C` is untouched.
- **Debug and docs output.** `kestrel-doc` prints `some (A) -> R` back from the
  synthetic generic, as it does for `some P`.

## Open questions

1. **`any` → `any consuming`.** The two box types differ: a shared
   `ClosureBox` handle versus an owned `ConsumingClosureBox`. There are two
   options:
   - (a) Wrap the shared handle in an owned box. This allocates once, but keeps
     `any consuming` an ordinary `any[ConsumingClosureBox] ConsumingCallable`.
   - (b) Make the vtable's consuming-call slot box-agnostic (call, then
     release). This is free, but `any consuming` would no longer fit the
     `any[Box] P` model.

   I recommend (a). It is rare, and it keeps one existential model. The
   matrix page currently shows this cell as free, and should change if we go
   with (a).
2. **Parameter conventions in `Args`.** The protocols take a tuple. A function
   type whose parameters have mixed conventions (`(mutating Int, String) -> ()`)
   needs those conventions in the protocol's `call` signature. One option is a
   compiler-known tuple of conventions. The other is to restrict `some`/`any`
   function bounds to default-convention parameters at first, with a
   diagnostic. This needs a decision before Phase 3 of the plan.
3. **Migration order.** I propose four PRs:
   - (1) Rename only: `escaping` → `any`, and today's boxed `consuming` →
     `any consuming`. The semantics are identical to today, so this is safe.
   - (2) Add the calling protocols and the `some` function-type sugar, for
     user conformances and named functions.
   - (3) Give each literal its own type, with unboxed `some` and
     `some consuming`.
   - (4) Move `any` closures onto the general existential path.

## Resolved during brainstorm

- **`let` keeps the concrete type.** It cannot be reassigned, so the concrete
  type is invisible to the reader, and it avoids a box for locally called
  closures. `var` is concrete too, and the diagnostic suggests `any`. It is
  never silently widened, because that would hide an allocation.
- **Erased closures are spelled `any`, not `escaping`.** `escaping` is removed,
  with no deprecation period.
- **Bounds are protocols under the hood, function types on the surface**
  (option B with A's sugar).
- **Capture rule.** By reference unless the destination needs ownership,
  which is today's rule. An earlier proposal to capture by value everywhere
  except straight-to-parameter was dropped, because it made `let f = { n += 1 }`
  silently mutate a copy.
- **`any consuming` exists.** It is move-only, in the owned box, and is
  today's `consuming` representation under a new name.
- **There is no consuming view** (see The eight forms).
- **The indirect-enum box and allocator choice** is out of scope and parked.
