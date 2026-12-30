# 0004: Test Traits and Cases

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

Fill the parenthesised list that 0001 reserves after a test's name. Traits
change how a test runs, such as a time limit, tags or a skip. Cases run the
same body once for each value in a list, with one test ID per case.

## Motivation

Every non-trivial suite needs a slow test with a longer timeout, a test that
only runs on one platform, and a table of inputs checked the same way.
Without traits these become runner flags and naming conventions; without
cases they become loops that stop at the first failure.

## Sketch

```kestrel
test "parses large files" (Timeout(30), Tag("slow")) { … }

test "skips on wasm" (Skip(if: Platform.isWasm)) { … }

test "parses" (src in ["", "a", "a,b"]) {
    assert parse(src).isOk();
}
```

- A trait is an ordinary value whose type conforms to a `TestTrait`
  protocol, so libraries can define their own.
- Cases get IDs with brackets: `csv.parses[0]`, or `csv.parses[empty]` when
  the case type gives a name. 0001 already keeps `]` out of test names.
- `-k` and tags filter on the runner side; a skipped test reports
  `skipped` in JSON.

## Open questions

- Are traits evaluated at compile time, at listing time, or when the test
  runs?
- How does a case type provide a readable name for its ID?
