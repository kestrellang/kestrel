Information on the project structure, workflows, quick references, and patterns can be found in /docs/contributing/

## Agent Rules

- Never change a test in order to cajole it to pass, unless I tell you explicitly to, or it uses invalid kestrel syntax. Don't add #[ignore] to tests
- Tests should document the state of the compiler, they don't need to all pass. If a behavior is not working yet, you should add a test to ensure it gets fixed.
- If you hit a roadblock, stop and ask for guidance. Don't revert your changes, throw away changes, or anything. After 3 failed attempts at the same class of fix, STOP. List what was tried, what was ruled out, and ask for guidance before continuing.
- There will be multiple agents working at the same time in this codebase, you will have to share the same branch with them.
- **Before reporting any measurement, establish what you measured.** Run `pwd`, `git log --oneline -1`, and `git rev-parse HEAD`, and report them with the result. If `pwd` is under `.claude/worktrees/`, you are on `main` — currently ~173 commits behind the working branch — and your measurement is about a different compiler. Build fresh (`cargo build --release --bin kestrel`) before measuring; a stale `target/` is the same trap one layer down. A number reported without its base commit is unusable. See [`docs/contributing/verifying-claims.md`](docs/contributing/verifying-claims.md).
- **Don't relay an agent's measurement you haven't reproduced.** Either re-run the load-bearing ones yourself, or attribute them and mark them unverified.


## Debugging
- Debug tracing is the `ktrace!` macro from `kestrel-debug`, gated on the `KESTREL_DEBUG` env var with comma-separated categories: `KESTREL_DEBUG=infer,solver <cmd>`, or `KESTREL_DEBUG=all`. Categories are free-form strings each site picks for itself; those in use today are `infer`, `solver`, `hir-lower`, `copyable`, `static-wf`, `ref-gate`, `op-shape`, `dangle`, `arm-decay`, `clone-shim`, `copy-prop`, `take-alias`, `audit-dup` (post-mono duplication audit), `instantiation` (invariant-1 report), `llvm-verify` (dump LLVM functions that fail verification), `lsp-verify` (LSP persistent-vs-fresh diagnostics check), `vtable`, `observer-audit` (writes that skip a property's observers), `closure-type` (closure literals that get their own type, PR 3 of the closure-types plan). Don't use eprintln!, println!, or any other flags for debugging. When debugging something add `ktrace!("<category>", ...)` to the compiler source code.

## Testing
- **Only run `kestrel-test-suite` through the `/triage` skill** — full suite, targeted subsets, or single tests. Do not invoke `cargo test -p kestrel-test-suite` or the `file_tests-*` binary directly; the triage skill records results in `.triage/triage.db`, supports background runs, and is safe alongside other agents.
- After a run completes, **read the triage results** — check pass/fail counts and failure messages before reporting results. A started run with ignored output is not a test run.
- Only run the full suite before commits, not after every edit. For iteration, pass a targeted pattern to triage.

### Fluid Memory

Whenever you get stuck, and figure something out, add a memory for it so you won't get stuck in that way again1

# Code Quality

Prioritize early returns, avoid code smells such as deep nesting and long functions
Try to reuse existing code rather than rewriting new functions
Code should be terse but include comments explaining what it does and why
All solutions should be clean, comprehensive, and stick to hECS patterns
Always use a single source of truth, don't spread it over multiple locations
Make sure to consider incremental compilation.
Avoid fragile solutions, use holistic solutions that won't break down the line
When you fix a mistake, think about how you can avoid the same mistake being made later
**No name lookups for compiler-known things.** Never identify a lang item, stdlib declaration, lang type, enum case, protocol method or module by its spelling (`name == "Some"`, `"std"`, `"lang"`, `"Copyable"`, `"next"`), and never fall back to a name when the tag is missing. Tag it at the source (`@builtin(.X)` + `ResolveBuiltin`, a marker/`LangType` component set at seeding or load time, a resolution recorded by type-infer) and read the tag. Compiler-generated code that must name a lang item uses `AstType::Builtin`, not a path. A missing tag is an error, not a reason to guess. User-written paths resolve through normal scoping; this rule is about the compiler recognizing its own items.

# Directory-scoped guidance (`AGENTS.md`)

Before editing a file, look for an `AGENTS.md` in its directory or any parent
directory up to the repo root. These files document patterns and principles
that apply inside the containing subtree — design conventions, diagnostic-ID
allocations, analyzer structure, HIR invariants, etc. Nearer files are more
specific and take precedence; the repo-root `CLAUDE.md` is the fallback.

## Proactively capture patterns

While working, watch for reusable patterns, invariants, or design decisions —
things like "we always do X here because Y," "never do Z in this subtree,"
"when adding a new W, update these three places." Examples: a naming rule
picked up from a code review, a new diagnostic-ID allocation, a non-obvious
ordering constraint between passes, a decision to prefer one approach over
another after weighing tradeoffs.

When you notice one, **ask the user** whether to record it in the nearest
applicable `AGENTS.md` (or create a new one scoped to the smallest subtree
where the pattern applies). A one-line ask is enough: "Noticed we're doing X
here — want me to add it to `path/AGENTS.md`?" Don't silently add entries,
and don't hoard patterns for a session-ending summary — capture them as they
come up, while the context is fresh.

## Debugging

Any time you have to trace something through compiler internals, use the kestrel-debug crate