// test: diagnostics
// stdlib: true

// Any use of the whole `self` reads every field, so all must be set first.
module Test

struct Pair {
    var a: Int64
    var b: Int64
    var sum: Int64 { get { self.a + self.b } set { self.a = newValue; } }
    subscript(i: Int64) -> Int64 { self.a }

    init(copies q: Int64) {
        let s = self; // ERROR(E008): cannot use 'self' before all fields are initialized
        self.a = q; self.b = q;
    }
    init(reads q: Int64) {
        self.b = q;
        self.a = self.sum; // ERROR(E008): cannot use 'self' before all fields are initialized
    }
    init(writes q: Int64) {
        self.b = q;
        self.sum = 4; // ERROR(E008): cannot use 'self' before all fields are initialized
        self.a = q;
    }
    init(indexes q: Int64) {
        self.b = q;
        self.a = self(0); // ERROR(E008): cannot use 'self' before all fields are initialized
    }
    init(passes q: Int64) {
        self.a = q;
        use(self); // ERROR(E008): cannot use 'self' before all fields are initialized
        self.b = q;
    }
    init(captures q: Int64) {
        let f = { self }; // ERROR(E008): cannot use 'self' before all fields are initialized
        self.a = q; self.b = q;
    }
    init(sometimes q: Int64) {
        self.a = q;
        if q == 1 { self.b = 2; }
        let t = self; // ERROR(E008): cannot use 'self' before all fields are initialized
        self.b = 3;
    }
    init(after q: Int64) {
        self.a = q; self.b = q;
        let t = self;
        use(self);
        self.sum = self.sum + self(0);
    }
}
func use(p: Pair) { }

// Calling what a filled field holds needs only that field.
struct Grid {
    var cells: Array[Int64]
    var n: Int64
    init(q: Int64) {
        self.cells = [q];
        self.cells(0) = q + 1;
        self.n = self.cells(0);
    }
}
