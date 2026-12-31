// test: execution
// stdlib: true
// expect-stdout: neg zero one other\nun\nv5\nother\nsmall odd odd odd\n
//
// When a guard fails, the next arm's pattern must still be tested (#347).
// A binding arm with a guard was compiled as a leaf, and its failure branch
// sent the scrutinee to the next arm whatever that arm's pattern said.
module Test

enum E { case Un(Int64) case Nil }

func ints(x: Int64) -> String { match x { n if n < 0 => "neg", 0 => "zero", 1 => "one", _ => "other" } }
func payload(e: E) -> String { match e { .Un(x) if x > 5 => "big", .Un(1) => "one", .Un(_) => "un", .Nil => "nil" } }
func optional(x: Int64?) -> String { match x { .Some(v) if v > 10 => "big", .Some(1) or .Some(2) => "small", .Some(v) => "v\(v)", .None => "none" } }
func strings(s: String) -> String { match s { x if x.bytes.count > 3 => "long", "ab" => "ab", _ => "other" } }
func orArm(x: Int64) -> String { match x { 0 => "zero", n if n % 2 == 0 => "even", 1 or 3 => "small odd", _ => "odd" } }

@main
func main() -> Int64 {
    println("\(ints(-1)) \(ints(0)) \(ints(1)) \(ints(5))");
    println(payload(.Un(3)));
    println(optional(.Some(5)));
    println(strings("xy"));
    println("\(orArm(3)) \(orArm(7)) \(orArm(9))");
    0
}
