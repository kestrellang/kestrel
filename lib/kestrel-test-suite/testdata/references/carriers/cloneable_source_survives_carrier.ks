// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// A Cloneable source passed by value while a struct holds a reference to it
// is cloned, and the original must stay alive for the struct. The copy
// lifetime pass used to turn that last-looking read into a move, which freed
// the storage the struct still pointed at (a segfault).
module Test

import std.numeric.Int64
import std.text.String
import std.collections.Array

struct Holder[T] { let r: &T; func value() -> &T { self.r } }
struct Two { let a: &Array[Int64]; let b: &Array[Int64]; func sum() -> Int64 { self.a(0) + self.b(0) } }
func sink[T](consuming x: T) { }

@main
func main() -> Int64 {
    let s = "hello world, this is a heap string";
    let rs = &s;
    let h = Holder(r: rs);
    sink(s);
    if h.value().isEmpty { return 1; }

    let xs = [1, 2, 3];
    let ys = [10, 20, 30];
    let ra = &xs;
    let rb = &ys;
    let t = Two(a: ra, b: rb);
    sink(ys);
    if t.sum() != 11 { return 2; }
    0
}
