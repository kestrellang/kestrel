// test: execution
// stdlib: true
// expect-exit: 0

// A `some` parameter makes a method generic; its where clause may still
// bound the enclosing type's parameter (no E437 for `T`).
module Test

import std.numeric.Int64

struct Bag[T] where T: not Copyable { var a: T  var b: T }

extend Bag[T] where T: not Copyable {
    func countWhere(where predicate: some (T) -> Bool) -> Int64 where T: Copyable {
        var n = 0;
        if predicate(self.a) { n += 1 }
        if predicate(self.b) { n += 1 }
        n
    }
}

@main
func main() -> lang.i64 {
    let b = Bag(a: 1, b: 4);
    if b.countWhere(where: { it > 2 }) != 1 { return 1; }
    0
}
