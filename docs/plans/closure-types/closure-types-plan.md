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
- [x] `syntax/any_closure_types_parse.ks`: `any (A) -> R`,
      `any mutating (A) -> R` and `any consuming (A) -> R` in parameter, field,
      return and `let` annotation positions.
- [x] `syntax/escaping_is_removed.ks`: E812 with its full message.
- [x] `syntax/bare_consuming_fn_type_is_error.ks`: E813 with its full message.

### Phase 1: parser and CST
Files: `kestrel-parser/src/grammar/types.rs`, `kestrel-syntax-tree/kestrel.ungram`
- [x] `at_any_type` accepts `any` followed by `(`, `mutating` or `consuming`.
- [x] `any_type` parses a function-type bound: an optional kind token, then
      `TyList -> Ty`. This needs a new `AnyBound` alternative in the ungram.
- [x] `kinded_fn` stops treating `escaping` as a kind. It still parses
      `escaping (…)` into an error node, so that E812 can point at it.
- [x] A bare `consuming (A) -> R` still parses, so that E813 can point at it.

### Phase 2: AST
Files: `kestrel-ast/src/ast_type.rs`, `kestrel-ast-builder/src/ast_type.rs`
- [x] `FnTypeKind` keeps `Escaping` and `Consuming` *internally* for this PR.
      `any (A) -> R` builds `Function { kind: Escaping }`, and
      `any consuming (A) -> R` builds `Function { kind: Consuming }`.
- [x] `any mutating (A) -> R` is new semantics, so it is deferred to PR 4,
      where the existential path provides it without a new kind. In this PR
      it is a parse-level "not yet supported" error.
- [x] Rename `keyword()` and `prefix()` (used by error text and docs) to print
      the new spellings.

### Phase 3: type inference
Files: `type-infer/src/solver/equality.rs`, `error.rs`
- [x] Update the `describe_fn_kind` and `kind_mismatch_note` wording.

### Phase 4: analyzers (done differently)
E812 and E813 ended up as parser syntax errors (`kestrel-parser/src/syntax_error.rs`),
raised by `kinded_fn` where the old spelling is parsed. No analyzer was needed, because
the spelling is visible to the parser and nowhere else. E494 and the other closure
diagnostics print the new spellings through `FnTypeKind::keyword()` / `prefix()`.

### Phase 5: migration
- [x] Rewrite `lang/std`: the 34 `escaping (` uses (mostly
      `iter/adapters.ks` and `iter/iterator.ks`) and the `consuming (` closure
      types.
- [x] Rewrite the testdata spellings mechanically with a script, then review
      the diff by hand.
- [x] Update the docs: `docs/language/closures.md`, `docs/design/closures.md`
      (mark it superseded where the syntax differs), and the `write-kestrel`
      skill.
- [x] Regenerate `docs/stdlib`.

## PR 2: calling protocols and `some` function types

### Phase 0: tests (in `callable/`)
- [x] `user_type_conforms_to_callable.ks`: user types conforming to `Callable`
      and `MutatingCallable` are called as `f(x)` and passed to `some`.
- [x] `some_fn_param_accepts_every_callable.ks`: named function, capturing
      literal, `it` literal and `any` closure all pass to `some (A) -> R`.
- [x] `some_consuming_param_takes_any_callable.ks` and
      `some_consuming_called_twice_is_use_after_move.ks` (E500).
- [x] `where_clause_fn_bound.ks` and `callable_protocols_in_where_clause.ks`.
- [x] `non_callable_argument_is_rejected.ks` (E107).
- [ ] `args_conventions_are_refs.ks`: `some (mutating Int) -> ()` mutates
      through `&mutating`. Deferred to PR 3, which builds the per-literal
      witnesses that take `Args` by reference.

### Phases (as built)
- [x] std: `lang/std/core/callable.ks` declares the three protocols with
      associated types `Args` and `Result` (tagged `.CallableArgs` /
      `.CallableResult`), plus the default `callMutating` / `callOnce`.
      Generic parameters were tried first and failed (see the design doc).
- [x] std: `lang/std/core/callable_functions.ks` extends every function type
      of arity 0–6 (`()`, `mutating`, `any`, `any consuming`) with its
      conformance. Function types became extendable through synthetic
      `LangType::Function` entities, like tuples.
- [x] Parser: `some` bounds and `where` bounds accept a function type.
- [x] ast-builder: `split_fn_bounds` is the single desugaring site. It emits
      the `AstType::Builtin` protocol bound, `not Static` / `not Copyable`
      relaxations, and a `CallableSignature` where-constraint that
      type-infer turns into `Args` / `Result` equalities.
