// test: execution
// stdlib: true
// expect-exit: 0

// An array or dictionary literal hands its elements to the conformer's
// literal bridge, which owns them. Building through `LiteralSlice` clones
// each element it reads, so the bridge must release the originals in the
// compiler's buffer afterwards, or every non-trivial element leaks.
// `live` counts constructed-minus-dropped `Tracked` values; it must return
// to zero once each collection is gone.
module Test

var live: Int64 = 0;

struct Tracked: Cloneable {
    var id: Int64
    init(id id: Int64) { self.id = id; live = live + 1; }
    func clone() -> Tracked { Tracked(id: self.id) }
    deinit { live = live - 1; }
}

extend Tracked: Hashable {
    func isEqual(to other: Tracked) -> Bool { self.id == other.id }
    func hash[H](mutating into hasher: H) where H: Hasher { self.id.hash(into: hasher) }
}

/// Keeps every element, through the default `ExpressibleByArrayLiteral` bridge.
struct Keep: ExpressibleByArrayLiteral {
    type Element = Tracked
    var items: Array[Tracked]
    init(arrayLiteral elements: LiteralSlice[Tracked]) {
        var a: Array[Tracked] = [];
        for e in elements { a.append(e); }
        self.items = a;
    }
}

/// Reads nothing: the bridge must still release the literal's elements.
struct Ignore: ExpressibleByArrayLiteral {
    type Element = Tracked
    var n: Int64
    init(arrayLiteral elements: LiteralSlice[Tracked]) { self.n = elements.count; }
}

func keep() -> Int64 {
    let k: Keep = [Tracked(id: 1), Tracked(id: 2), Tracked(id: 3)];
    k.items.count
}

func ignore() -> Int64 {
    let i: Ignore = [Tracked(id: 1), Tracked(id: 2)];
    i.n
}

func dictionary() -> Int64 {
    let d: Dictionary[Int64, Tracked] = [1: Tracked(id: 1), 2: Tracked(id: 2)];
    d.count
}

func hashSet() -> Int64 {
    let s: Set[Tracked] = [Tracked(id: 1), Tracked(id: 2), Tracked(id: 1)];
    s.count
}

func array() -> Int64 {
    let a: Array[Tracked] = [Tracked(id: 1), Tracked(id: 2)];
    a.count
}

@main
func main() -> Int64 {
    if keep() != 3 { return 1 }
    if live != 0 { return 10 + live }
    if ignore() != 2 { return 2 }
    if live != 0 { return 20 + live }
    if dictionary() != 2 { return 3 }
    if live != 0 { return 30 + live }
    if hashSet() != 2 { return 4 }
    if live != 0 { return 40 + live }
    if array() != 2 { return 5 }
    if live != 0 { return 50 + live }
    0
}
