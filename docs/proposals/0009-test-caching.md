# 0009: Test Caching

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md), [0003](0003-test-runner-protocol.md)

## Summary

Skip tests whose code and inputs haven't changed since they last passed, using
the compiler's existing dependency tracking to work out what each test
depends on.

## Motivation

Large suites spend most of their time re-running tests that can't have
changed. The compiler already tracks which declarations depend on which for
incremental compilation, so it can say which tests a change affects.

## Sketch

- Each test gets a content hash covering its body and everything it reaches.
- `kestrel test` records passing hashes and skips matching tests, reporting
  them as `cached` in JSON.
- `--no-cache` runs everything.

## Open questions

- How are tests that read files or the environment kept honest? Possibly
  only fixtures declared through 0005 count as inputs.
- Where does the cache live, and is it shared in CI?
