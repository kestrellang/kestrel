# Preview 2 Stability Index (0.20)

0.20 is the last Preview 2 release. This page gives each part of the language
and toolchain a **stability score from 1 to 10**: how safe it is to build on
today, and how likely your code is to need edits in a later release.

> **Draft.** This is a proposed scoring. Items marked **(decide)** are open
> questions for the maintainer; see [Open decisions](#open-decisions).

Nothing here is a 1.0 promise. Kestrel stays pre-1.0 until the Release
Candidate.

## The scale

| Score | Meaning | What an upgrade can do to your code |
|---|---|---|
| **10** | Settled. Core to the language since Preview 1. | Nothing. Only bug fixes. |
| **9** | Settled and widely used. | A rare edge case may change, always with a `@deprecated` warning first. |
| **8** | Shipped, documented and used by the std, with small rough edges left. | Small, warned changes. |
| **7** | Stable design, but a known gap whose fix may reject code that compiles today. | Code that relied on the gap may stop compiling. |
| **6** | Documented and working; details are still being tuned. | Small changes without a deprecation period. |
| **5** | Working, but part of the design is still open. | Rules or spellings may change. |
| **4** | New or undocumented; a redesign is possible. | Expect edits. |
| **3** | Planned to be replaced by a later feature. | Expect it to go away. |
| **2** | For compiler work, not programs. | Anything. |
| **1** | Internal to the std. Don't use it. | Anything, in any commit. |

**8 and above** count as *stable*: no breaking change without at least one
release of `@deprecated` warnings. Bug fixes may still reject code that only
compiled because of the bug. **(decide: the promise, and the cut-off at 8)**

---

## Core language

| Feature | Score | Since | Notes |
|---|---|---|---|
| Structs, fields, methods, memberwise and explicit `init` | 10 | Preview 1 | [structs](language/structs.md) |
| Enums with associated values, generic enums | 10 | Preview 1 | [enums](language/enums.md) |
| Pattern matching, `if let` / `guard let` / `while let`, exhaustiveness | 10 | Preview 1 | [pattern matching](language/pattern-matching.md) |
| Control flow: `if`, `while`, `loop`, `for`, labeled `break` / `continue` | 10 | Preview 1 | [syntax](language/syntax.md) |
| Functions: labels, overloading, default parameters, expression bodies | 10 | Preview 1 | [functions](language/functions.md) |
| `let` / `var` / `static`, globals | 10 | Preview 1 | [variables](language/let-var-static-computed.md) |
| Modules, imports, visibility | 9 | Preview 1 | [modules](language/modules.md) |
| Operators, compound assignment, ranges (including `..n`, `n..`) | 9 | Preview 1, 0.16 | [compound assignment](language/compound-assignment.md) |
| Literals, string interpolation and format specifiers | 9 | Preview 1 | [string interpolation](language/string-interpolation.md) |
| Optionals, `??`, optional chaining (`?.`) | 9 | Preview 1, 0.18 | [optional chaining](language/optional-chaining.md) |
| `Result`, `throws`, `try`, `throw` expressions | 9 | Preview 1 | `catch` blocks would be additive. [error handling](language/error-handling.md) |
| `@main` entry points and `Exitable` return types | 9 | 0.16 | [entry points](language/entry-points.md) |
| `indirect enum` / `indirect case`, `@default` cases | 8 | 0.20, 0.18 | Very long lists overflow the stack on drop. [enums](language/enums.md) |

## Types and protocols

| Feature | Score | Since | Notes |
|---|---|---|---|
| Protocols, inheritance, associated types, default implementations | 10 | Preview 1 | [protocols](language/protocols.md) |
| Extensions, retroactive and specialized conformances | 10 | Preview 1 | [extensions](language/extensions.md) |
| Generics, defaults, `where` clauses | 9 | Preview 1 | [generics](language/generics.md) |
| `@derive(Equatable, Hashable, Cloneable, Comparable)` | 9 | 0.18 | [derive](language/derive.md) |
| Conditional conformance (`extend Box[T]: P where T: P`) | 8 | 0.19 | [extensions](language/extensions.md) |
| Opaque return types (`some P`) | 8 | 0.16 | `some ConcreteStruct` is accepted and will become an error. [opaque types](language/opaque-types.md) |
| Existentials (`any P`, `any[CowBox] P`, `any[OwnedBox] P`), `as?`, `is`, `is` patterns | 8 | 0.18 | [existentials](language/existentials.md) |
| Your own box type (`any[B] P` with a custom `B`) | 5 | 0.18 | Tied to the allocator story below. |

## Properties and access

| Feature | Score | Since | Notes |
|---|---|---|---|
| Computed properties and subscripts | 10 | Preview 1 | [computed properties](language/computed-properties.md), [subscripts](language/subscripts.md) |
| `modifying get` / `modifying ref` **(decide)** | 8 | 0.19 | Spelling settled in the stdlib API review. |
| `willSet` / `didSet` observers | 8 | 0.19 | [computed properties](language/computed-properties.md) |
| `lazy var` | 8 | 0.19 | [computed properties](language/computed-properties.md) |

## Memory model

| Feature | Score | Since | Notes |
|---|---|---|---|
| Access modes: `borrow`, `mutating`, `consuming` | 10 | Preview 1 | [access modes](memory-model/access-modes.md) |
| `deinit` and drop order | 10 | Preview 1 | [drop semantics](memory-model/drop-semantics.md) |
| `Copyable`, `Cloneable`, `not Copyable`, field-level inference | 9 | Preview 1 | [copy semantics](memory-model/copy-semantics.md) |
| Partial moves out of owned values | 8 | 0.20 | [memory model](memory-model/overview.md) |
| References (`&T`, `&mutating T`) and escape checking | 7 | 0.16 | Heap views aren't checked against changes to their owner; kept as is for 0.20. [references](language/references.md) |
| Integer overflow: traps at `-O0`, wraps at `-O1` / `-O2`, `--overflow-checks on\|off` | 7 | 0.20 | Two old wrapping tests still need a decision. [design](design/integer-overflow.md) |

## Closures

| Feature | Score | Since | Notes |
|---|---|---|---|
| Closure literals, trailing closures, `it` | 9 | Preview 1 | [closures](language/closures.md) |
| Pipe operator (`\|>`) | 6 | 0.18 | |
| Placeholder arguments (`_`) | 5 | 0.18 | How `_` binds inside nested calls may be refined. |
| Closure types: `Callable` / `MutatingCallable` / `ConsumingCallable`, `some (A) -> R`, `any (A) -> R`, closure kinds **(decide)** | 5 | 0.20 | New in 0.20, and `escaping` was just renamed `any`. A closure that writes a capture needs an expected type to pick its kind, and `consuming` in function types is missing. |

## Advanced and low-level

| Feature | Score | Since | Notes |
|---|---|---|---|
| Indirection protocols (`DecaysFrom` and friends), member and argument peel | 5 | 0.20 | Mostly for library authors; rules still being tuned with the std. [indirection](language/indirection.md) |
| `unsafe func`, `unsafe` expressions and blocks, unsafe protocols | 4 | 0.20 | The Release Candidate plans more escape hatches. [unsafe](language/unsafe.md) |
| `GlobalAllocator` | 3 | 0.17 | Preview 4 plans to move it to `given Allocator`. |
| `lang.*` intrinsics, `@builtin` | 1 | Preview 1 | The std's implementation layer. |

## Attributes

| Feature | Score | Since | Notes |
|---|---|---|---|
| `@main`, `@derive` | 9 | 0.16, 0.18 | |
| `@inline`, `@deprecated`, `@unavailable` | 6 | 0.18 | Not yet in the language guide. |
| `@doc`, `@nonExhaustive` | 5 | 0.18 | Not yet in the language guide. |
| `@align`, `@layout` | 4 | 0.18 | Not yet in the language guide; arguments may change. |

## Standard library **(decide)**

| Area | Score | Notes |
|---|---|---|
| Core types: `Optional`, `Result`, `Array`, `String`, `Dictionary`, `Set`, ranges, literal and operator protocols | 8 | |
| Slices and views: `Slice[T]`, `StringSlice` | 7 | Same heap-view gap as references. |
| `std.files`, `std.streams`, `std.network`, `std.system`, `std.time` | 4 | Reorganized in 0.20. |
| New collections: `OrderedDictionary`, `OrderedSet`, `SortedDictionary`, `SortedSet`; the `Error` protocol | 5 | New in 0.20. |

Packages in `lang/` (compression, `quill-*`, images, `tui`, `jwt`, `regex`, …)
have their own version numbers and aren't scored here. **(decide)**

## Tooling

| Tool | Score | Notes |
|---|---|---|
| `kestrel build` / `run`, `-O 0\|1\|2` | 9 | [tooling](tooling.md) |
| `flock` commands | 5 | Still growing. |
| `jessup` commands | 5 | Still growing. |
| `flock` lockfile and manifest format | 4 | The lockfile format may get a version bump. |
| Other `kestrel` subcommands (`dump`, …) | 2 | For compiler work. |

---

## Known gaps

Holes in features scored 7 and above. Each is a bug to fix or a deliberate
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

Planned for later previews, so nothing here is available yet: classes, `===`
and weak references (Preview 3), generators and `async` / `await` (Preview 3),
built-in tests, `sealed` protocols and `TypeId` (0.21), `using` / `given`
(Preview 4), WebAssembly, `const` evaluation (Release Candidate), macros and
reflection (2.0), and algebraic effects (3.0). See the
[roadmap](../ROADMAP.md).

---

## Open decisions

These need a maintainer call before 0.20 ships. Each has a proposed answer.

1. **What 8 and above promises.** Proposed: no breaking change without one
   release of `@deprecated` warnings, and bug fixes may reject code that relied
   on the bug.
2. **Closure types.** Proposed: 5, because they landed in 0.20 and kind
   inference is unfinished. The std is already built on them, which argues for
   a higher score.
3. **Standard library.** Proposed: core types at 8 and the reorganized modules
   at 4, until stdlib stabilization.
4. **`modifying get` / `modifying ref`.** Proposed: 8.
5. **Packages in `lang/`.** Proposed: not scored here; each package follows its
   own version number.
6. **Wrapping overflow tests.** Two old tests (`uintN_overflow_behavior.ks`,
   `int_div_min_value_wraps.ks`) now trap at `-O0`. They should be updated or
   kept as records once the trapping default is confirmed.
