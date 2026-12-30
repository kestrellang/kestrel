---
name: feature
description: End-to-end workflow for adding a new language feature that spans several compiler stages (parser through codegen), with design, plan and test gates. For a change to one existing behavior, use `change` instead.
---

# Adding a feature to the Kestrel compiler

A staged workflow with **confirmation gates** at each phase. The point of the
gates is to avoid writing 800 lines of code against a design the user didn't want.
Do not skip them.

## lib pipeline (where your code will go)

```
Source → Tokens → CST → Decls (ECS) → Name Res → HIR → Type Infer → MIR → Codegen
         lexer    parser  ast-builder    name-res    hir-  type-       mir-  codegen-cranelift (-O0)
                          (decls only)               lower infer       lower codegen-llvm (-O1/-O2)
                  bodies: CST ───────────────────────▶ HIR (hir-lower reads the CST)
```

Orthogonal phases:
- **Analyzers** (`kestrel-analyze`) run BodyCheck/DeclCheck passes over components + HIR
  and emit diagnostics. Validation lives here, not in a distinct "validate" crate.
- **Pattern matching** (`kestrel-pattern-matching`) is called from HIR lowering
  and MIR lowering for `match`-family constructs.

Before you start, skim the target crate's `docs/architecture.md` — lib requires
one per crate (see `lib/AGENTS.md`). `kestrel-pipeline` is faster for "which
file owns variant X?".

## Phase 0 — Does it already exist?

Before anything else, check the feature isn't already built under another
name. Search for what it **does**, not for the spelling you were given:

- `docs/language/` for the behavior (the user docs describe shipped features);
- the grammar (`lib/kestrel-syntax-tree/kestrel.ungram`) and `git log -S'<keyword>'`
  for related syntax;
- `lib/kestrel-test-suite/testdata/` for tests of the behavior.

The roadmap and plan docs can lag behind the code. If the behavior already
exists (`mutating get` shipped as `modifying get`, for example), **stop**:
report what exists, how it's spelled and where it's tested, and let the user
decide whether anything should change. A second spelling or a rename is a
language decision, not an implementation detail.

## Phase 1 — Brainstorm

Gather context, with an Explore subagent if you can spawn one (otherwise
search yourself). Come back with:

- **Similar features** already implemented — what pattern should this feature mirror?
- **Touched crates and files** — which pipeline stages need changes?
- **Interactions** — what existing features does this overlap with (generics,
  extensions, protocols, closures, pattern matching)?
- **Error surfaces** — what new diagnostics does this introduce; what existing
  ones does it break?
- **Test precedents** — how is a similar feature tested under
  `lib/kestrel-test-suite/testdata/`?

Then have a short Socratic back-and-forth with the user: surface ambiguities,
edge cases, and any alternative framings the Explore run turned up. Don't pad
it — one or two rounds, aimed at the parts where "how should this behave?" has
more than one reasonable answer.

> **Gate 1 — design direction.** The user confirms the shape before you write
> a design doc. If they redirect, re-run Explore on the new framing rather than
> bolting changes onto a stale picture.
>
> **No one to answer?** (an unattended run, a subagent) Don't approve your own
> gates. Write the open questions and your recommended answers into the design
> doc's "Open questions" section (mark it unresolved), stop there, and report.
> Gates exist because the user owns the language's shape. The same applies to
> the AGENTS.md "ask first" rule: list the patterns you'd add in your report
> instead of adding them.
>
> **Small feature?** Gates 2 and 3 can be one review: write the design and the
> plan, then ask once. Do this when the semantics are settled and the plan is
> mostly mechanical.

## Phase 2 — Design document

Write `docs/plans/{feature_name}/{feature_name}-design.md`:

```markdown
# {Feature Name} Design

## Overview
One paragraph: what it does, why it's needed.

## Syntax
```kestrel
// Example
```

## Semantics
- What it means at the language level
- How it interacts with generics / protocols / extensions / pattern matching
- Copy vs move, access modes, visibility implications

## Pipeline impact
Name the file and function for each change, from reading the code, not from
memory. An unchecked row is a guess; a plan built on it repeats the guess.

| Stage | Change |
|-------|--------|
| Lexer | New tokens? |
| Parser / CST | New SyntaxKind? |
| Decls (ECS) | New components? (Body syntax has no AST — see HIR.) |
| Name Res | Any new scope or visibility rules? |
| HIR | New HirExpr / HirStmt / HirPat variant? Desugaring target? |
| Type Infer | New constraint kind? Oracle changes? |
| Analyzers | New DeclCheck / BodyCheck? |
| MIR / Codegen | New lowering shape? |

## Error cases
| Condition | Diagnostic (full expected message) |
|-----------|-----------------------------------|

## Edge cases
- List them; say how each is handled.

## Open questions (resolved)
- What came up in brainstorm and how it got resolved.
```

> **Gate 2 — design doc.** User confirms before planning.

