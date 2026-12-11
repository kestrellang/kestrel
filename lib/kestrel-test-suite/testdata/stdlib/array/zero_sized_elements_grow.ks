// test: execution
// stdlib: true
// backends: cranelift,llvm

// An Array of a zero-sized element type must grow like any other. Its
// byte size stays 0 at every capacity, and SystemAllocator used to hand
// that straight to `realloc(p, 0)`, which frees `p` and returns null: the
// second growth died with "Array grow failed". Found through SortedSet,
// whose B-tree nodes hold an Array of zero-sized unit values.
module Test

struct Marker: Cloneable {
    init() {}
    func clone() -> Marker { Marker() }
}

@main
func main() -> Int64 {
    var markers = Array[Marker]();
    for i in 0..<100 { markers.append(Marker()); }
    if markers.count != 100 { return 1; }
    markers.insert(Marker(), at: 50);
    if markers.count != 101 { return 2; }

    var units = Array[()]();
    for i in 0..<100 { units.append(()); }
    if units.count != 100 { return 3; }
    0
}
