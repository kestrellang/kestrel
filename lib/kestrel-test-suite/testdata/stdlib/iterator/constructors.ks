// test: execution
// stdlib: true

module Test

import std.iter.(EmptyIterator, OnceIterator, RepeatIterator, RepeatNIterator)

@main
func main() -> lang.i64 {
    var empty = EmptyIterator[Int64]();
    if empty.next().isSome { return 1 }
    var single = OnceIterator(42);
    if single.next() != .Some(42) or single.next().isSome { return 2 }
    var repeated = RepeatIterator(7);
    if repeated.next() != .Some(7) or repeated.next() != .Some(7) { return 3 }
    var pair = RepeatNIterator(9, count: 2);
    if pair.next() != .Some(9) or pair.next() != .Some(9) { return 4 }
    if pair.next().isSome { return 5 }
    var zero = RepeatNIterator(3, count: 0);
    if zero.next().isSome { return 6 }
    0
}
