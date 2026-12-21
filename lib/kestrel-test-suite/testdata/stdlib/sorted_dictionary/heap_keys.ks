// test: execution
// stdlib: true

// String keys and values exercise the clone/drop paths as nodes split,
// rotate and merge; a double free or leak-then-reuse would corrupt them.
module Test

@main
func main() -> Int64 {
    var d = SortedDictionary[String, String]();
    for i in 0..<300 {
        let key = "key\(1000 + (i * 37) % 300)";
        d.insert(key, "value\(i)");
    }
    if d.count != 300 { return 1; }
    for i in 0..<300 {
        if i % 3 != 0 { d.remove("key\(1000 + i)"); }
    }
    if d.count != 100 { return 2; }
    var previous = "";
    for (k, v) in d {
        if previous != "" and k <= previous { return 3; }
        previous = k;
        if not v.starts(with: "value") { return 4; }
    }
    if d.first.unwrap().0 != "key1000" { return 5; }
    if d.last.unwrap().0 != "key1297" { return 6; }
    0
}
