// test: execution
// stdlib: true
// expect-stdout: true\nhi\n3\n
//
// A case may share its name with its payload's type: in `case Bool(Bool)`
// the payload names the type, not the case. It used to be E139 "'Bool' is a
// EnumCase, not a type".
module Test

enum Json {
    case Null
    case Bool(Bool)
    case String(String)
    case Int64(Int64)
}

func show(j: Json) -> String {
    match j { .Null => "null", .Bool(b) => "\(b)", .String(s) => s, .Int64(n) => "\(n)" }
}

@main
func main() -> Int64 {
    println(show(.Bool(true)));
    println(show(.String("hi")));
    println(show(.Int64(3)));
    0
}
