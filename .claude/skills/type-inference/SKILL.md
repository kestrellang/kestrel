---
name: type-inference
description: 'Internals of the type-infer crate: the constraint solver, unification, member resolution, literal defaults and error recovery. Use for "could not infer type", type mismatches, where-clause or associated-type bugs, or changes to the solver.'
---

# type-inference

Operational reference for `lib/kestrel-type-infer/`. Explains the three-phase
architecture, the **18** constraint variants (the crate's `docs/design.md` lists
fewer; it's stale), the solver's fixpoint loop, and every pitfall worth remembering.

## When to open which file

| Question | File |
|---|---|
| How is the solver laid out? What file does what? What's the generate→solve→resolve dance? | `solver.md` — architecture, fn anchors, dispatch map |
| "Could not infer type" cascade, poisoning rules, wrong error count, Error vs Never, wildcard (`_`) infer vars | `pitfalls.md` — symptom-indexed |
| How does a given `Constraint` variant work? | the table below, then the variant's doc comment in `constraint.rs` |
| Where do I add a new `InferError` variant? | `lib/kestrel-type-infer/AGENTS.md` (5-file checklist lives there) |

When unsure: start with `solver.md` for "how it works", `pitfalls.md` for "why it broke."

## Three-phase summary (memorize this)

```
HirBody ─► generate.rs ─► constraints ─► solver/ ─► substitutions ─► resolve.rs ─► TypedBody
           (walk once)    (fixpoint)                  (lower to concrete)
```

**Generate** (`generate.rs`) — walks the HIR once and emits one or more constraints
per expr/pat/stmt. Allocates fresh `TyVar`s, records `expr_types` / `local_types`.

**Solve** (`solver/`) — `try_solve` (`solver/mod.rs`) dispatches each constraint
to its `solve_*` fn, which returns `SolveResult::{Solved, Deferred, Error}`.
Deferred constraints are re-queued. `fixpoint` loops `solve_round` until a round
makes no progress.

The per-body driver is `finish_body` in `obligations.rs`. It alternates
`fixpoint` with the defaulting rules in `DEFAULT_RULES` (operator shape
projections, so `100..=200` becomes `ClosedRange[?lit]` before the literal
defaults; operator literal adoption; `apply_literal_defaults`;
`apply_ref_decay_defaults`), lifting gates (`view_peel_gate`, `synth_gate`,
`view_link_gate`, `decay_wait_gate`) between rounds, then type-parameter
defaults, held literal defaults, `default_never_fallback` and `report_unsolved`.
Read `finish_body` itself for the exact order; it changes.

**Resolve** (`resolve.rs`) — after solving, lowers every `TyVar` to `ResolvedTy`
and builds `TypedBody` (expr types + member entity resolutions + promotions +
inferred type args). Runs member/associated/conformance queries during solving
too; the "resolve" split is conceptual, not file-strict.

## Key types (skim before reading solver code)

| Type | File | Role |
|---|---|---|
| `TyVar(u32)` | `ty.rs` | Index into `InferCtx::types`. Cheap copy. |
| `TySlot` | `ty.rs` | `Unresolved { literal } \| Redirect(TyVar) \| Resolved(TyKind)`. Union-find via `Redirect`. |
| `TyKind` | `ty.rs` | `Struct \| Enum \| Protocol \| SelfType \| TypeAlias \| Tuple \| Function \| Closure \| Param \| AssocProjection \| Never \| RawExistential \| Opaque \| Ref \| Error`. Nominals are split by category (no `Named`); `Closure` is a closure literal's own type; `Ref` is a second-class `&T` |
| `LiteralKind` | `ty.rs` | Integer/Float/String/Bool/Char/Null/Array/Dictionary/StringInterpolation — marker on unresolved literal TyVars |
| `Constraint` | `constraint.rs` | 18 variants (see below) |
| `InferCtx` | `ctx.rs` | Solver state: types vec, constraints queue, errors, resolutions, promotions, type_args, `where_clause_assoc_subs`, `wildcard_tvars`, `errored_coerce_exprs`, the defaulting gates |
| `InferError` | `error.rs` | Diagnostic enum. Every `TyKind::Error` is preceded by a reported `InferError` (ErrorGuaranteed pattern) |
| `TypedBody` | `result.rs` | Output: expr types, resolutions, promotions, inferred type args, errors |

## Constraint variants (18)

All in `constraint.rs`; each solver fn lives in the `solver/` file named.

| Variant | Meaning | Solver fn |
|---|---|---|
| `Equal` | τ₁ = τ₂ structural equality (branches, array elements) | `solve_equal` (`equality.rs`) |
| `Coerce` | Value flow: tries equal, then promotion (`FromValue`) | `solve_coerce` (`equality.rs`) |
| `BorrowPointee` | Fills a borrow expression's `Ref { pointee }` once its inner resolves | `solve_borrow_pointee` (`equality.rs`) |
| `EqualDecayed` | Equal with ref decay: a ref value decays to its pointee for a non-ref target; defers on an unresolved target | `solve_equal_decayed` (`equality.rs`) |
| `AssignTarget` | Assignment to a local: store-through for a ref target, else Coerce; defers while unresolved | `solve_assign_target` (`equality.rs`) |
| `CallableArg` | One argument of a call through a calling protocol into its `f.Args` slot | `solve_callable_arg` (`equality.rs`) |
| `Conforms` | τ : Protocol — deferred until τ is concrete | `solve_conforms` (`conformance.rs`) |
| `Applicable` | Re-checks a member committed while its where clauses were still undecidable | `solve_applicable` (`conformance.rs`) |
| `Associated` | `Container.Name → τ` | `solve_associated` (`assoc.rs`) |
| `Reduce` | Expand a type alias to its substituted definition (+ bound obligations) | `solve_reduce` (`assoc.rs`) |
| `Member` | field/method/init/subscript resolution | `solve_member` (`member.rs`) |
| `Implicit` | `.CaseName` against the expected type | `solve_implicit` (`member.rs`) |
| `ImplicitPat` | pattern form of Implicit (`.Some(x)`) | `solve_implicit_pat` (`member.rs`) |
| `TupleRestPat` | `[a, ...rest, b]` / `(a, ...rest, b)` bindings | `solve_tuple_rest_pat` (`member.rs`) |
| `TupleIndex` | `pair.0` projection | `solve_tuple_index` (`member.rs`) |
| `ForLoopIterator` | A `for` loop's source: an `Iterator` itself, or an `Iterable`'s `iter()` | `solve_for_loop_iterator` (`member.rs`) |
| `Call` | fn or subscript call | `solve_call` (`call.rs`) |
| `OverloadedCall` | one-of-many dispatch | `solve_overloaded_call` (`call.rs`) |

## Verify before recommending

**Anchors drift.** This skill names files and functions, never line numbers.
Before telling the user where to edit, re-grep:

```
rg -n "fn solve_member|fn try_solve" lib/kestrel-type-infer/src/solver/
```

When a new variant lands in `Constraint` or `TyKind`, update the tables above.

## Extending the skill

1. New `Constraint` variant: add to `constraint.rs`, add emission in
   `generate.rs`, add `solve_*` fn + `try_solve_inner` arm, update the table above.
2. New `InferError` variant: 5-file checklist in
   `lib/kestrel-type-infer/AGENTS.md`. Do not skip.
3. New pitfall: add a symptom-indexed entry to `pitfalls.md` with the
   load-bearing fact written out (memory notes aren't shared across machines).

## Rules learned the hard way

These came from per-machine memory notes that aren't in the repo; the facts
are what matter:

- `solve_equal` / `solve_coerce` return `SolveResult::Error`, not
  `report_and_poison`. The test suite relies on the secondary diagnostics.
- The "could not infer type" cascade has several interacting causes
  (`wildcard_tvars`, pattern poisoning); `pitfalls.md` covers them.
- `where_clause_assoc_subs` can refer to itself; check before emitting `Equal`
  in `solve_associated`.
- Use the `WhereClausesOf` query for where clauses; never build a
  `WorldResolver` for them.
- Don't dedupe protocol witnesses by protocol entity; include the type args.
- Static overload resolution must consider arity, not take the first child by name.
- `HirTy` has no `SelfType`: a bare `Item` in `extend Iterator` must be
  substituted, or it leaks into MIR as the protocol type.

Pipeline routing ("where does `ExprFoo` syntax turn into a constraint?") lives in
the `kestrel-pipeline` skill.
