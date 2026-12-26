// test: execution
// stdlib: true

// Copies of an OrderedDictionary are independent: mutating one leaves the
// other's entries and positions untouched.
module Test

@main
func main() -> Int64 {
    var a: OrderedDictionary[String, String] = ["x": "1", "y": "2"];
    var b = a;
    b.insert("z", "3");
    b.remove("x");
    if a.count != 2 { return 1; }
    if a.index(of: "y") != .Some(1) { return 2; }
    if a("x") != .Some("1") { return 3; }
    if b.index(of: "y") != .Some(0) { return 4; }
    if b.count != 2 { return 5; }
    0
}
