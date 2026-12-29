---
name: write-tests
description: 'Write `.ks` tests for a compiler feature or bug: the `diagnostics` and `execution` kinds, `// ERROR:` and `// WARN:` annotations, where files go under `lib/kestrel-test-suite/testdata/`, and running them through triage.'
---

# Writing Kestrel Tests (lib)

lib tests are **`.ks` files under `lib/kestrel-test-suite/testdata/`** — not Rust code.
There is no `Test::new(...)` builder anymore; each file is a full Kestrel program with
a header that tells the harness what to check.

## File format

Every test file begins with:

```
// test: <kind>
// stdlib: <true|false>

module <Name>

...
```

- `// test:` — `diagnostics`, `execution` or `mir`. Required. An unknown
  kind silently runs as `diagnostics`. `mir` compiles the file and compares
  the lowered MIR against a snapshot (`mir-filter` / `mir-snapshot` headers,
  `lib/kestrel-test-suite/src/mir_snapshot.rs`); use it only when the shape
  of the MIR is the thing under test.
- `// stdlib:` — `false` for unit-like diagnostic tests that don't need stdlib
  (faster, fewer moving parts); `true` when the test uses stdlib types
  (`Int64`, `String`, `Array`, `Char`, etc.). Required.
- Module declaration follows a blank line. Any name works; single-module tests are
  conventional.

### `diagnostics` kind

Static checks only — the harness runs type inference and the analyzers and compares
the emitted diagnostics against `// ERROR:` / `// WARN:` annotations. No code is
executed, and no `@main` is needed (unless the file sets `// executable: true`).

```ks
// test: diagnostics
// stdlib: false

module Test

func add(x: lang.i64, y: lang.i64) -> lang.i64 {
    x  // no error expected here; `x` is i64, function returns i64
}
```

With an expected error:

```ks
// test: diagnostics
// stdlib: false

module Test

struct Foo { var x: lang.i64; var y: lang.i64; }

func test() -> Foo {
    Foo(x: 1) // ERROR: struct 'Foo' has 2 field(s), but 1 argument(s) were provided
}
```

### `execution` kind

The harness compiles the program, runs it, and checks the process exit code.

```ks
// test: execution
// stdlib: true
// expect-exit: 0

module Test

@main
func main() -> Int64 {
    if 2 + 2 != 4 { return 1; }
    0
}
```

- `// expect-exit: <N>` — required for `execution` tests. `0` = pass; other values
  are useful when the test is verifying a specific failure/assertion branch.
- The entry point is the function marked `@main` (without it the build fails with
  E618). Return non-zero from branches you want to signal "this case failed" —
  then cross-reference the exit code in the test name or a comment.
- `// expect-stdout: <text>` checks the whole of stdout (`\n` escapes allowed);
  `// stdout-contains: <text>` checks a substring. Prefer these to encoding
  output in exit codes when the test is about what gets printed.

### Other headers

The harness reads these too (`lib/kestrel-test-suite/src/annotation.rs`):

| Header | Effect |
|---|---|
| `// backends: cranelift,llvm` | Run once per listed backend. Use both for ABI- or optimization-sensitive tests; without it, one run on Cranelift (or LLVM when `KESTREL_BACKEND=llvm`) |
| `// include: other.ks` | Compile another `.ks` (relative to the test) with this one; repeatable |
| `// c-source: shim.c` | Compile and link a C file, for FFI tests; repeatable |
| `// host: linux` / `darwin` | Run only on that OS |
| `// executable: true` | Analyze a `diagnostics` test as an executable build (enables the missing-`@main` check) |
| `// warnings: checked` | See post-mono warnings below |
| `// skip: <reason>` | Skip with a reason. Don't use it to hide a failure; CLAUDE.md wants failing tests to stay visible |

## `// ERROR:` annotation style

- **Substring match** against the diagnostic message.
- **Place on the same line** as the offending token.
- **Write the full expected message**, not a minimal substring. A single word like
  `// ERROR: label` keeps passing if the diagnostic changes to unrelated text —
  the test silently stops verifying what it was meant to verify.
- For long or churn-prone messages, use a long distinctive prefix (enough that no
  other diagnostic would match), not one word.

Good:
```
let x = foo(a: 1); // ERROR: struct 'Foo' has 2 field(s), but 1 argument(s) were provided
```

Avoid:
```
let x = foo(a: 1); // ERROR: label
```

See `lib/kestrel-test-suite/AGENTS.md` for the authoritative rule.

## `// WARN:` annotations

Warnings use the same rules with `// WARN:` (not `WARNING`): substring match,
same line as the diagnostic's primary label, full distinctive message. Bare
`// WARN` matches any warning on that line.

