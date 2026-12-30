# 0010: Expected Traps

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

Let a test say that its code is supposed to stop the program, such as by
`fatalError`, an out-of-range index or a failed precondition, and pass only
if it does.

## Motivation

Checking that bad input is rejected loudly is as important as checking that
good input works. Because each test runs in its own process, a trap ends only
that test, so the runner can safely expect one.

## Sketch

```kestrel
test "rejects an empty name" (ExpectTrap(message: "name must not be empty")) {
    let user = User(name: "");
}
```

- The test passes if the process traps, and fails if the body returns.
- An optional message must match the trap's message.

## Open questions

- Is this a trait (0004) or its own syntax?
- How is the trap message passed to the runner?
