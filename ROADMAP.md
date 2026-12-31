# Kestrel Language Roadmap

This document is the **narrative** roadmap — phase descriptions, version themes, and the design rationale behind major decisions. Active task tracking lives on the [GitHub Project board](https://github.com/orgs/kestrellang/projects). For branch model and release cadence see [docs/contributing/git.md](docs/contributing/git.md).

The history below summarizes work that has shipped. The future sections describe what each version is *about*; the issues that implement them live on the board, grouped by milestone.

---

# Preview 1 (0.1 → 0.15)

The foundation. Every primitive Kestrel needs to be a usable language — types, generics, control flow, pattern matching, an execution graph, a memory model, a standard library, and the basic toolchain.

## Phase 1: Type System Foundation

The first compiler stood up the type system end-to-end: aliases, modules with visibility modifiers, primitive types, structs, fields, protocols (with inheritance and conformance), function declarations, function overloading by arity / types / labels, and first-class function types. Type expressions covered tuples, functions, paths, plus the unit and `!` (never) types.

## Phase 2: Generics

Generic type parameters with defaults and arity checking, generic functions, where-clause constraints, and a substitutions system threaded through complex types.

## Phase 3: Values & Expressions

Literals across the primitives plus arrays and tuples; paths and value-bearing symbols; `let`/`var` bindings and assignment expressions with mutability tracking; function and method calls (including overload resolution by arity + labels and instance methods with auto-injected `self`); chained member access; binary, comparison, logical, and unary operators that desugar to method calls; struct instantiation with implicit memberwise initializers; explicit `init {}` blocks; field access and assignment.

## Phase 4: Control Flow

`if`/`else` as expressions, `while` and `loop` with optional labels, labeled `break`/`continue` resolved to their target loop, and `return` with the never type for control transfer.

## Phase 5: Validation & Type Checking

Initializer verification (every field initialized exactly once before return, with `let` enforcing single-assignment), dead-code detection, exhaustive return analysis, never-type propagation, and full type checking across returns / assignments / calls / array elements / struct equality. Tuple indexing landed here.

> **Note on tuple indexing:** chained access (`t.0.1`) requires intermediate variables. The lexer treats `0.1` as a single float token, and disambiguating after the fact would complicate the lexer in ways we didn't want to pay for. The workaround is small enough that the bare lexer wins.

## Phase 6: Generics & Protocols (deeper)

Generic constraint enforcement (collecting methods from all bounds, Self substitution), static methods on type parameters, the `GenericsBehavior` refactor that eliminated `RwLock<WhereClause>` mutation, associated types (with constraints, qualified bindings, defaults, override support), protocol method linking, extensions with conformances (retroactive, generic, specialized, with priority rules), tighter type-parameter assignability, and where-clause equality constraints.

## Phase 7: Type Inference

Local inference (`let x = 42` → `Int`), generic argument inference at call sites, bidirectional type checking with expected-type propagation, type-parameter substitution for static and generic methods, a Hindley-Milner-style constraint solver, and extension-specialization overlap detection that allows non-overlapping specializations like `Box[Int]` vs. `Box[String]`.

## Phase 8: Closures & First-Class Functions

Closure expressions with by-value capture, function references as values, closure parameter inference (including the implicit `it` for single-arg closures), and Swift-style trailing closure syntax with multi-closure labels.

## Phase 9: Enums & Algebraic Data Types

Simple enums, enums with associated values, recursive enums via `indirect`, generic enums with where clauses, full-path and shorthand instantiation, protocol conformance and methods on enums, enum extensions, and pattern matching with exhaustiveness checking, guard clauses, and `if let` / `guard let`.

## Phase 10: Execution Graph (MIR)

A full mid-level IR: basic blocks with terminators, a control-flow graph, primitive / memory / control / call operations, struct + tuple + array + enum-variant construction, casts, string ops, pointer ops, closure ops (including `FuncToEscaping` and `ApplyPartial`). Item lowering for functions, initializers, structs, enums, protocols, extensions, and auto-generated witnesses. Expression and pattern lowering for everything the language could express. A pass system with `MirPass` / `FunctionPass` traits and fixed-point iteration.

## Phase 11: Memory Model

Parameter access modes (`borrow` / `mutating` / `consuming`), an attribute system, the builtin-protocol registry, `Copyable` / `Cloneable` / `not Copyable` with field-level inference, drop semantics with `deinit` blocks (RAII, conditional drops via flags, early drops, temporary drops at end-of-statement, struct/enum field drop ordering), and generics integration that defaults `[T]` to `[T: Copyable]`.

See [docs/memory-model/](docs/memory-model/) for the full memory model specification.

## Phase 13: Standard Library & Language Features

Computed properties and subscripts, protocol extensions with default implementations, the try operator desugaring through `Tryable` / `FromResidual` / `ControlFlowEnum`, the literal-protocol family (`ExpressibleBy*`), `Matchable` / `BooleanConditional` / `Formattable`, init where clauses, associated types in extensions, language intrinsics (cast / integer / float / pointer / atomic in the `lang` namespace), enum-case shorthand, delegating initializers, full string-escape coverage, multi-file spans, and the `--std` / `--no-std` flags.

The standard library itself shipped: I/O, the pong example, reference counting, formatting, error handling, and the test suite that exercises all of it.

## Phase 14: Syntactic Sugar

Array / dictionary / optional / result type syntax, optional / result promotion, throw expressions, the try operator, for-loops, short-circuiting `and` / `or`, null-coalescing, range operators, compound assignment, character literals, string interpolation, null literals, dictionary literals, range and array patterns, irrefutable patterns in function parameters, `let`/`var` static-variable consistency, default function parameters, expression-bodied functions, hardened parser errors, and a real hash implementation behind the scenes.

## Phase 15: Compiler Infrastructure

Parser rewrite, symbol-mangling refactor, the deferred-resolution inference engine (lookups moved from the binder to type inference), unified type transformations, semantic-model passes, incremental compilation, `HirTy::SelfType`, the LSP, the website, the **Flock** package manager, and the **Jessup** version manager. Doc comments (`///`) with structured sections.

---

# Preview 2: Types & Expressiveness (0.16 → 0.20)

This preview rounds out the type system surface — opaque and existential types, attribute-driven derives, expression sugar that's been deferred, the property model (lazy / observed / `mutating get`), and conditional conformance. The class runtime, first planned here, moved to Preview 3 (see below). Each version is a 3-week train cycle. 0.17 is the latest release (`v0.17.0`); 0.18 and 0.19 are implemented on nightly, and nightly is at 0.20.

## 0.16 — Opaque types & language gaps *(shipped)*

Shipped `some Protocol` opaque return types, plus the long-tail of small language gaps that had been collecting: computed properties allowed in protocol extensions, name-collision rules between methods and computed properties, keywords usable as labels, `some` patterns, null patterns, chained guards, normal guard, `Self` constructors, prefix/suffix half-open ranges (`..n`, `n..`), and optional / throwing constructors.

Beyond the original scope, this cycle also landed:

- **References (`&T`)** — borrowed views of a value with compile-time *escape checking* (provenance-based; no lifetime annotations, and none planned). Includes reference conformances (`extend &T: P`), `Optional[&T]` comparison, and reference-yielding iteration. Shipped 2026-06-18.
- **Explicit entry points** — `@main` replaces name-based `main`; entry functions may return `ExitCode`, integer types, `()`, `!`, or a throwing `Result` via the `Exitable` protocol.
- **A second backend** — LLVM 18 codegen, used for optimized builds (`-O1`, `-O2`); Cranelift builds `-O0`.
- **Optimized builds & tool installs** — `kestrel build -O 0|1|2`, and `flock install`, which builds optimized binaries into `~/.flock/bin` by default.

## 0.17 — Boxing & existentials *(shipped)*

*(Existentials slipped to 0.18; see below.)* The plan: existential types (`any Protocol`) — boxed via `GlobalAllocator`, with vtables carrying drop / size / align plus the protocol methods. `any P` is non-Copyable; `Cloneable` is conditional on `P: Cloneable`. Escaping closures get the same boxing treatment when a closure outlives its frame. `indirect case` enum variants heap-box their payloads via the same allocator.

> **TODO — `Pointer(to: <non-place>)` silently addresses a temporary.** `Pointer(to:)` should only be expressible against a *place* (a local `var`, a stored field, etc.), where it addresses real storage and write-through works. Today it also accepts an rvalue — most insidiously a subscript getter result like `Pointer(to: arr(i))` — and silently takes the address of a throwaway stack temporary. The value-semantics are technically correct (you got a pointer to *a* copy of the value), but it's a sharp FFI footgun: a C out-param write (e.g. `kestrel_system_timezone_name(Pointer(to: buf(0)), 256)`) overflows the 1-byte temporary → stack corruption, not a buffer fill. `arr.asPointer()` is the correct idiom for element storage. Still open (it compiles without a diagnostic on 0.20 beta). The fix: reject `Pointer(to: <non-place>)` at the type-check layer with a diagnostic that points at `.asPointer()` / suggests binding to a `var` first. (Surfaced 2026-06-02 in datetime's `TimeZone.system`/`name`/`abbreviationAt`.)