```
struct Handle: Cloneable { // WARN: `Cloneable` type `Handle` has a `deinit` that calls `sys_close`
```

**Every diagnostic in a `diagnostics` test file must be annotated — warnings
included.** An unannotated warning fails the test as "unexpected warning", so
adding a new warning-level analyzer can break existing tests: grep testdata for
files that would trigger it. (Diagnostics coming from the stdlib are not
counted; only those located in the test file.) `// ERROR(E123)` matches by code
for errors, and `// ERROR(E123): message` matches the code and a message
substring together (prefer it: the code pins the diagnostic, the message pins
the case). There is no code form for warnings.

**Post-monomorphization warnings (E508) are checked in `execution` tests.** They
only exist once the program is built, so a `diagnostics` test never sees them.
In an execution test, any `// WARN:` annotation makes the harness match the
build's post-mono warnings two ways (unannotated ones then fail the test). To
assert there are *none*, add the header `// warnings: checked`. Execution tests
without either ignore those warnings. The lint only sees types the program
uses, so instantiate the type in `@main`.

## Where to put the file

`lib/kestrel-test-suite/testdata/` is organized by feature category. Pick the
directory that best describes **what the test exercises**, not where the bug was:

```
attributes/      declarations/   execution/         inference/
builtins/        diagnostics/    execution_graph/   instantiation/
codegen/         expressions/    memory_model/      mir/
patterns/        statements/     stdlib/            types/
validation/
```

Inside a category, group by feature (e.g., `expressions/calls/`,
`patterns/range_matchable/`). Add a new subfolder if none fits.

Test filenames are **snake_case and descriptive** — they show up in triage output
and should read on their own:

```
call_function_with_single_param.ks
char_range_inclusive.ks
struct_init_wrong_arg_count.ks
```

Avoid generic names like `test1.ks` or `basic.ks`.

No `mod.rs` update is needed — the harness discovers files by walking
`testdata/`.

## Process

1. **Understand the feature.** Read the user's request; if needed, consult
   `docs/language/{feature}.md` and any `docs/plans/{feature}/` design docs.
   If you're writing the Kestrel program itself, use the `write-kestrel` skill
   for syntax/idiom guidance.

2. **Search for existing coverage.** Before writing, grep `testdata/` for the
   feature name and related symbols. Do not duplicate existing tests; extend or
   add adjacent cases instead.

3. **Find a similar test to mirror.** Look in the same category directory for a
   test with a similar shape (same kind, similar header, similar module layout).
   Mirror its style unless you have a reason to deviate.

4. **Decide kind and stdlib.** Static rule / diagnostic message / symbol shape →
   `diagnostics`, usually `stdlib: false`. Runtime behavior, codegen, pattern
   matching semantics → `execution`, usually `stdlib: true`.

5. **Write the smallest program that exercises the case.** One concept per file.
   If the bug has several facets, write several files — each with a name that
   describes exactly the case it covers.

6. **Run via triage.** Never invoke `cargo test -p kestrel-test-suite` or the
   `file_tests-*` binary directly — the `/triage` skill records runs in
   `.triage/triage.db`, handles background execution, and is safe alongside
   other agents. Pass a targeted pattern while iterating; save the full suite
   for pre-commit.

7. **Read the triage results.** Pass/fail counts and failure messages — a
   started run with ignored output is not a test run.

## What not to do

- Don't write Rust test code under `tests/` — the harness runs `.ks` files. New
  Rust tests are almost never the right answer for feature coverage. The
  exception is a pure syntax check (tree shape, recovery) in
  `lib/kestrel-parser/tests/`.
- Don't test the same diagnostic message twice across files. One canonical
  reproduction is enough; additional cases should cover *different* trigger
  paths.
- Don't rely on line-number-insensitive assertions like "has some error" when a
  specific `// ERROR:` would pin the exact site.
- Don't set `stdlib: true` by default — `false` is faster when the test doesn't
  import from `std.*`.
- Don't invent new test kinds — only `diagnostics`, `execution` and `mir` exist, and
  an unknown kind silently runs as `diagnostics`.

## Quick checklist

- [ ] File lives under the right `testdata/<category>/<subfolder>/` path
- [ ] Filename is descriptive snake_case ending in `.ks`
- [ ] Header: `// test: ...` + `// stdlib: ...` (+ `// expect-exit:` for execution)
- [ ] Module declaration after blank line
- [ ] Every expected error has `// ERROR: <full distinctive message>` (and every warning `// WARN: ...`) on the right line
- [ ] No duplicate coverage of the same case
- [ ] Ran via `/triage` with a targeted pattern, read the results
