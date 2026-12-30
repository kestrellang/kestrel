# 0007: Property Tests and Fuzzing

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0004](0004-test-traits-and-cases.md), [0006](0006-value-generators.md)

## Summary

Property tests run a test body many times with generated inputs, and when one
fails, shrink it to a small failing input that can be replayed. Fuzz builds
run the same tests under a coverage-guided fuzzer for as long as you like.

## Motivation

Hand-picked examples miss edge cases. Parsers, serializers and anything
reading untrusted input benefit from inputs no one thought to write, and
when a bug is found, a small reproducible input matters more than a large
random one.

## Sketch

```kestrel
test "round-trips" (value in Config.samples(count: 500)) {
    assert Config.parse(value.format()) == value;
}
```

- Each run records its `Source` choices. On failure the runner shrinks by
  editing the recorded choices, which works for any type without a custom
  shrinker.
- The failing run prints a seed and a replay token; `kestrel test --replay
  <token>` reruns exactly that input.
- `kestrel test --fuzz <id>` builds with the LLVM backend and
  SanitizerCoverage, and feeds fuzzer bytes to the `Source`.

## Open questions

- Is there a default number of runs, and can it be set per test?
- Where are found failures saved so they become regular test cases?
