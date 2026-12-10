# Closure Types Implementation Plan

**Design:** [closure-types-design.md](closure-types-design.md)
**Method:** test-driven, in four PRs. Each PR is green on the full triage
before the next one starts, and each is useful on its own.

## Test strategy

- Location: `lib/kestrel-test-suite/testdata/memory_model/closure_types/`,
  with one directory per PR (`syntax/`, `callable/`, `concrete/`, `erased/`).
- One diagnostic test per distinct error, each with the full `// ERROR:`
  message.
- Execution tests for every cell of the coercion grid, using
  `// expect-exit: 0` and drop counters where ownership matters.
- Existing tests that spell `escaping` or a bare `consuming` closure type are
  rewritten to the new syntax, because the old syntax becomes invalid. John
  approved removing `escaping`. Only the type spelling changes: no assertion
  and no expected output is touched. This affects about 105 `escaping` uses
  and 34 files with `consuming (`.
- Run tests via `/triage` with targeted patterns while iterating, and the
  full suite before each PR.

## PR 1: rename only (no semantic change)

Today's `escaping` is exactly `any` (shared box), and today's `consuming` is
exactly `any consuming` (owned box). This PR changes spelling and nothing else.

### Phase 0: tests
- [ ] `syntax/any_closure_types_parse.ks`: `any (A) -> R`,
      `any mutating (A) -> R` and `any consuming (A) -> R` in parameter, field,
      return and `let` annotation positions.
- [ ] `syntax/escaping_is_removed.ks`: E648 with its full message.
- [ ] `syntax/bare_consuming_fn_type_is_error.ks`: E649 with its full message.

### Phase 1: parser and CST
Files: `kestrel-parser/src/grammar/types.rs`, `kestrel-syntax-tree/kestrel.ungram`
- [ ] `at_any_type` accepts `any` followed by `(`, `mutating` or `consuming`.
- [ ] `any_type` parses a function-type bound: an optional kind token, then
      `TyList -> Ty`. This needs a new `AnyBound` alternative in the ungram.
- [ ] `kinded_fn` stops treating `escaping` as a kind. It still parses
      `escaping (…)` into an error node, so that E648 can point at it.
- [ ] A bare `consuming (A) -> R` still parses, so that E649 can point at it.

### Phase 2: AST
Files: `kestrel-ast/src/ast_type.rs`, `kestrel-ast-builder/src/ast_type.rs`
- [ ] `FnTypeKind` keeps `Escaping` and `Consuming` *internally* for this PR.
      `any (A) -> R` builds `Function { kind: Escaping }`, and
      `any consuming (A) -> R` builds `Function { kind: Consuming }`.
- [ ] `any mutating (A) -> R` is new semantics, so it is deferred to PR 4,
      where the existential path provides it without a new kind. In this PR
      it is a parse-level "not yet supported" error.
- [ ] Rename `keyword()` and `prefix()` (used by error text and docs) to print
      the new spellings.

### Phase 3: type inference
Files: `type-infer/src/solver/equality.rs`, `error.rs`
- [ ] Update the `describe_fn_kind` and `kind_mismatch_note` wording.

### Phase 4: analyzers
Files: `kestrel-analyze/src/decl/` (new `fn_type_syntax.rs`), `AGENTS.md`
- [ ] Add E648 and E649 as DeclChecks over every `AstType::Function` in a
      signature, plus a BodyCheck for annotations inside bodies.
- [ ] Allocate E648 and E649 in `lib/kestrel-analyze/AGENTS.md`, and bump the
      "next free" note.
- [ ] Change the E494 fix-it text from `escaping` to `any`.

### Phase 5: migration
- [ ] Rewrite `lang/std`: the 34 `escaping (` uses (mostly
      `iter/adapters.ks` and `iter/iterator.ks`) and the `consuming (` closure
      types.
- [ ] Rewrite the testdata spellings mechanically with a script, then review
      the diff by hand.
- [ ] Update the docs: `docs/language/closures.md`, `docs/design/closures.md`
      (mark it superseded where the syntax differs), and the `write-kestrel`
      skill.
- [ ] Regenerate `docs/stdlib`.

## PR 2: calling protocols and `some` function types

### Phase 0: tests
- [ ] `callable/user_type_conforms_to_callable.ks`: execution test. A struct
      with `func call(_ args: (Int,)) -> Int` is called as `f(1)`.
- [ ] `callable/some_fn_param_accepts_named_function.ks` and
      `…_accepts_any_closure.ks`: the any → some cell of the grid.
- [ ] `callable/where_clause_fn_bound.ks`: `where F: (Int) -> Int`.
- [ ] `callable/args_conventions_are_refs.ks`:
      `some (mutating Int) -> ()` mutates through `&mutating`.
- [ ] Diagnostics: a non-conforming argument gives E4xx "does not conform to
      'Callable[(Int,), Int]'", and the note renders it as `(Int) -> Int`.

