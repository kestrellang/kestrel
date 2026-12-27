// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// A default argument that names a type parameter, for a subscript on a
// field: the parameter stands for the field's type argument, or for the
// subscript's own.

module Test

protocol Stamp {
    static func fresh() -> Self
    func number() -> Int64
}

struct Wide: Stamp {
    var a: Int64
    var b: Int64
    var n: Int64
    static func fresh() -> Wide { Wide(a: 1, b: 2, n: 8) }
    func number() -> Int64 { self.n }
}

struct Bag[T] where T: Stamp {
    var base: Int64
    subscript(i: Int64, stamp: T = T.fresh()) -> Int64 { self.base + i + stamp.number() }
}

struct Loose {
    var base: Int64
    subscript[V](first: V, second: V = V.fresh()) -> Int64 where V: Stamp { self.base + first.number() * 10 + second.number() }
}

struct Holder {
    var bag: Bag[Wide]
    var loose: Loose
}

@main
func main() -> Int64 {
    let holder = Holder(bag: Bag[Wide](base: 100), loose: Loose(base: 1000));
    if holder.bag(1) != 109 { return 1; }
    if holder.loose(Wide(a: 0, b: 0, n: 3)) != 1038 { return 2; }
    0
}