## Phase 3 — Implementation plan

Write `docs/plans/{feature_name}/{feature_name}-plan.md`. Order is tests first,
then pipeline stages in the order data flows through them. Skip stages that
don't apply (most features don't touch every stage).

```markdown
# {Feature Name} Implementation Plan

## Test strategy
- Diagnostic tests (one per distinct error, full `// ERROR:` message)
- Execution tests (happy-path behavior, edge cases)
- Location: `lib/kestrel-test-suite/testdata/<category>/<feature>/`
- See `write-tests` skill for the `.ks` testdata format.

## Phases

### Phase 0 — Tests (fail first)
Once Gate 2 settles the semantics, these tests can be written right away, as
CLAUDE.md asks ("if something doesn't work yet, add a test"). Put them in their
own commit so a change of plan at Gate 3 can drop them.
- [ ] Diagnostic `.ks` files under `testdata/diagnostics/<feature>/` or the
      most specific category (e.g. `expressions/<feature>/`)
- [ ] Execution `.ks` files with `// expect-exit: 0`
- [ ] Run via `/triage` with a targeted pattern; expect failures.

### Phase 1 — Lexer (only if adding tokens/keywords)
Files: `lib/kestrel-lexer/src/...`
- [ ] Add token; update keyword table if it's a keyword.

### Phase 2 — CST / SyntaxKind (only if adding a new syntactic shape)
Files: `lib/kestrel-syntax-tree/src/...`
- [ ] Add `SyntaxKind` variant(s).

### Phase 3 — Parser
Files: `lib/kestrel-parser/src/grammar/` (`exprs.rs`, `blocks.rs`, `items.rs`,
`patterns.rs`, `types.rs`, …)
- [ ] Parse rule for the new shape.
- [ ] Wire into the existing declaration / expression / statement dispatcher
      so the parser actually reaches it.
- [ ] **A new keyword** has a checklist in kestrel-parser's AGENTS.md
      ("Adding a keyword"): label keywords, `kind_spelling`,
      `at_stmt_boundary`, dispatch, EBNF.
- [ ] **A new statement** (not an expression: `let`, `guard`, `deinit x;`) is
      a `block_items` arm in `grammar/blocks.rs`. The two lists below are for
      expressions only.
- [ ] **Statement-like expressions.** If the new expression can stand alone as
      a statement without a trailing semicolon (like `if`, `while`, `loop`,
      `for`, `match`), add its keyword to `at_stmt_like` / `stmt_like` in
      `grammar/exprs.rs` and its node kind to `is_stmt_like` in
      `grammar/blocks.rs`. Forgetting this produces confusing
      "expected semicolon" errors on the preceding expression:
      ```
      for i in range {
          sum = sum + i
      }
      count  // "expected semicolon" on the for loop
      ```
- [ ] **Sub-expressions followed by `{`.** If the new form contains a
      sub-expression that sits directly before a `{` block (like `range` in
      `for i in range { body }`), parse it with `cond_expr` (in
      `grammar/exprs.rs`), which uses `at_cond_trailing_closure` so the `{`
      is read as the body rather than a trailing closure.

### Phase 4 — Declaration (ECS) builder
Files: `lib/kestrel-ast-builder/src/builders/<feature>.rs` (+ `mod.rs`,
`components.rs`, `build.rs`)
- [ ] Component(s) if the feature carries new data on a declaration entity.
- [ ] Builder function; register it in `build.rs` / `builders/mod.rs` so the new
      CST node reaches it.
- [ ] Decls: modules own the entity; files attach as a `FileId` component.
- [ ] A body-level construct needs nothing here: bodies are lowered from the CST
      by `kestrel-hir-lower` (Phase 6).

### Phase 5 — Name resolution
Files: `lib/kestrel-name-res/src/...`
- [ ] Scope / visibility handling if the feature introduces a new binder or
      changes lookup rules.
- [ ] Update auto-import / std-import rules only if explicitly part of the design.

