// test: diagnostics
// stdlib: true

// With no fields to set one by one, an initializer must assign `self`.
module Test

enum Light {
    case Red case Green
    init(maybe q: Int64) {
        if q == 1 { self = .Red; }
    } // ERROR(E005): initializer does not give 'self' a value
    init(uses q: Int64) {
        self.show(); // ERROR(E008): cannot use 'self' before it has a value
        self = .Red;
    }
    init(leaves q: Int64) {
        if q == 1 { return; } // ERROR(E009): cannot return before 'self' has a value
        self = .Green;
    }
    init(fine q: Int64) {
        self = match q { 1 => .Red, _ => .Green };
        self.show();
    }
    init(fails q: Int64)? {
        if q == 1 { return null; }
        self = .Red;
    }
    func show() { }
}
extend Light {
    init(q: Int64) {
    } // ERROR(E005): initializer does not give 'self' a value
}
protocol Made { init(size: Int64) }
extend Made {
    init(twice n: Int64) {
    } // ERROR(E005): initializer does not give 'self' a value
}
