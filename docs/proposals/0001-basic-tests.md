# 0001: Basic Tests

- **Status:** Draft
- **Target release:** 0.21
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0002: Assert](0002-assert.md)

## Summary

Kestrel gets a `test` block in the language and a `kestrel test` command
that runs each test in its own process. Results print for people, or as JSON
lines for tools. Tests check their results with `assert`, described in
[0002](0002-assert.md). This is the first step of a larger testing design:
traits, fixtures, case lists, property tests and fuzzing come later and are
listed under [Future directions](#future-directions). This proposal fixes the
pieces they will build on.

## Motivation

Kestrel has no way to write a test in the language today. Packages work
around it by hand:

- Over half of the test files in the standard distribution define their own
  `check` helper that prints `PASS name` or `FAIL name`, and `flock test`
  builds each file in `tests/` as a program and counts those lines.
- Most packages with tests also carry a `run.sh` script.
- The compiler's own execution tests report a failure through the exit code,
  so a failure prints "exit 2" and you look up which check that was.

```kestrel
// A typical hand-written helper today
func check(name: String, got: String, want: String) {
    if got == want {
        print("PASS \(name)\n");
    } else {
        print("FAIL \(name)\n  got  \(got)\n  want \(want)\n");
    }
}
```

Every package reinvents reporting, a crash in one check hides every check
after it, and nothing can run a single check, filter by name, or give tools a
stable result format.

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
- **Keyword:** `test` is a keyword only when a string literal follows it, so
  it stays usable as a name everywhere else.
- **Placement:** module level only, in any source file. A `test` inside a
  type, an extension or a function is an error.
- **Visibility:** the body can use anything its module can see, including
  private declarations.
- **Names:** two tests with the same name in one module are an error. A
  name may not end in `]`, which is reserved for test cases (see
  [Compatibility](#compatibility)).
- **ID:** the module path, a dot, then the name, such as `cart.adds an item`.
  Filters and tools use it, so it changes only when the module or the name
  does.

| Build | Test blocks are |
| --- | --- |
| `kestrel build` | Type-checked, then dropped. Their errors still show up in the editor, but they add no code. |
| `kestrel test` | Compiled into a test binary whose generated entry point replaces the program's `@main`. |

#### How a test ends

A test passes when its body returns. A failing `assert` writes its report to
the report channel (below), then stops the process. Kestrel has no
unwinding, so nothing runs after a failure, and 0.21 doesn't need it to:

| Outcome | Cause |
| --- | --- |
| Passed | The body returned. |
| Failed | An `assert` failed and wrote a report. |
| Crashed | The process stopped with no report, for example `unwrap()` on an error, an index out of range, or `fatalError`. |
| Timed out | The test ran past its time limit. |

The first failed `assert` ends the test.

#### The test binary

In a test build the compiler collects every `test` block into a table and
generates an entry point that runs one entry from it. The binary knows
nothing about processes, parallelism or timeouts.

- **The table:** one row per test with its ID, file, line, and the body
  compiled as a function. Rows are sorted by ID so listing is stable.
- **The entry point** replaces any `@main`. A library with no `@main` can be
  tested, and the "exactly one `@main`" rule doesn't apply to test builds.

| Command | Effect |
| --- | --- |
| `<binary> --list` | Prints every test ID, one per line, and exits 0. |
| `<binary> --run <id>` | Runs that test and exits 0 if it passes. An unknown ID exits 2. |

**The report channel.** The runner passes a file path in the
`KESTREL_TEST_REPORT` environment variable, and a failing `assert` writes its
report there as one JSON object. Using a file keeps the test's own `print`
output from mixing with reports. Without the variable, the report goes to
stderr, so running the binary by hand still works.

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
   text, dots included.
3. Start up to `-j` processes at once (default: the number of CPUs), each
   `<binary> --run <id>` with its own report file and captured output.
4. Classify each process when it ends, using the outcomes above.
5. Print the summary and exit.

- **Timeout:** 60 seconds per test by default, `--timeout <seconds>` for the
  whole run.
- **Output:** a passing test's output is hidden unless `--show-output` is
  given; a failing or crashed test always shows it.
- **Order:** results print as tests finish; the summary is sorted by ID.

| Exit code | Meaning |
| --- | --- |
| 0 | Every selected test passed. |
| 1 | At least one test failed, crashed or timed out. |
| 2 | The build failed, or `-k` matched nothing, so a mistyped pattern can't pass silently. |

#### JSON output

`kestrel test --json` prints one JSON object per line. Every line carries
`"v": 1`, and new fields can be added without changing it.

```json
{"v":1,"event":"run","tests":42,"compiler":"0.21.0","backend":"cranelift"}
{"v":1,"event":"result","id":"cart.adds an item","outcome":"passed","ms":3}
{"v":1,"event":"result","id":"cart.totals lines","outcome":"failed","ms":4,"file":"Sources/Cart.ks","line":42,"col":5,"expr":"total(lines) == 7","left":"6","right":"7","message":null,"stdout":"","stderr":""}
{"v":1,"event":"done","passed":40,"failed":1,"crashed":1,"timed_out":0}
```

- `outcome` is `passed`, `failed`, `crashed` or `timed_out`. A crash adds
  `signal` or `exit_code`.
- `--list --json` prints `{"v":1,"event":"test","id":…,"file":…,"line":…}`
  for each test.
- A `failed` result carries exactly the fields of the `assert` report, so the
  binary and the runner share one schema.

#### `flock test`

`flock test` runs `kestrel test` over the package's sources and `tests/*.ks`
with `[dev-dependencies]` available, passing `[filter]` as `-k`. Existing
test programs with an `@main` keep working until they are converted.

### Errors

| Condition | Message |
| --- | --- |
| `test` not at module level | `test` blocks must be at module level |
| Duplicate name in a module | a test named '{name}' already exists in module '{module}' |
| Empty name | a test name cannot be empty |
| Name ends in `]` | a test name cannot end in ']' (reserved for test cases) |
| A list after the name | test parameters are not supported yet (planned: traits, fixtures and cases) |

## Implementation notes

Each `test` block is its own declaration, so editing one test recompiles
only that test. Test bodies are lowered to code only in test builds.

## Compatibility

Nothing that compiles today changes meaning, since `test` is contextual.
Five choices are fixed now so later features add to tests without changing
them:

1. **The parenthesised list after the name is reserved.**
   `test "x" (Timeout(5), dir = TempDir()) { }` is an error in 0.21 that says
   it is planned.
2. **Case IDs extend test IDs with brackets**, as in `cart.parses[empty]`. No
   test name ends in `]`, so the two can't collide.
3. **A process only ever runs one ID.** Cases add rows to the table, and
   fixtures run inside `--run`, so the runner keeps its shape.
4. **The JSON schema only grows** under `v: 1`, with new outcomes such as
   `skipped` and fields such as `seed`.
5. **The report channel is the only way a test reports.** Later features
   write more records to the same file.

## Alternatives considered

- **Keep tests as programs with `@main`, as `flock test` does today.** No
  compiler work, but every package keeps its own reporting, one crash hides
  every later check, and nothing can run or filter a single check.
- **`@test func name()` instead of a block.** Reuses attributes, but names
  can't be sentences, and attributes would need to take arbitrary values
  before traits could attach.
- **Run every test in one process.** Faster to start, but one crash or hang
  ends the run, global state leaks between tests, and a test can't be timed
  out.
- **Report failures on stdout with a marker line.** Simpler, but a test's own
  output can forge or break the marker.

## Prior art

| Tool | What we take | What we avoid |
| --- | --- | --- |
| [Zig](https://ziglang.org/documentation/master/#Zig-Test) | `test "name" { }` beside the code, left out of normal builds | Skipping tests in files nothing imports |
| Rust `cargo test` and nextest | Tests beside the code; nextest's process per test | Two runners that behave differently |
| Go `testing` | Built into the toolchain, one command | — |
| Swift Testing | Traits as values, planned for later | Relying on macros |

## Open questions

- **May a test body use `try`?** Either 0.21 bodies return only `()`, or
  `test "x" -> () throws ParseError { … }` fails the test on an error and
  prints it. The second is cheap and fits Kestrel's error style, but adds
  syntax that traits and fixtures must fit around.
- **Where do tests usually live?** In the same file as the code, in
  `tests/*.ks`, or both? `flock` already has a `tests/` convention.
- **Is 60 seconds the right default timeout?**

## Future directions

In rough order, each without changing tests written against this proposal:

1. **Traits** in the reserved list, such as `Timeout(5)`, tags and skip.
2. **Fixtures** that supply a value and clean up, such as `dir = TempDir()`.
   Once `given` exists, a fixture like `clock = FixedClock(0)` provides the
   clock to the code under test.
3. **Cases**, such as `src in Files("tests/programs")`, with one test ID per
   case.
4. **Property tests** with seeded generated inputs, replay and shrinking.
5. **Fuzz builds** on the LLVM backend.
6. **Snapshots**, doctests from `///` examples, and skipping unchanged tests.
