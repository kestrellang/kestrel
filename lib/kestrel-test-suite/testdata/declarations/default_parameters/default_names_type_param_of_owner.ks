// test: execution
// stdlib: true
// expect-exit: 0

// A default argument may name the type params of the struct or extension it is
// declared in, or a protocol's `Self` and associated types. Each stands for the
// call's type.

module Test

protocol Stamp {
    static func fresh() -> Self
}

struct Tick: Stamp {
    var n: Int64

    static func fresh() -> Tick { Tick(n: 7) }
}

struct Holder[T] where T: Stamp {
    var item: T

    init(item item: T = T.fresh()) { self.item = item; }
    init(checked ok: Bool, item item: T = T.fresh())? {
        if not ok { return null; }
        self.item = item;
    }

    func method(item: T = T.fresh()) -> T { item }
    static func make(item: T = T.fresh()) -> T { item }
}

extend Holder[T] where T: Stamp {
    func pair[U](first: U, rest: (U?, T) = (null, T.fresh())) -> T { rest.1 }
}

protocol Sealer {
    type Mark: Stamp

    init()
    func use(mark: Mark) -> Mark
}

extend Sealer {
    init(from n: Int64, mark mark: Mark = Mark.fresh()) { self = Self(); }
    func seal(mark: Mark = Mark.fresh()) -> Mark { self.use(mark) }
    // The default calls a function that has a default of its own.
    static func sealed(by sealer: Self = Self(), mark mark: Mark = Self().seal()) -> Mark { sealer.use(mark) }
}

struct Wax: Sealer {
    type Mark = Tick

    init() {}
    func use(mark: Tick) -> Tick { Tick(n: mark.n + 1) }
}

func generic[S](sealer: S) -> S.Mark where S: Sealer { sealer.seal() }

@main
func main() -> Int64 {
    let holder = Holder[Tick]();
    if holder.item.n != 7 { return 1; }
    if holder.method().n != 7 { return 2; }
    if Holder[Tick].make().n != 7 { return 3; }
    if holder.pair("x").n != 7 { return 4; }
    guard let some checked = Holder[Tick](checked: true) else { return 5; }
    if checked.item.n != 7 { return 6; }
    if Wax().seal().n != 8 { return 7; }
    if Wax.sealed().n != 9 { return 8; }
    if generic(Wax()).n != 8 { return 9; }
    if Wax(from: 1).seal().n != 8 { return 10; }
    0
}
