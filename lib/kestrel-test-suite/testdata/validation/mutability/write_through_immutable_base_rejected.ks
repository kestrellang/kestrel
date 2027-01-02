// test: diagnostics
// stdlib: true
//
// A write into the result of a field's subscript, or into a module-level
// `let`, needs a mutable base like any other field write. Both used to pass
// and change the value behind the `let`, even the caller's.
module Test

struct In {
    var x: Int64
    var t: (Int64, Int64)
    mutating func bump() { self.x += 1 }
}

struct Grid {
    var cell: In
    subscript(i: Int64) -> In {
        get { self.cell }
        set { self.cell = newValue }
    }
    subscript(readOnly i: Int64) -> In { get { self.cell } }
}

struct S {
    var arr: [In]
    var rows: [[In]]
    var grid: Grid
    let fixed: [In]

    func write() {
        self.arr(0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'
    }
}

func make() -> In { In(x: 1, t: (1, 2)) }

let global: In = make();

func byValue(s: S) {
    s.arr(0).x = 99; // ERROR(E201): cannot assign to immutable field 'x'
}

func byRef(s: &S) {
    s.arr(0).x = 55; // ERROR(E201): cannot assign to immutable field 'x'
}

func run() {
    let s = S(arr: [make()], rows: [[make()]], grid: Grid(cell: make()), fixed: [make()]);
    s.arr(0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'
    s.arr(0).t.0 = 5; // ERROR(E201): cannot assign to immutable tuple element '0'
    s.rows(0)(0) = make(); // ERROR(E201): cannot assign to subscript on immutable binding
    s.rows(0)(0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'
    s.grid(0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'

    var v = s;
    v.fixed(0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'
    v.grid(readOnly: 0).x = 5; // ERROR(E201): cannot assign to immutable field 'x'

    global.x = 5; // ERROR(E201): cannot assign to immutable field 'x'
    global.bump(); // ERROR(E204): cannot pass immutable field 'global' to 'mutating' parameter
}
