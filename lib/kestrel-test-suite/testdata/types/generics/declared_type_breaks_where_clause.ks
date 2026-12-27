// test: diagnostics
// stdlib: true

// A type written in a declaration must satisfy its own where clause, wherever
// it is written, not only once a value of it is built.
module Test

struct NC { var x: Int64 }
struct Sorted[T] where T: Comparable { var items: Array[T] }

struct Holder { var s: Sorted[NC] } // ERROR(E107)
struct Nested { var s: Array[Sorted[NC]] } // ERROR(E107)
struct Good { var s: Sorted[Int64] }
enum Choice {
    case One(Sorted[NC]) // ERROR(E107)
}
type Alias = Sorted[NC]; // ERROR(E107)

func take(s: Sorted[NC]) { } // ERROR(E107)
func generic[T](s: Sorted[T]) where T: Comparable { }