### Phase 6 — HIR lowering
A new `HirStmt`/`HirExpr` variant: also give an arm to every walk that ends in
`_ => {}` (see kestrel-hir's AGENTS.md). The compiler won't list those.

Files: `lib/kestrel-hir-lower/src/{syntax,expr,stmt,pat,ty,desugar}.rs`
- [ ] `HirExpr` / `HirStmt` / `HirPat` variant — or desugar to existing ones
      (prefer desugar when the semantics overlap with an existing construct).
- [ ] Lowering from the CST: an arm in `lower_expr_node` / `lower_stmt_node` /
      `lower_pat_node` reading the typed view (multi-child syntax decisions go in
      `syntax.rs`); record new nodes/bindings in the `BodySourceMap`.
- [ ] Body-only: HIR has no decl nodes — decls stay as ECS components. Don't
      add declaration variants to HIR.

### Phase 7 — Type inference
Files: `lib/kestrel-type-infer/src/...`
- [ ] New `Constraint` kind (if existing ones don't cover this) plus solver
      handling in `solver/` / `resolve.rs`.
- [ ] Oracle method (`kestrel-semantics` side) if the feature needs a query
      the solver doesn't have today.
- [ ] Ensure Error paths **poison** result TyVars instead of unifying silently,
      but let `solve_equal` / `solve_coerce` return `SolveResult::Error` rather
      than `report_and_poison` (the `type-inference` skill's `pitfalls.md`).

### Phase 8 — Analyzers (validation)
Files: `lib/kestrel-analyze/src/decl/<feature>.rs` or `.../body/<feature>.rs`
- [ ] DeclCheck / BodyCheck analyzer per distinct error class.
- [ ] Register in the analyzer list.
- [ ] Allocate a new diagnostic ID in the range for its area
      (`docs/error-codes.md` lists the ranges: E3xx is patterns, E4xx
      declarations, …) and check the nearest `AGENTS.md` to avoid collisions.
- [ ] **Semantic validation belongs here, not in HIR lowering.** The HIR
      lowerer (`kestrel-hir-lower`) transforms syntax into semantic trees and
      resolves names/types; it does not decide whether a program is
      well-formed. Type checking, pattern validation, and any other semantic
      correctness checks are analyzer passes. Keeping the split clean makes
      validation logic independently testable and keeps the lowerer focused
      on tree construction. (E010–E012 are emitted in HIR lowering; they
      predate the rule and are not a precedent.)

### Phase 9 — MIR lowering / codegen
Files: `lib/kestrel-mir-lower/src/...`, `lib/kestrel-mir/src/...`,
`lib/kestrel-codegen-cranelift/src/...`, `lib/kestrel-codegen-llvm/src/...`
- [ ] MIR shape (OSSA instructions, block params, witness calls). The `mir`
      skill covers the IR and passes; there are no `Rvalue`s any more.
- [ ] Lowering in **both** backends if the feature produces new MIR
      instructions. Test with `// backends: cranelift,llvm`.
- [ ] Watch for monomorphization edge cases: a type parameter still
      unresolved at mono means a substitution was missed upstream.

## Verification
- [ ] Targeted triage run is green.
- [ ] Full triage run before commit (use `/triage` — never `cargo test` directly).
- [ ] `cargo fmt` + `cargo clippy -p <changed crates>` clean.
- [ ] Relevant crate `docs/architecture.md` updated if pipeline position or
      core types changed.
```

> **Gate 3 — plan.** User confirms before implementation.

## Phase 4 — Implementation

Execute phases in order. After each phase, run **targeted** triage on the tests
relevant to that phase and report the result before moving on. Full triage runs
are for pre-commit, not per-edit — see the project `CLAUDE.md` testing rules.

House rules (from `CLAUDE.md`):
- **Never modify a test to make it pass.** Syntactically invalid tests are the
  only exception, and only with explicit go-ahead from the user.
- **Never `#[ignore]` a test.** If it's broken, fix it or surface it.
- **Don't revert changes when stuck.** After 3 failed attempts at the same
  fix, stop, summarize what was tried and ruled out, and ask for guidance.
- **Debug tracing**: use `ktrace!("<category>", …)` plus `KESTREL_DEBUG=<category>`.
  Don't add `eprintln!` / `println!` for debugging.
- **Multi-agent safety**: other agents may be running. Use `/triage` patterns
  scoped to your feature; don't assume exclusive access.
- **Watch for reusable patterns** during implementation — invariants, ordering
  constraints, new diagnostic IDs, "always update these three places when
  adding a W." Ask the user whether to capture each in the nearest
  `AGENTS.md`. Don't batch them up at the end.

## Phase 5 — Documentation

After tests are green:

1. **User-facing docs.** If an existing page in `docs/language/` covers the
   area, extend it; otherwise write `docs/language/{feature}.md` (syntax,
   semantics, examples, gotchas). One fact, one page.
2. **Crate architecture docs.** Update `docs/architecture.md` in any crate
   whose pipeline position, core types, or module map changed. Topic docs
   (`docs/<topic>.md`) get a new entry if the feature warrants a deep dive.
   See `lib/AGENTS.md` for the required structure.
3. **`write-kestrel` skill.** If the feature introduces new syntax or a new
   gotcha future writers should know, update `SKILL.md` or the matching side
   file in `.claude/skills/write-kestrel/`.
4. **Tracking.** Check off items in `ROADMAP.md` / `TODO.md` if they exist for
   this feature.

## When to use a different skill instead

- **`change`** — behavioral tweak to an existing feature (one pipeline stage,
  maybe two). Skip brainstorm and design; go straight to the change.
- **`debug`** — diagnosing a failure, not adding a
  feature.
- **`write-tests`** — writing `.ks` testdata (this skill tells you *what* to
  test; that skill tells you *how* to encode it).
- **`kestrel-pipeline`** — "where does X live?" lookups.
