// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: counts: 101 102 99 40\n

// Collections of a zero-sized element type never ask their allocator for
// memory: every buffer of them has size 0, so Array, Deque and ArrayBuilder
// use an aligned dangling pointer instead (Rust's `RawVec` rule). The
// allocator here panics on any 0-byte request.
module Test

struct StrictAllocator: Allocator {
    var inner: SystemAllocator

    init() { self.inner = SystemAllocator(); }

    mutating func allocate(layout: Layout) -> RawPointer? {
        if layout.size == 0 { fatalError("allocator asked for 0 bytes"); }
        self.inner.allocate(layout)
    }

    unsafe mutating func deallocate(ptr: RawPointer, layout: Layout) {
        if layout.size == 0 { fatalError("allocator asked to free 0 bytes"); }
        unsafe self.inner.deallocate(ptr, layout)
    }

    unsafe mutating func reallocate(ptr: RawPointer, oldLayout: Layout, newLayout: Layout) -> RawPointer? {
        if oldLayout.size == 0 or newLayout.size == 0 { fatalError("allocator asked to resize 0 bytes"); }
        unsafe self.inner.reallocate(ptr, oldLayout, newLayout)
    }
}

struct Marker: Cloneable {
    init() {}
    func clone() -> Marker { Marker() }
}

@main
func main() -> Int64 {
    var markers = Array[Marker, StrictAllocator](allocator: StrictAllocator());
    for i in 0..<100 { markers.append(Marker()); }
    markers.insert(Marker(), at: 50);
    if markers.count != 101 { return 1; }

    // Copy-on-write fork, then shrink: both go through the buffer paths.
    var copy = markers;
    copy.append(Marker());
    if markers.count != 101 or copy.count != 102 { return 2; }
    copy.shrinkToFit();
    if copy.count != 102 { return 3; }

    var deque = Deque[Marker, StrictAllocator](allocator: StrictAllocator());
    for i in 0..<50 { deque.append(Marker()); deque.prepend(Marker()); }
    if deque.count != 100 { return 4; }
    if deque.popFirst().isNone { return 5; }

    var builder = ArrayBuilder[Marker, StrictAllocator](allocator: StrictAllocator());
    for i in 0..<40 { builder.append(Marker()); }
    let built = builder.build();
    if built.count != 40 { return 7; }

    // Non-zero-sized elements still allocate normally through the same paths.
    var numbers = Array[Int64, StrictAllocator](allocator: StrictAllocator());
    for i in 0..<100 { numbers.append(i); }
    if numbers(99) != 99 { return 6; }

    println("counts: \(markers.count) \(copy.count) \(deque.count) \(built.count)");
    0
}
