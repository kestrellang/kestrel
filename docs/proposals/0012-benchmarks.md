# 0012: Benchmarks

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md), [0003](0003-test-runner-protocol.md)

## Summary

`bench` blocks beside the code, run by `kestrel bench`, with repeated timing,
basic statistics and comparison against a saved baseline.

## Motivation

Performance work needs repeatable numbers. Without built-in benchmarks,
everyone writes their own timing loop, and few of them warm up, repeat or
report variance.

## Sketch

```kestrel
bench "sorts 10k ints" {
    var xs = shuffledInts(count: 10_000);
    xs.sort();
}
```

- Benchmarks reuse the test binary and runner: listed, filtered and run one
  per process, with results in the same JSON format.
- `kestrel bench --save <name>` stores a baseline; `--compare <name>` reports
  the change.
- An optimizer barrier, `blackBox(value)`, stops the compiler from deleting
  the work being measured.

## Open questions

- Does `bench` share the `test` syntax, such as `test "x" (Bench) { }`, or
  get its own keyword?
- Which statistics are reported by default?
