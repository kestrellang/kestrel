# Preview 2 Stability List (0.20)

0.20 is the last Preview 2 release. This page says which parts of the language
and toolchain you can build on, and which may still change in Preview 3.

> **Draft.** This is a proposed classification. Items marked **(decide)** are
> open questions for the maintainer; see [Open decisions](#open-decisions).

## What the tiers mean

- **Stable.** Written code keeps compiling and means the same thing. A change
  that breaks it needs a deprecation warning (`@deprecated`) for at least one
  release first. Bugs get fixed, and a fix can reject code that only compiled
  because of the bug. **(decide: the promise itself)**
- **May change.** It works and is tested, but its spelling, rules or API can
  change in any release without a deprecation period. Fine for experiments and
  your own projects; expect to edit code when you upgrade.
- **Known gaps.** Things inside stable features that are missing or unsound
  today. Each one lists a workaround.

Nothing here is a 1.0 promise. Kestrel stays pre-1.0 until the Release
Candidate.

---

## Stable

### Core language

| Feature | Since | Guide |
|---|---|---|
| Structs, fields, methods, memberwise and explicit `init` | Preview 1 | [structs](language/structs.md) |
| Enums with associated values, generic enums, `@default` cases | Preview 1 | [enums](language/enums.md) |
| `indirect enum` / `indirect case` | 0.20 | [enums](language/enums.md) |
| Functions: labels, overloading, default parameters, expression bodies | Preview 1 | [functions](language/functions.md) |
| `let` / `var` / `static`, globals | Preview 1 | [variables](language/let-var-static-computed.md) |
| Modules, imports, visibility | Preview 1 | [modules](language/modules.md) |
| Control flow: `if`, `while`, `loop`, `for`, labeled `break` / `continue` | Preview 1 | [syntax](language/syntax.md) |
| Operators, compound assignment, ranges (including `..n`, `n..`) | Preview 1, 0.16 | [compound assignment](language/compound-assignment.md) |
| Literals, string interpolation and format specifiers | Preview 1 | [string interpolation](language/string-interpolation.md) |
| Pattern matching, `if let` / `guard let` / `while let`, exhaustiveness | Preview 1, 0.16 | [pattern matching](language/pattern-matching.md) |
| Optionals, `??`, optional chaining (`?.`) | Preview 1, 0.18 | [optional chaining](language/optional-chaining.md) |
| `Result`, `throws`, `try`, `throw` expressions | Preview 1 | [error handling](language/error-handling.md) |
| `@main` entry points and `Exitable` return types | 0.16 | [entry points](language/entry-points.md) |

### Types and protocols

| Feature | Since | Guide |
|---|---|---|
| Protocols, inheritance, associated types, default implementations | Preview 1 | [protocols](language/protocols.md) |
| Extensions, retroactive and specialized conformances | Preview 1 | [extensions](language/extensions.md) |
| Generics, defaults, `where` clauses | Preview 1 | [generics](language/generics.md) |
| Conditional conformance (`extend Box[T]: P where T: P`) | 0.19 | [extensions](language/extensions.md) |
| Opaque return types (`some P`) | 0.16 | [opaque types](language/opaque-types.md) |
| Existentials (`any P`, `any[CowBox] P`, `any[OwnedBox] P`), `as?`, `is`, `is` patterns | 0.18 | [existentials](language/existentials.md) |
| `@derive(Equatable, Hashable, Cloneable, Comparable)` | 0.18 | [derive](language/derive.md) |

### Properties and access

| Feature | Since | Guide |
|---|---|---|
| Computed properties and subscripts | Preview 1 | [computed properties](language/computed-properties.md), [subscripts](language/subscripts.md) |
| `modifying get` / `modifying ref` **(decide)** | 0.19 | [computed properties](language/computed-properties.md) |
| `willSet` / `didSet` observers | 0.19 | [computed properties](language/computed-properties.md) |
| `lazy var` | 0.19 | [computed properties](language/computed-properties.md) |

### Memory model

| Feature | Since | Guide |
|---|---|---|
| Access modes: `borrow`, `mutating`, `consuming` | Preview 1 | [access modes](memory-model/access-modes.md) |
| `Copyable`, `Cloneable`, `not Copyable`, field-level inference | Preview 1 | [copy semantics](memory-model/copy-semantics.md) |
| `deinit` and drop order | Preview 1 | [drop semantics](memory-model/drop-semantics.md) |
| References (`&T`, `&mutating T`) and escape checking, with no lifetime annotations | 0.16 | [references](language/references.md) |
| Partial moves out of owned values | 0.20 | [memory model](memory-model/overview.md) |
| Integer overflow: traps at `-O0`, wraps at `-O1` / `-O2`, `--overflow-checks on\|off` | 0.20 | [design](design/integer-overflow.md) |

References are stable with a known hole: views into a heap buffer are not
checked against changes to their owner. See [Known gaps](#known-gaps).

---

## May change

| Feature | Since | Why it may change |
|---|---|---|
| Closure types: `Callable` / `MutatingCallable` / `ConsumingCallable`, `some (A) -> R`, `any (A) -> R`, closure kinds **(decide)** | 0.20 | New in 0.20, and `escaping` was just renamed `any`. Kind inference without an expected type is not finished (a closure that writes a capture is rejected today), and `consuming` in function types is missing. |
| Pipe operator (`\|>`) and placeholder arguments (`_`) | 0.18 | Young sugar; how `_` binds inside nested calls may be refined. |
| Indirection protocols (`DecaysFrom` and friends) and member / argument peel | 0.20 | Mostly a library-author surface; the rules are still being tuned with the std. |
| `unsafe func`, `unsafe` expressions and blocks, unsafe protocols | 0.20 | The Release Candidate plans more unsafe escape hatches, which may reshape these. |
| Attributes other than `@main` and `@derive`: `@inline`, `@deprecated`, `@unavailable`, `@doc`, `@nonExhaustive`, `@align`, `@layout` | 0.18 | Not yet in the language guide; arguments and spellings may change. |
| Standard library API **(decide)** | 0.20 | Reorganized in 0.20 (`std.files`, `std.streams`, `std.network`, `std.system`, `std.time`). Stdlib stabilization is a later milestone. |
| `GlobalAllocator` and custom boxes (`Box`, `any[B] P` with your own `B`) | 0.17 | Preview 4 plans to move allocation to `given Allocator`. |
| Packages in `lang/` (compression, `quill-*`, images, `tui`, `jwt`, `regex`, …) **(decide)** | 0.20 | Versioned on their own through flock; each package sets its own stability. |
| `flock` and `jessup` commands, `flock` lockfile and manifest format | 0.20 | Tooling is still growing; the lockfile format may get a version bump. |
| `kestrel` CLI flags other than `build` / `run` / `-O` | 0.16 | Subcommands such as `dump` are for compiler work. |

### Not for use outside the std

- `lang.*` intrinsics (`lang.i64_add`, `lang.overflow_checks`, …) and `@builtin`. These are the
  std's implementation layer and can change in any commit.

---

## Known gaps

These are holes in stable features. Each is a bug to fix or a deliberate
limit, not a sign that the feature will be redesigned.

| Gap | Area | Workaround |
|---|---|---|
| A view into a heap buffer (`let e = &xs(0)`, `&StringSlice`, `&Slice[T]`) can read freed memory if the owner is mutated, reassigned or dropped while the view is live. The compiler does not reject this, and 0.20 keeps it as is. | References | Copy the element, or use the view within one expression. Views of locals and their fields are not affected. |
| Array literals of non-`Copyable` values are accepted and can double-`deinit` at run time. | Generics | Keep non-`Copyable` values out of `Array` for now. |
| A strong cycle of `any` closures leaks; there are no weak references yet. | Closures | Break cycles by hand. Weak references come with the class runtime in Preview 3. |
| Dropping a very long `indirect enum` list (about 100,000 nodes) overflows the stack. | Enums | Unlink long lists in a loop before they drop. |
| `some P` on `let` / `var` bindings and `some Iterable[Element = Int64]` are not implemented; `some ConcreteStruct` is accepted when it should be an error. | Opaque types | Use a concrete type or a generic parameter. |
| `Hashable` / `Matchable` for `&T` are rejected. | References | Compare or hash the owned value. |
| `catch { }` blocks, `Result ?? default`, `try expr ?? throw` | Error handling | `match` on the `Result`, or `.unwrap(or:)` / `.ok() ?? d`. |
| An instantiated generic alias in a binding annotation (`let p: Pair[Int64] = ...`) | Types | Write the aliased type out. |
| Recursive closures, capture lists, and return-type annotations on closure literals | Closures | Use a named function, or set the kind through the expected type. |

Deliberate limits that will not change: no lifetime annotations, references
cannot be stored long-term, no self-referential structs, no stored properties
in extensions. See [memory model limitations](memory-model/limitations.md).

---

## Not in Preview 2

Planned for later previews, so nothing here is stable or available yet:
classes, `===` and weak references (Preview 3), generators and `async` /
`await` (Preview 3), built-in tests, `sealed` protocols and `TypeId` (0.21),
`using` / `given` (Preview 4), WebAssembly, `const` evaluation (Release
Candidate), macros and reflection (2.0), and algebraic effects (3.0). See the
[roadmap](../ROADMAP.md).

---

## Open decisions

These need a maintainer call before 0.20 ships. Each has a proposed answer.

1. **What "stable" promises.** Proposed: no breaking change without one release
   of `@deprecated` warning, and bug fixes may reject code that relied on the
   bug.
2. **Closure types.** Proposed: *may change*, because they landed in 0.20 and
   kind inference is unfinished. The alternative is to call them stable, since
   the std is already built on them.
3. **Standard library.** Proposed: core types (`Optional`, `Result`, `Array`,
   `String`, `Dictionary`, `Set`, ranges, and the literal and operator
   protocols) are stable, and the rest of the std may change until stdlib
   stabilization. The alternative is to mark all of the std as *may change*.
4. **`modifying get` / `modifying ref`.** Proposed: stable. The spelling was
   already settled once in the stdlib API review.
5. **Packages in `lang/`.** Proposed: out of scope for this list; each package
   follows its own version number.
6. **Wrapping overflow tests.** Two old tests (`uintN_overflow_behavior.ks`,
   `int_div_min_value_wraps.ks`) now trap at `-O0`. They should be updated or
   kept as records once the trapping default is confirmed as stable.
