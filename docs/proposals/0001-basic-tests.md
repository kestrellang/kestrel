# 0001: Basic tests

- **Status:** Draft
- **Target release:** 0.21
- **Author:** jkpdino
- **Tracking issue / PR:** _none yet_

## Summary

Kestrel gets a `test` block in the language, an `assert` statement that
shows the values it compared, and a `kestrel test` command that runs each
test in its own process and prints results for people (human format) or
tools (JSON lines). This is the first step of a larger testing design.
Traits, fixtures, case lists, property tests and fuzzing come later and are
listed under [Future directions](#future-directions); this proposal fixes the
pieces they will build on.

## Motivation

Kestrel has no way to write a test in the language today. Packages work
around it by hand:

- 37 packages under `lang/` have a `tests/` folder, and 54 of their 93 test
  files define their own `check` helper that prints `PASS name` or
  `FAIL name` lines. `flock test` builds each `tests/*.ks` as a program with
  an `@main` and counts those lines in stdout.
- 33 of those folders also carry a `run.sh` script.
- Compiler execution tests report a failed check through the exit code:
  `if eaten != 8 { return 1; }` then `if f() != 8 { return 2; }`. A failure
  prints "exit 2", and you look up which line that was.

```kestrel
// lang/semver/tests/checks.ks today
func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
```

Every package reinvents reporting, a crash in one check hides every check
after it, and nothing can run a single check, filter by name, or give tools
such as triage a stable result format.

(Counts taken at `nightly` `89c18910`.)

## Design

### For users

```kestrel
module cart

test "adds an item" {
    var cart = Cart();
    cart.add("pen");
    assert cart.count == 1;
}

test "rejects a negative quantity" {
    let result = Line.parse("pen x-1");
    assert result.isErr(), "negative quantities must not parse";
}
```

```text
$ kestrel test Sources/*.ks
PASS cart.adds an item (3 ms)
FAIL cart.totals lines (4 ms)
  Sources/Cart.ks:42:5
  assert total(lines) == 7
    left:  6
    right: 7

41 passed, 1 failed, 0 crashed, 0 timed out
```

Tests sit next to the code they test and can see its private declarations.
`kestrel build` checks them but leaves them out of the program.

### Detailed rules

#### The `test` block

- **Syntax:** the contextual keyword `test`, a non-empty string literal, and
  a block. The body is checked like the body of a function returning `()`.
- **Keyword:** `test` is recognized only when a string literal follows it,
  so `test` stays usable as an identifier, label or method name.
- **Placement:** module level only, in any source file. A `test` inside a
  type, an extension or a function body is an error, as `@main` must be a
  free function.
- **Visibility:** the body can use anything its module can see, including
  private declarations.
- **Names:** two tests with the same name in one module are an error. A
  name may not end in `]` (reserved for case IDs, see
  [Compatibility](#compatibility)).
- **ID:** the module path, a dot, then the name, such as `cart.adds an item`.
  `--run`, `-k` filters and triage all use it, so it changes only when the
  module or the name does.

| Build | Test blocks are |
| --- | --- |
| `kestrel build` | Type-checked, then dropped before MIR lowering. They don't rot, and the LSP reports their errors, but they add no code. |
| `kestrel test` | Compiled into a test binary whose generated entry point replaces the program's `@main`. |

#### `assert`

`assert` is a statement the compiler lowers itself, because Kestrel has no
macros.

- **Form:** `assert <Bool expression>` with an optional `, <String>` message.
  A non-`Bool` operand is a type error.
- **Values:** when the top-level operator is `==`, `!=`, `<`, `<=`, `>` or
  `>=`, both sides are shown. Each side is evaluated once, before the
  comparison, so side effects happen exactly as written.
- **Formatting:** a value whose type conforms to `Formattable` prints through
  it. Any other value prints as its type name, such as `<Cart value>`,
  instead of failing to compile.
- **Location:** file, line, column and the expression's source text are fixed
  at compile time.
- **Outside tests:** `assert` is allowed in any function. In a non-test build
  a failure prints the same report to stderr and traps, like `fatalError`.

**How a failure stops the test.** Kestrel has no unwinding: `panic` is an
unconditional trap, so no `deinit` or cleanup runs after it. 0.21 doesn't
need any:

1. A failing `assert` writes its report to the report channel (below).
2. It then traps. The process dies, and the runner marks the test **failed**.
3. A trap with no report (`unwrap()` on `.Err`, an index out of range,
   `fatalError`) is a **crash**.

The first failed `assert` ends the test.

#### The test binary

In a test build the compiler collects every `test` block into a table and
generates an entry point that runs one entry from it. The binary knows
nothing about processes, parallelism or timeouts.

- **The table:** one row per test with its ID, file, line, and the body
  compiled as a function. Rows are sorted by ID so listing is stable.
- **The entry point** replaces any `@main`. A library with no `@main` can be
  tested, and E618 ("exactly one `@main`") doesn't apply to test builds.

| Command | Effect |
| --- | --- |
| `<binary> --list` | Prints every test ID, one per line, and exits 0. |
| `<binary> --run <id>` | Runs that test and exits 0 if it passes. An unknown ID exits 2. |

**The report channel.** The runner passes a file path in the
`KESTREL_TEST_REPORT` environment variable. A failing `assert` writes its
report there as one JSON object before trapping. A file keeps the test's own
`print` output from mixing with reports. Without the variable, the report
goes to stderr in the human format, so running the binary by hand still
works.

#### The runner: `kestrel test`

A new subcommand beside `build`, `fmt` and `dump`. It takes the same source
files and flags as `kestrel build`.

```text
kestrel test Sources/*.ks                   # everything
kestrel test Sources/*.ks -k "cart.*"       # IDs matching a pattern
kestrel test Sources/*.ks --list            # IDs only; nothing runs
```

1. Build the test binary with the same backend rules as `kestrel build`.
2. Run `<binary> --list` and keep the IDs matching `-k`. `*` matches any
   text, dots included, as in triage.
3. Start up to `-j` processes at once (default: the number of CPUs), each
   `<binary> --run <id>` with its own report file and captured stdout and
   stderr.
4. Classify each process when it ends.
5. Print the summary and exit.

| Outcome | How the runner knows |
| --- | --- |
| Passed | Exit 0 and an empty report file |
| Failed | A report in the file; the process trapped after writing it |
| Crashed | Killed by a signal or a nonzero exit, with no report |
| Timed out | Still running after the limit, so the runner killed it |

- **Timeout:** 60 seconds per test by default, `--timeout <seconds>` for the
  whole run.
- **Output:** a passing test's stdout and stderr are dropped unless
  `--show-output` is given; a failing or crashed test always shows them.
- **Order:** results print as tests finish; the summary is sorted by ID.

| Exit code | Meaning |
| --- | --- |
| 0 | Every selected test passed |
| 1 | At least one test failed, crashed or timed out |
| 2 | The build failed, or `-k` matched nothing (a mistyped pattern can't pass silently) |

#### JSON output

`kestrel test --json` prints one JSON object per line to stdout. Every line
carries `"v": 1`; new fields can be added without changing it.

```json
{"v":1,"event":"run","tests":42,"compiler":"0.21.0","backend":"cranelift"}
{"v":1,"event":"result","id":"cart.adds an item","outcome":"passed","ms":3}
{"v":1,"event":"result","id":"cart.totals lines","outcome":"failed","ms":4,"file":"Sources/Cart.ks","line":42,"col":5,"expr":"total(lines) == 7","left":"6","right":"7","message":null,"stdout":"","stderr":""}
{"v":1,"event":"done","passed":40,"failed":1,"crashed":1,"timed_out":0}
```

- `outcome` is `passed`, `failed`, `crashed` or `timed_out`; `crashed` adds
  `signal` or `exit_code`.
- `--list --json` prints `{"v":1,"event":"test","id":…,"file":…,"line":…}`
  per test.
- The `failed` fields are exactly what the report channel holds, so the
  binary and the runner share one schema.

Triage can treat `kestrel test` as it treats `kestrel-test-suite` today:
list IDs, run a pattern, and store each result line.

#### `flock test`

`flock test` runs `kestrel test` over the package's sources and `tests/*.ks`
with `[dev-dependencies]` available, passing `[filter]` as `-k`. Existing
`tests/*.ks` programs with an `@main` keep working the current way until
they are converted.

### Errors

Each needs a code in [error-codes.md](../error-codes.md); the range isn't
chosen yet.

| Condition | Message |
| --- | --- |
| `test` not at module level | `test` blocks must be at module level |
| Duplicate name in a module | a test named '{name}' already exists in module '{module}' |
| Empty name | a test name cannot be empty |
| Name ends in `]` | a test name cannot end in ']' (reserved for test cases) |
| A list after the name | test parameters are not supported yet (planned: traits, fixtures and cases) |
| Non-`Bool` `assert` | `assert` needs a Bool, found '{type}' |

## Implementation notes

| Stage | Change |
| --- | --- |
| Lexer / parser | Contextual `test` at item level; `assert` statement with optional message. |
| Decls (ECS) | A test declaration entity per block, so editing one test invalidates only its queries. |
| Name res | Test bodies resolve in their module's scope, private items included. |
| HIR | `assert` lowers to a comparison whose operands are bound once, plus a cold failure path carrying location, source text and formatted operands. |
| Analyzers | Placement, duplicate-name and name-shape checks. |
| MIR / codegen | Test bodies lowered only in test builds; a generated table and entry point replace `@main`. |
| CLI | New `test` subcommand in `src/main.rs`; process pool, timeouts, report files, JSON writer. |
| flock | `testCommand` calls `kestrel test` instead of building one program per file. |

## Compatibility

Nothing that compiles today changes meaning; `test` and `assert` are
contextual. Five choices are fixed now so later features add to tests
without changing them:

1. **The parenthesised list after the name is reserved.**
   `test "x" (Timeout(5), dir = TempDir(), src in Files("t")) { }` is an
   error in 0.21 that says it is planned.
2. **Case IDs extend test IDs with brackets:** `cart.parses[empty]`. No test
   name ends in `]`, so the forms can't collide.
3. **A process only ever runs one ID.** Cases add rows to the table, and
   fixtures and generators run inside `--run`, so the runner keeps its shape.
4. **The JSON schema only grows** under `v: 1`: new outcomes such as
   `setup_failed` and `skipped`, and fields such as `seed`, `replay` and
   `hash`.
5. **The report channel is the only way a test reports.** Non-fatal failures
   and fixture cleanup later write more records to the same file.

## Alternatives considered

- **Keep tests as programs with `@main` (today's `flock test`).** No compiler
  work, but every package keeps its own reporting, one crash hides every
  later check, and nothing can run or filter a single check.
- **`@test func name()` instead of a block.** Reuses attribute machinery and
  makes names identifiers, but names can't be sentences, and attributes would
  need to take arbitrary values before traits could attach.
- **`assert` as a library function.** Needs no compiler work, but can only
  report "assertion failed" and a line, which is Zig's `expect` problem.
  Showing both values needs the compiler.
- **Run every test in one process.** Faster to start, but one crash or hang
  ends the run, global state leaks between tests, and a test can't be timed
  out without threads and preemption.
- **Report failures on stdout with a marker line.** Simpler, but test output
  can forge or break the marker; Zig hit this with its build runner.
- **Keep going after a failed `assert`.** Shows more failures per run, but
  needs a way to return from nested helpers without unwinding. Deferred to
  when fixtures need cleanup anyway.

## Prior art

| Tool | What we take | What we avoid |
| --- | --- | --- |
| [Zig](https://ziglang.org/documentation/master/#Zig-Test) | `test "name" { }` beside the code, left out of normal builds; filtered tests aren't compiled | Lazy analysis that skips tests in files nobody imports; `expect` that doesn't show values; no way to test that code fails to compile |
| [Blood](https://github.com/anomalyco/blood/blob/dev/docs/guide/testing.md) | Built-in `test` and `assert` that shows both sides; exit 2 when a filter matches nothing | A large, interacting flag surface |
| Swift Testing | `#expect` capturing subexpressions; traits as values (planned for later) | Macros and their compile cost |
| Rust `cargo test` / nextest | `#[test]` beside code; nextest's process per test | Two runners with different behaviour; shared-process output interleaving |
| Go `testing` | Built into the toolchain; one command | Boilerplate `if got != want { t.Errorf(…) }` |
| pytest | Plain `assert` with rich failure output | Hidden fixture wiring and import-time rewriting |

## Open questions

- **May a test body use `try`?** Option one keeps 0.21 bodies `()`-only.
  Option two is `test "x" -> () throws ParseError { … }`, where an `.Err`
  result fails the test and prints the error. Option two is cheap and matches
  Kestrel's error style, but adds syntax that traits and fixtures must fit
  around.
- **Keep `assert` in non-test builds at `-O2`?** This draft keeps it
  everywhere: safer, but it costs time in release code.
- **Where do tests usually live?** In the same file as the code, in
  `tests/*.ks`, or both? `flock` already has a `tests/` convention.
- **Is 60 seconds the right default timeout?**
- **Which error-code range?**
- **How does triage pick up `kestrel test`?** By a mode in
  `.triage/config.toml`, or by `kestrel-test-suite` running stdlib tests
  through `kestrel test` so triage sees one suite.

## Future directions

In rough order, each without changing tests written against this proposal:

1. **Traits** in the reserved list: `Timeout(5)`, tags, skip.
2. **Fixtures** that supply a value and clean up, such as `dir = TempDir()`.
   Once `given` exists, a fixture like `clock = FixedClock(0)` provides
   `given Clock` to the code under test.
3. **Cases:** `src in Files("tests/programs")`, one test ID per case.
4. **Generators and a recording `Source`:** property tests with seeded
   inputs, replay, and shrinking by editing the recorded choices.
5. **Fuzz builds** on the LLVM backend with SanitizerCoverage, reading
   choices from fuzzer bytes.
6. **Snapshots** with an update flag, doctests from `///` examples, and
   per-test content hashes so unchanged tests are skipped.
