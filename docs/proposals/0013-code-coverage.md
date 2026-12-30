# 0013: Code Coverage

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

`kestrel test --coverage` reports which lines and branches the tests ran, in a
standard format that editors and CI services can display.

## Motivation

Coverage shows which code no test touches. It's most useful for finding gaps
in error handling, and expected by most CI setups.

## Sketch

- Coverage builds use the LLVM backend's coverage instrumentation.
- Results are written as `lcov`, which most tools read, plus a short summary
  per file.
- Test blocks and generated code are excluded from the totals.

## Open questions

- Is coverage supported on the Cranelift backend, or LLVM only?
- Branch coverage, line coverage, or both?
