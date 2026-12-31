# Solver architecture (lib `kestrel-type-infer`)

Flat union-find over `TyVar`s with a fixpoint constraint loop, bidirectional
(check-mode leaves get their expected type). About 31k lines across 26 top-level
files plus `solver/` (8 files); the bulk is `generate.rs`, `resolve.rs` and
`solver/member.rs`. Run `wc -l lib/kestrel-type-infer/src/**/*.rs` for today's sizes.

## Pipeline position

```
CST → AST → name-res → HIR lower → type-infer (HERE) → MIR lower → codegen
```

`InferBody { entity, root }` is the query entry point (`lib.rs`). It reads
`LowerBody`, builds an `InferCtx`, runs `generate()` then `solve()`, and
returns a `TypedBody`.

## File map

Sizes drift; the roles don't. Each file's `//!` header says more.

| File | Role |
|---|---|
| `lib.rs` | `InferBody` query, orchestration, per-body entry |
| `ty.rs` | `TyVar`, `TySlot`, `TyKind`, `LiteralKind` |
| `constraint.rs` | `Constraint` enum (18 variants), `CallArg` |
| `ctx.rs` | `InferCtx`: types vec, constraint queue, resolutions, promotions, type_args, `where_clause_assoc_subs`, `wildcard_tvars`, `errored_coerce_exprs`, defaulting gates |
| `generate.rs` | HIR walk → constraint emission; `gen_expr` / `gen_stmt` / `gen_pat` / `gen_closure` |
| `obligations.rs` | `finish_body`: end-of-body fixpoints, defaulting rules, never fallback, unsolved report |
| `solver/` | `try_solve` dispatch (`mod.rs`) and per-family solver fns: `equality.rs`, `assoc.rs`, `conformance.rs`, `member.rs`, `call.rs`, `defaults.rs`, `lower.rs` |
| `unify.rs` | Structural unification, literal guards, occurs check, Error/Never handling |
| `resolve.rs` | `TypeResolver` trait + `WorldResolver` impl; member/associated/conformance resolution |
| `where_clauses.rs` | `WhereClausesOf` memoized query |
| `entailment.rs`, `entail_layer.rs`, `solver_entail.rs`, `conformance.rs` | Where-clause entailment through the `kestrel-entail` kernel; bound-aware conformance |
| `existential.rs`, `opaque.rs` | `any P` conversions at check leaves; the concrete type behind a `some P` return |
| `captures.rs` | Closure capture plans (place-based), read by MIR lowering |
| `mutating_use.rs` | Which operands an expression uses mutably (shared by captures and access-mode checks) |
| `init_flow.rs` | Whether an assignment fills an empty place or overwrites it |
| `decl_types.rs` | Well-formedness of types written in declarations |
| `optional_chain.rs`, `pipe.rs` | `?.` mode decision; fix-its for a failed `|>` |
| `compare.rs` | Type comparison helpers used by overload/extension dispatch |
| `result.rs` | `TypedBody` output, `ResolvedTy`, lowering from `TyVar` → `ResolvedTy` |
| `error.rs` | `InferError` variants; add-a-variant checklist in `AGENTS.md` |

## Solver entry points (anchors)

The solver is `lib/kestrel-type-infer/src/solver/` (one file per constraint
family). Line numbers drift, so this table names files only: grep for `fn <name>`.

The per-body driver is `finish_body` in `obligations.rs`: fixpoint → literal and
ref-decay defaults → fixpoint → type-param defaults → held literal defaults →
never fallback → `report_unsolved`.