### Phases
- [ ] std: add `lang/std/core/callable.ks` with the three protocols, tagged
      `@builtin(.Callable)`, `.MutatingCallable` and `.ConsumingCallable`. Add
      the tags in `kestrel-ast/src/builtin.rs`.
- [ ] Parser: `some_bound` and `any_bound` (and the `where` bound) accept a
      function type, reusing the Phase 1 helper from PR 1.
- [ ] ast-builder: desugar a function-type bound to
      `Callable*[(conventions → &T / &mutating T / T), R]`, through
      `AstType::Builtin`. This is the single desugaring site.
- [ ] type-infer: call syntax on a value whose type conforms to `Callable*`
      resolves to `call` and builds the `Args` tuple, taking explicit borrows
      per slot. Named functions and view/`any` function values conform through
      compiler-provided witnesses, which are thunks over the existing call
      paths.
- [ ] mir-lower: the witnesses for function values are synthesized thunks.
      User conformances are plain methods.
- [ ] `kestrel-doc` prints the bound back as `some (A) -> R`.

## PR 3: per-literal closure types (unboxed `some`)

This is the largest PR. It replaces the literal retrofit in type-infer.

### Phase 0: tests
- [ ] `concrete/let_keeps_concrete_type.ks`: execution test, no allocation
      (checked with an allocation-counting allocator, as in
      `boxes_use_their_allocator.ks`).
- [ ] `concrete/var_reassign_distinct_literal_is_e200.ks`: E200 with the
      `any` note.
- [ ] `concrete/some_consuming_param_moves_capture_out.ks` and
      `…_unboxed_no_alloc.ks`.
- [ ] `concrete/some_return_captures_by_value.ks`: a counter factory with no
      allocation.
- [ ] `concrete/view_holding_some_into_any_is_e624.ks`.
- [ ] `concrete/ternary_of_two_literals_is_e200.ks`.
- [ ] `concrete/generic_struct_stores_closure.ks`:
      `struct S[F: (Int) -> Int] { f: F }`.
- [ ] One execution test per remaining grid cell (`some` row), with drop
      counts.

### Phases
- [ ] HIR: add a closure type entity per literal, created in hir-lower and
      recorded in the `BodySourceMap`. Mark it with a `ClosureType` component
      that holds the literal's id, for incremental stability.
- [ ] type-infer:
      - `gen_closure` types the literal as its closure type.
      - The calling-protocol conformance comes from the capture plan in
        `captures.rs`: read-only, writes, or moves out.
      - Replace `reconcile_fn_kinds` case 1 and `set_function_kind` with a
        closure-type → expected-type coercion that applies Rule 1 and Rule 2.
      - View targets keep today's view construction. `some` targets are
        conformance. `any` targets are a Box conversion.
- [ ] Capture planning: the destination's ownership need (from the expected
      type) selects by-reference or by-value per capture. `some consuming`
      moves in exactly the captures it moves out.
- [ ] Analyzers: the view → `any` rejection under E624, with the new message.
      Keep E507/E494 provenance for view-holding concrete closures.
- [ ] mir-lower: a closure type lowers to a struct of its captures plus a
      `call` witness. View coercion takes the address of that struct, so it
      becomes a fat ref.
- [ ] Mono: closure types monomorphize like any nominal type. Watch the mangle
      names, since a closure type is named by its literal's def path and index.

## PR 4: `any` closures through the existential path

### Phases
- [ ] hir-lower: `any (A) -> R` lowers to
      `Struct { ClosureBox, [RawExistential { Callable[...] }] }`, and
      `any consuming` to `ConsumingClosureBox`.
- [ ] `existential.rs` vtables cover the `call` requirement. The consuming
      call goes through the `Optional[E]` once-slot (reusing
      `emit_consuming_take`).
- [ ] `any mutating (A) -> R` becomes `any MutatingCallable[...]` in
      `ClosureBox`, with tests for exclusive calls and the retain/borrow
      cells of the grid.
- [ ] The `any` → `any consuming` rewrap allocates an owned box holding the
      shared handle.
- [ ] Delete the 4-word `FuncThick` boxed layout, `CoerceFnKind`,
      `FnKind::{Escaping, Consuming}`, and the `e` / `c`
      mangle tags.
- [ ] Verify: `clone_shim.rs`, `mono/audit.rs`, `verify.rs` and
      `copy-fold` lose their escaping special cases.
- [ ] Rerun every closure and existential test directory. Run valgrind on
      `memory_model/closure_types/erased/`.

## Verification (each PR)

- [ ] Targeted triage run is green.
- [ ] Full triage run before merge, on John's Mac.
- [ ] `cargo fmt` and `cargo clippy` are clean on the changed crates.
- [ ] The crate `docs/architecture.md` files are updated where core types
      change: type-infer in PR 3, mir and mir-lower in PRs 3 and 4.

## Sequencing with #284

PR 1 rebases onto #284 once #284 merges, because #284 introduced the
`ConsumingClosureBox` path that `any consuming` uses. Until then, PR 1 can be
developed on top of the #284 branch.
