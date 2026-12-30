# 0008: Snapshot Tests and Doctests

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

Snapshot tests compare a value's printed form against a file saved next to
the test, with a flag to update the file. Doctests run the examples in `///`
comments as tests, so documentation can't go stale.

## Motivation

Compiler output, formatted text and large structures are tedious to write as
`assert` comparisons. And examples in documentation are only useful while
they still compile and run.

## Sketch

```kestrel
test "formats a report" {
    snapshot render(report);          // compares with __snapshots__/…
}
```

````kestrel
/// Returns the larger of two values.
///
/// ```kestrel
/// assert max(2, 5) == 5;
/// ```
func max(a: Int, b: Int) -> Int { … }
````

- `kestrel test --update-snapshots` rewrites the saved files; a normal run
  fails on any difference and shows a diff.
- Each fenced `kestrel` example in a `///` comment becomes a test with an ID
  such as `math.max[doc 1]`.

## Open questions

- Where do snapshot files live, and how are they named?
- Should doctests opt in or opt out?