| Fn | File | Note |
|---|---|---|
| `fixpoint` | `mod.rs` | Loops `solve_round` until no progress |
| `solve_round` | `mod.rs` | Drains `ctx.constraints`, dispatches each via `try_solve`, re-queues `Deferred` |
| `try_solve` | `mod.rs` | Match on `Constraint` variant |
| `solve_reduce` | `assoc.rs` | Type-alias/assoc reduction |
| `solve_equal` | `equality.rs` | Bare structural equality |
| `solve_coerce` | `equality.rs` | Equal → fallback to `FromValue` promotion |
| `solve_conforms` | `conformance.rs` | Defer if ty unresolved; else ask resolver |
| `solve_associated` | `assoc.rs` | `Container.Name`, checks `where_clause_assoc_subs` first |
| `solve_call` | `call.rs` | Callee-type-dispatched (Function vs Named) |
| `solve_overloaded_call` | `call.rs` | Score candidates, pick, emit as resolved call |
| `emit_resolved_call` | `call.rs` | Shared emitter for `Call` / `OverloadedCall` resolved result |
| `solve_member` | `member.rs` | The big one: resolve + instantiate + emit where clauses + equate args/return |
| `solve_implicit` | `member.rs` | `.Name(args)` against expected type |
| `solve_implicit_pat` | `member.rs` | Same but for patterns (poisons pat args on mismatch) |
| `solve_tuple_rest_pat` | `member.rs` | `[a, ...rest, b]` binding types |
| `solve_tuple_index` | `member.rs` | `tup.0` projection |
| `apply_literal_defaults` | `defaults.rs` | Between fixpoint phases — converts remaining `Unresolved { literal: Some(_) }` to the builtin default type |
| `default_never_fallback` | `mod.rs` | Last resort: unused generic TyVars → Never |
| `report_unsolved` | `mod.rs` | Phase-4 diagnostic reporting for anything still Unresolved |
| `poison_if_unresolved` | `mod.rs` | Helper: bind an unresolved TyVar to `TyKind::Error` (skips literals — they carry info) |
| `poison_unresolved_type_args` | `mod.rs` | Recursive: poison inner Unresolved args of a `Named` |
| `report_and_poison` | `equality.rs` | Combined report-error-then-poison. **Only** used in phase 4 (see `pitfalls.md`) |
| `lower_hir_ty_sub` | `lower.rs` | HIR type → TyVar, honors `where_clause_assoc_subs` |

## Generation entry points

In `generate.rs`:

- `gen_expr` dispatch: line 60 (`HirExpr` match). Returns the `TyVar` for the
  expression; every branch must `ctx.expr_types.insert(id, tv)` at the end.
- `gen_stmt` dispatch: line 551.
- `gen_pat` dispatch: line 607 (takes scrutinee `TyVar`, constrains it against
  the pattern shape and binds locals).

Rule: every `gen_expr` branch allocates exactly one result `TyVar`, emits
zero-or-more constraints, and returns the `TyVar`. Locals go into
`ctx.local_types` at their binding site; references look them up.

## Unification (`unify.rs`)

`unify(ctx, a, b)` is the core primitive. Steps:

1. `resolve(a)` / `resolve(b)` — follow `Redirect` chain to roots.
2. If `a == b` → `Ok(())`.
3. **Error absorbs**: either side `TyKind::Error` → `Ok(())` silently. This is
   intentional (prevents cascades) but requires the caller to check `is_error`
   BEFORE unifying when it wants to propagate poison. See `pitfalls.md`.
4. **Never unifies with anything**, but does NOT bind an Unresolved side — let
   other constraints win.
5. **Both unresolved** → link via `Redirect`; keep literal marker if either had
   one.
6. **Unresolved non-literal + concrete** → occurs-check, then `Redirect` to
   concrete.
7. **Unresolved literal + concrete** → "literal guard": concrete must conform
   to `ExpressibleBy*<Lit>` protocol (`conforms_to_literal_protocol`). If yes,
   bind; if no, `Err(UnifyError::LiteralGuard)` — `solve_coerce` then falls
   back to promotion.
8. **Both concrete** → `unify_concrete`: structural (Named entity+args; Tuple
   arity+elems; Function arity+params+ret; Param entity).

`UnifyError` variants: `Mismatch`, `LiteralGuard`, `OccursCheck`.

## Literal defaults

After phase-1 fixpoint, any `Unresolved { literal: Some(kind) }` that didn't
get bound by constraint-driven unification gets its builtin default type via
`apply_literal_defaults` (`solver/defaults.rs`). Builtins queried:

