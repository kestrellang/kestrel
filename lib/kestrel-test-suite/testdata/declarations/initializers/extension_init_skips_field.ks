// test: diagnostics
// stdlib: true

// An initializer in an extension must set every field, like one in the struct.
module Test

struct Pair { var a: Int64 var b: Int64 }
extend Pair {
    init(only q: Int64) {
        self.a = q;
    } // ERROR(E005): initializer does not initialize all fields: 'b'
    init(early q: Int64) {
        self.a = q;
        if q == 0 {
            return; // ERROR(E009): cannot return before all fields are initialized
        }
        self.b = q;
    }
    init(reads q: Int64) {
        self.a = self.b; // ERROR(E007): cannot read field 'b' before it is initialized
        self.b = q;
    }
}

struct Box[T] { var t: T var n: Int64 }
extend Box[T] {
    init(of t: T) {
        self.t = t;
    } // ERROR(E005): initializer does not initialize all fields: 'n'
}
