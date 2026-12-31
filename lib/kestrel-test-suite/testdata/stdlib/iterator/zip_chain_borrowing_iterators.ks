// test: execution
// stdlib: true

// `zip` and `chain` take an iterator that borrows as their argument, not only
// as their receiver.
module Test

@main
func main() -> lang.i64 {
    let v = [1, 2, 3];
    let pairs = v.iter().zip(v.reversed.iter()).collect();
    if pairs != [(1, 3), (2, 2), (3, 1)] { return 1 }
    if v.iter().chain(v.reversed.iter()).collect() != [1, 2, 3, 3, 2, 1] { return 2 }
    if "ab".chars.iter().zip("cde".chars.iter()).count() != 2 { return 3 }
    var same = 0;
    for (a, b) in v.refs().zip(v.refs()) { if a == b { same += 1; } }
    if same != 3 { return 4 }
    0
}
