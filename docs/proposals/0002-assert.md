# 0002: Assert

- **Status:** Draft
- **Target release:** 0.21
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Used by:** [0001: Basic Tests](0001-basic-tests.md)

## Summary

Kestrel gets an `assert` statement that checks a condition and, when it is
false, reports where it failed, the source of the expression, and the values
on both sides of a comparison. It works in any function. In a test it ends
the test with a report the runner can read; anywhere else it prints the
report and stops the program.

## Motivation

Today a check is an `if` and a `fatalError` or a `print`, and the message is
whatever the author remembered to write:

```kestrel
if total(lines) != 7 {
    fatalError("wrong total");
}
```

When it fails you learn that the total was wrong, but not what it was. A
library `assert` function can't do better: it only receives a `Bool`, so it
can't know what was compared or show either side. Showing the values needs
the compiler.

## Design

### For users

```kestrel
assert cart.count == 1;
assert result.isErr(), "negative quantities must not parse";
```

```text
Sources/Cart.ks:42:5
assert total(lines) == 7
  left:  6
  right: 7
```

### Detailed rules

- **Form:** `assert <Bool expression>`, with an optional `, <String>`
  message. A non-`Bool` operand is a type error.
- **Values:** when the top-level operator is `==`, `!=`, `<`, `<=`, `>` or
  `>=`, both sides are shown. Each side is evaluated once, before the
  comparison, so side effects happen exactly as written.
- **Formatting:** a value whose type conforms to `Formattable` prints through
  it. Any other value prints as its type name, such as `<Cart value>`,
  instead of failing to compile.
- **Location:** the file, line, column and the expression's source text are
  fixed at compile time.
- **Keyword:** `assert` is a keyword only at the start of a statement, so it
  stays usable as a name everywhere else.

#### What a failure does

Kestrel has no unwinding, so a failed `assert` stops the process and nothing
runs after it.

| Where | On failure |
| --- | --- |
| In a test (`kestrel test`) | Writes the report as one JSON object to the test's report channel (see [0001](0001-basic-tests.md#the-test-binary)), then stops. The runner marks the test failed. |
| Anywhere else | Prints the report to stderr, then stops, like `fatalError`. |

The JSON report has the fields `file`, `line`, `col`, `expr`, `left`,
`right` and `message`. `left` and `right` are `null` when the expression
isn't a comparison, and `message` is `null` when none was given.

### Errors

| Condition | Message |
| --- | --- |
| Non-`Bool` operand | `assert` needs a Bool, found '{type}' |
| Non-`String` message | an `assert` message must be a String, found '{type}' |

## Implementation notes

The compiler lowers `assert` itself: it binds each side of a comparison once,
compares them, and branches to a failure path that carries the location,
source text and formatted values.

## Compatibility

Nothing that compiles today changes meaning, since `assert` is contextual.
The report's JSON fields only grow, so later features can add to them.

## Alternatives considered

- **A library function.** No compiler work, but it can only report
  "assertion failed" and a line, because it never sees the values.
- **Separate `assertEqual(a, b)` functions.** Shows values without compiler
  support, but needs one function per operator and reads worse than the
  expression itself.
- **Keep going after a failure.** Shows more failures per run, but needs a
  way to return out of nested helpers without unwinding. Deferred until
  fixtures need cleanup anyway.

## Prior art

| Tool | What we take | What we avoid |
| --- | --- | --- |
| Swift Testing `#expect` | Showing the values in the expression | Relying on macros |
| pytest | A plain `assert` with rich failure output | Rewriting code at import time |
| Rust `assert_eq!` | Showing both sides | A separate form per operator |
| Zig `expect` | — | A failure that doesn't say what the values were |

## Open questions

- **Should `assert` stay on in optimized (`-O2`) builds?** This draft keeps
  it on everywhere. That's safer, but it costs time in release code. A
  `debugAssert` that compiles away could cover the other case.
- **Should more than the top-level comparison be shown?** For example, both
  `a` and `b` in `assert a.count == b.count`. This draft shows only the two
  sides of the comparison.

## Future directions

- **Non-fatal checks** that record a failure and let the test keep going,
  once fixtures need cleanup anyway.
- **Showing every subexpression**, as Swift Testing does.