## 0.18 — Attributes, existentials & expression sugar

*(Implemented on nightly.)* The full attribute pipeline parsed and propagated through AST → HIR → MIR. Auto-derived protocols arrive (`@derive(Equatable, Hashable, Cloneable, Comparable)`, with `@default` on enum cases), along with built-in attributes (`@inline`, `@deprecated`, `@unavailable`, `@doc`, `@nonExhaustive`, `@align`, `@layout`).

Existentials (`any P`, `any[B] P`), planned for 0.17, land here: function tables with dynamic dispatch, `as?` / `is` and `is` patterns, and self-conformance (`any P: P`).

The expression sugar first planned as its own release ships here too: optional chaining, the pipe operator (`|>`), and placeholder arguments (`_` for partial application).

Designs: [attributes](docs/plans/attributes/attributes-design.md) · [existentials](docs/plans/existentials/existentials-design.md) · [optional chaining](docs/plans/optional-chaining/optional-chaining-design.md) · [pipe operator](docs/plans/pipe-operator/pipe-operator-design.md) · [placeholder arguments](docs/plans/placeholder-arguments/placeholder-arguments-design.md).

## 0.19 — Properties & conditional conformance

*(Implemented on nightly.)* Lazy properties (`lazy var expensive = compute()`), property observers (`willSet` / `didSet`), a getter that may modify `self`, and conditional conformance (`Box[T]: Copyable where T: Copyable`).