- [x] type-infer: call syntax on a non-function conformer resolves to the
      strongest of `call` / `callMutating` / `callOnce` and records it in
      `TypedBody::callable_calls`.
- [x] mir-lower: those calls lower as witness calls on the tuple of args.
- [x] Move tracking: a `callOnce` call consumes its receiver (E500 on reuse).
- [x] `kestrel-doc` prints the bound back as `some (A) -> R`.

## PR 3: per-literal closure types (unboxed `some`)

### As built (first step)

Only a literal headed for a `some` holder gets its own type. Every other
literal keeps today's function-kind retrofit, so nothing that compiled
before changes shape.

- [x] `-> some (A) -> R` return types: `TyKind::Opaque` / `ResolvedTy::Opaque`
      gained `bindings` (pinned `Args` / `Result`), filled by
      `solver::lower::opaque_bound`, the one desugar for both views (the body
      and every caller). A function-bound opaque is move-only for callers.
- [x] `TyKind::Closure { owner, expr, sig, owned }` and
      `ResolvedTy::Closure`. `closure_destination` (generate.rs) finds the
      holder: the opaque return, or a generic reached through the argument's
      pending coercion that must conform to a calling protocol.
      `gen_concrete_closure` types the params from the pinned `Args`.
- [x] Conformance and projections read a closure type through its `sig`
      (`kind_ety`, `structural_view`), so the std function-type extensions
      supply `Callable*` and `Args` / `Result`.
- [x] mir-lower (`body/closure_type.rs`): the value is the environment struct
      (entity from `LowerCtx::closure_type_entity`, generic over the owner's
      params in `origin_type_params` order). The closure function is the
      tier requirement's witness (`self`, `args` tuple); other members bind
      to the protocol-extension defaults.
- [x] Move checker: `closure_holds_views` decides freeze vs move by `owned`.
- [x] Tests in `concrete/`: returned counters and adders, `some` params that
      view and write the frame, `some consuming` moving a capture out, E603.

### Not done yet
- [ ] `let f = { ... }` keeping the concrete type, and E200 for two literals
      in one `var` (needs closure type → view / `any` coercions).
- [ ] `some (mutating A) -> R` literals (`&mutating` elements in `Args`).
- [ ] Copy class as the fold of the captures (closure types are move-only).
- [ ] `some consuming` moving in only the captures it moves out (it owns all
      of them today).

## PR 4: `any` closures through the existential path

### Phases
- [x] hir-lower: `any (A) -> R` lowers to
      `ClosureBox[RawExistential{Callable, Args, Result}]`, and
      `any consuming` to `ConsumingClosureBox` over `ConsumingCallable`.
      A `mutating` param is a `&mutating A` element of `Args`.
- [x] A closure literal converted to `any` gets its own `Closure` type
      (`retype_literal_as_closure`), so the existential Box conversion and
      vtables cover it like any payload. `Args` / `Result` of a `Closure`
      type are answered in `solve_associated` via `function_bound`.
- [x] `any mutating (A) -> R` is `MutatingCallable` in `ClosureBox`. A plain
      `any` body is read-only (E603), as the design says; three tests and
      std were moved to `any mutating`.
- [x] The `any` → `any consuming` rewrap boxes the shared handle into the
      owned box (`ConversionKind::Box`).
- [x] Delete the 4-word `FuncThick` boxed layout, `Op::ClosureWord`,
      `FnKind::{Escaping, Consuming}`, the retain/release shims and
      `closure_box.rs`. `CoerceFnKind` stays for the Normal → Mutating view
      relabel only; `FUNC_THICK_WORDS` is 2.
- [x] `clone_shim.rs`, `mono/audit.rs`, `mono/verify.rs`, `mono/expand.rs`
      and `copy-fold` lost their escaping special cases.
- [x] Std's `extend any consuming (…) -> R` blocks are type-level only:
      `is_one_shot_signature` skips lowering their members and witnesses.
- [x] A `mutating` (or borrowed) param of an `any` / `some` closure type:
      `Constraint::CallableArg` takes the argument as the place a `&mutating`
      / `&` `Args` slot borrows (`TypedBody::callable_ref_args`), and MIR packs
      the borrow into the tuple for the length of the call. A closure literal's
      own type conforms as its all-by-value signature
      (`closure_conformance_sig`).
- [x] Rerun every closure and existential test directory, and run valgrind
      on the owning-closure execution tests (there is no `erased/` directory;
      the `closure_kinds/` execution tests cover it).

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
