# 0005: Fixtures and Non-fatal Checks

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md), [0004](0004-test-traits-and-cases.md), `given`

## Summary

Fixtures give a test a value it needs, such as a temporary folder or a fake
clock, and clean it up afterward. Non-fatal checks (`expect`) record a
failure and let the test keep going. Harnesses wrap every test in a module
with the same fixtures and traits.

## Motivation

Tests that touch files, time or the network need setup and teardown. Today
a failed `assert` stops the process, so nothing runs after it, which is
fine without fixtures but leaks a temporary folder with them. Both pieces
have to land together.

## Sketch

```kestrel
test "writes the cache" (dir = TempDir(), clock = FixedClock(0)) {
    let cache = Cache(at: dir.path);
    cache.store("k", "v");
    expect cache.load("k") == "v";
    expect clock.now() == 0;
}
```

- A fixture is a value whose type conforms to a `TestFixture` protocol with a
  setup step and a cleanup step.
- When `given` exists, a fixture such as `FixedClock` is provided as
  `given Clock` to the code under test, so code reads the clock and file
  system through `given` and tests swap them out.
- `expect` reports like `assert` but doesn't stop the test. The test fails at
  the end if any `expect` failed, and fixtures always clean up.
- A harness is a module-level declaration that adds fixtures and traits to
  every test in the module.

## Open questions

- How does cleanup run after a failed `assert`, given there is no unwinding?
  Options include running cleanup in the runner, or making `assert` in a
  test return through the test body.
- Can fixtures depend on other fixtures?