- `Integer` → `@builtin(DefaultIntegerLiteralType)` (typically `Int64`)
- `Float` → `DefaultFloatLiteralType` (typically `Float64`)
- `String` → `DefaultStringLiteralType` (`String`)
- `Bool` → `DefaultBooleanLiteralType` (`Bool`)
- `Char` → `DefaultCharLiteralType` (`Char`)
- `Null` → `DefaultNullLiteralType` (`Optional[_]`)
- `Array` → `DefaultArrayLiteralType` — generic; element TyVars linked by the
  originating constraint
- `Dictionary` → `DefaultDictionaryLiteralType` — same

Then a second fixpoint runs to let the new bindings propagate (array-literal
element types, iterator adapters, etc.).

## Type resolver (`resolve.rs`)

`WorldResolver` is the sole impl — exposed to the solver as a trait for
testability, but nothing else implements it in-tree. Reads:

- `VisibleChildrenByName` (name-res query)
- `ExtensionsFor` (name-res query)
- `WhereClausesOf` (local query, `where_clauses.rs`)
- Conformance tables via world components

Key `resolve.rs` methods:

- `resolve_member` — searches receiver's direct children + applicable
  extensions, filters by args/labels, picks best overload.
- `conforms_to` — walks conformance declarations and extension conformances.
  Handles `Param` / `Named(TypeParameter)` by reading where-clause bounds.
- `resolve_associated_type` — handles concrete, `Param`, and `TypeAlias`
  containers. For abstract containers, searches protocol bounds for the assoc
  entity.
- `builtin(BuiltinFeature)` — looks up language-level entities (literal
  protocols, default types, operators).

## Error recovery (ErrorGuaranteed)

Every `TyKind::Error` must be preceded by a reported `InferError`:

1. Push an `InferError` via `ctx.report_error(err)` (which returns an Error
   `TyVar`) or `ctx.errors.push(err) + poison_if_unresolved`.
2. Downstream unifications absorb the Error silently — no cascade.

Failure modes if you skip step 1: you'll see `TyKind::Error` in the output
with NO diagnostic. Always pair them.

**Do not** use `qctx.accumulate(Diagnostic::...)` from inside the solver. That
path is for HIR-lower / decl-level analyzers. Solver errors flow through
`InferError` → `diagnostic.rs` match arm → user-facing diagnostic. See
`lib/kestrel-type-infer/AGENTS.md`.

## Adding an `InferError` variant

Follow the checklist at the top of `lib/kestrel-type-infer/AGENTS.md` (three
files: `error.rs` for the variant, `span`, `code` and `render`; `result.rs`
for `describe_error`; the compiler driver for `error_variant_name` and
`format_error`). It is the single source for that list.

## Adding a `Constraint` variant

1. `constraint.rs` — add variant.
2. `generate.rs` — emit it from the appropriate `gen_*` branch (or via a
   `ctx.foo(...)` helper method on `InferCtx` — add that in `ctx.rs`).
3. `solver/` — new `solve_foo` fn, arm in `try_solve`.
4. Update the constraint table in `SKILL.md`.
5. Tests: `lib/kestrel-test-suite/testdata/type_infer/…` — add a
   `diagnostics` or `execution` case covering the new constraint behavior.
   Run via the `triage` skill, not `cargo test`.

## Query layering

`kestrel-type-infer` depends on:

- `kestrel-hir` for `HirBody` / `HirExpr` / `HirTy` / `HirPat`.
- `kestrel-name-res` for resolution queries (visibility, extensions, scope).
- `kestrel-hecs` for the ECS/query infra.
- `kestrel-ast-builder` for component inspection.
- `kestrel-debug` for `ktrace!` (enabled via `KESTREL_DEBUG=<categories>`, e.g. `KESTREL_DEBUG=infer,solver`).

Downstream crates that consume `TypedBody`:

- `kestrel-analyze` — body-level diagnostics (type checking cascade
  suppression lives here).
- `kestrel-mir-lower` — reads `expr_types`, `resolutions`, `promotions`,
  `type_args` to emit MIR.