> **The self-modifying getter is spelled `modifying get`** (and `modifying ref`), settled in the stdlib API review; this roadmap first called it `mutating get`. It lets a getter modify `self` (value types only); the call site requires a `var` receiver (E203). See [computed properties](docs/language/computed-properties.md). It unblocks insert-on-read APIs like `Dictionary.subscript(key:inserting:)`, which was removed in 0.13's stdlib and hasn't been added back yet.

## 0.20 — Standard library & polish (Preview 2 milestone)

Standard-library expansion and depth, compiler-speed work, stdlib speedups, and language refinements informed by 0.16 → 0.19 usage. As the last Preview 2 release, it also stabilizes the Preview 2 surface area:

- **A written stability list** — which Preview 2 features can be relied on and which may still change.
- **Issue triage** — the open-issue backlog sorted into Preview 2 blockers and later work.

Landed on nightly so far:

- **Indirect enums** — `indirect enum` / `indirect case` with Rust-`Box` semantics (planned for 0.19, see the [plan](docs/plans/indirect-enums/indirect-enums-plan.md)).
- **Closure types** — the calling protocols (`Callable`, `MutatingCallable`, `ConsumingCallable`), `some (A) -> R` parameters and returns that take any callable without boxing, `&T` parameters in function types, and `any (A) -> R` (formerly `escaping`) closures as boxed existentials. See [closures](docs/language/closures.md) and the [design](docs/plans/closure-types/closure-types-design.md).
- **A reorganized std** — `std.io`, `std.net` and `std.os` are replaced by `std.files` (paths, directories, `walk`, globs), `std.streams` (readable / writable streams, buffering, `Transform` adapters), `std.network` (TCP, UDP, Unix sockets, lookup), `std.system` (processes, environment, platform) and `std.time` (`Duration`, clocks). New collections: `OrderedDictionary`, `OrderedSet`, `SortedDictionary`, `SortedSet`. An `Error` protocol with causes.
- **Packages** — compression (`deflate`, `brotli`, `zstd`, `tar`), serialization formats (`quill/yaml`, `quill/csv`, `quill/msgpack`, `quill/cbor`, `quill/form`, `quill/env`, JSON5 and JSON Lines), image codecs (`images` plus JPEG, WebP, GIF, TIFF, EXR, HDR, DDS, TGA, PNM, PSD, and HEIF/JXL metadata), terminal tools (`ansi`, `tui`, `ignore`), security (`jwt`, `jwks`, `x509`, `otp`), and `bignum`, `containers`, `encoding`, `regex`, `semver`, `vecmath`, `wgpu`.
- **Tooling** — flock gains stores, a checksummed lockfile, `add` / `remove` / `test` / `tree` / `outdated` / `search` / `browse` and minimum Kestrel versions; jessup gains verified installs, per-project toolchains, `which` / `run` / `doctor`.

