# 0011: Compile-fail Tests

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

Tests that check a piece of code does *not* compile, and that the error is
the expected one. Library authors use them to prove an API rejects misuse.

## Motivation

Type-level guarantees are part of a library's design, but nothing checks that
they hold. Zig is a common example of a test system with no way to do this.
The compiler's own test suite already annotates expected errors with
`// ERROR:` comments, so the idea exists; this brings it to users.

## Sketch

```kestrel
test "can't mutate a frozen list" (CompileFails) {
    let list = FrozenList([1, 2]);
    list.append(3);   // ERROR: cannot mutate a 'let' value
}
```

- The body is type-checked on its own and must produce the annotated errors.
- The test passes without running anything.

## Open questions

- Are the expected errors matched by message, by error code, or both?
- How does this interact with `kestrel build`, which would otherwise report
  the errors?
