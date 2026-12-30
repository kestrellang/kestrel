// test: execution
// stdlib: true
// expect-exit: 0

// A borrowed Cloneable parameter written as an array literal element must be
// cloned into the array: the caller still owns the original. Today the
// literal takes it bitwise, so the array and the caller both drop it (a
// double free; found writing the GIF encoder, where `encodeGif([image])`
// on a borrowed `RawImage` corrupted the heap). Binding it to a local first
// (`let c = b; [c]`) clones correctly.
module Test

import std.numeric.(Int64)

var clones: Int64 = 0;
var drops: Int64 = 0;

struct R: Cloneable {
    var id: Int64;
    func clone() -> R { clones = clones + 1; R(id: self.id) }
    deinit { drops = drops + 1; }
}

func count(xs: Array[R]) -> Int64 { xs.count }

func wrap(r: R) -> Int64 { count([r]) }

func run() -> Int64 {
    let r = R(id: 1);
    let n = wrap(r) + wrap(r);
    if n != 2 { return 1; }
    if clones != 2 { return 2; }
    if drops != 2 { return 3; }
    0
}

@main
func main() -> Int64 {
    let result = run();
    if result != 0 { return result; }
    // The original drops once at the end of `run`.
    if drops != 3 { return 4; }
    0
}