---

# Preview 3: Concurrency

Built on an effects-lite architecture: async, yield, and throw are modeled as capabilities provided by handlers. The internal design is compatible with the `using` / `given` generalization in Preview 4, and prepares the ground for full algebraic effects in 3.0.

The shape of the work: generators (`generator` / `yield`, CPS / state-machine lowering, lazy sequences), then the class runtime, then async / await built on the same state-machine infrastructure (executor, runtime, `Future` type), then atomics and a memory model for concurrent access (`send` / `sync` capabilities for thread safety). Structured concurrency (task groups, cancellation), async iteration (async generators and async sequences), and async stdlib APIs sit on top of all of that. Closing out the preview: actors or a refined concurrency model, multithreading primitives, and concurrency testing/debugging tools.

**Class runtime** (moved from Preview 2). Class declarations with reference semantics, `===` identity, and weak references. Classes are designed alongside atomics and the `send` / `sync` rules, because both decide how shared objects behave across threads, and actors build on them. Open questions: inheritance (current direction: classes are always final, with shared state coming from protocols with stored fields built on embedding), how references into class storage stay sound, and weak-reference layout (inline count vs side table).

## 0.21 — Testing, debug info & small features

The first Preview 3 release, before the concurrency work starts:

- **Basic testing** — a first built-in way to write and run tests. See the [basic tests proposal](docs/proposals/0001-basic-tests.md).
- **`sealed` protocols** — a protocol with a closed set of conformers, so a `match` over them can be exhaustive. See the [sealed protocols proposal](docs/proposals/0007-sealed-protocols.md).
- **`TypeId`** — a value exposing the type identity that `as?` / `is` already compare, e.g. for dictionaries keyed by type. See the [TypeId proposal](docs/proposals/0008-typeid.md).

`sealed` and `TypeId` are independent of the rest and can move if 0.21 runs long.

**Debug info and panic backtraces** *(beta in 0.21)*. Neither backend emits debug info today, so a debugger or crash report shows raw addresses. This release adds:

- **DWARF from both backends** — line tables, function names, and local variables and their types. `-g full|lines|none` sets the level; debug builds get `full` and optimized builds get `lines` by default.
- **Stack walking** — frame pointers in every build, plus unwind tables (`.eh_frame`) for debuggers.
- **Backtraces on panic** — a panic prints its message, then a backtrace with function names and lines, then traps. Panics still abort and nothing unwinds, so every frame stays in place for a debugger or core dump.

See the [debug info](docs/proposals/0005-debug-info.md) and [panic backtraces](docs/proposals/0006-panic-backtraces.md) proposals.

---

# Preview 4: Expressiveness & Ecosystem

Implicits land here: `using` / `given` implicit parameters, with `GlobalAllocator` migrating to `given Allocator`, and async context (executors, cancellation tokens) migrating to `using`. The effect-lite generalization carries implicit propagation, handler blocks, and effect inference — a stepping-stone to 3.0's algebraic effects.

The rest of the preview is shaped by real-world usage: language features informed by what 0.16 → 0.20 made awkward, the standard library's final shape and depth, and ecosystem tooling.

---

# Release Candidate

WebAssembly target, `const` compile-time evaluation, `unsafe` blocks and escape hatches, and standard-library stabilization. The LLVM backend itself already exists (shipped alongside 0.16) and builds every optimized (`-O1`/`-O2`) program; what remains here is hardening it to full parity with Cranelift.

---

# 2.0: Metaprogramming

User-defined procedural macros (extending `@derive` from 0.18), compile-time reflection (inspecting types, fields, and conformances), `comptime` blocks, and custom attributes that generate code.

---

# 3.0: Algebraic Effects

User-defined `effect` declarations, `handle` blocks, and effect polymorphism (`func map(f: (A) -> B / E) -> Array[B] / E`). The existing async / generators / throw machinery is reframed as built-in effects. Built-in effects: `async`, `throws`, `yield`, `alloc`, `unsafe`, `const` (purity). The whole control-flow story collapses into a single composable model.
