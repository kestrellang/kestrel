# 0006: Value Generators

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** None

## Summary

A protocol for producing values from a source of choices, with generators for
the standard library's types and derived generators for user types. Property
tests, fuzzing and test cases all build on it, and it is useful on its own
for seeded random data.

## Motivation

Property tests and fuzzing both need to turn "some bytes" into a valid value
of a type. If each builds its own way, every type needs two
implementations. A shared generator protocol, driven by a recorded `Source`,
also makes shrinking and replay work the same everywhere.

## Sketch

```kestrel
protocol Arbitrary {
    static func generate(mutating from source: Source) -> Self;
}

struct Point: Arbitrary { var x: Int; var y: Int }   // derived

let p = Point.generate(from: Source(seed: 42));
```

- `Source` hands out choices (integers in a range, booleans, lengths) and
  records every choice it made. Replaying the record gives the same value.
- Generators exist for numbers, `String`, `Optional`, `Array`, `Dictionary`
  and tuples, plus combinators such as `oneOf`, `map` and `filter`.
- Structs and enums can derive `Arbitrary`, like other derived protocols.

## Open questions

- The name: `Arbitrary` is familiar from Haskell and Rust's `proptest`, but
  "Generators" is already the name of the `generator`/`yield` proposal.
- How much of this belongs in the standard library rather than a test
  package?
