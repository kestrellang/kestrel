// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: [zebra: 9, apple: 2, mango: 3]\n[zebra: 9, mango: 3, kiwi: 4]\nzebra=9 mango=3 kiwi=4 \n[b: 3, a: 2]\n[:]\n

// OrderedDictionary iterates and formats in insertion order. Re-inserting
// an existing key replaces its value without moving it; removing a key
// closes the gap; a new key always goes at the end.
module Test

@main
func main() -> Int64 {
    var d: OrderedDictionary[String, Int64] = ["zebra": 1, "apple": 2];
    d.insert("mango", 3);
    d.insert("zebra", 9);
    println("\(d)");

    d.remove("apple");
    d("kiwi") = .Some(4);
    println("\(d)");

    for (k, v) in d { print("\(k)=\(v) "); }
    println("");

    // A repeated key keeps its first position and takes the last value.
    let e = OrderedDictionary(from: [("b", 1), ("a", 2), ("b", 3)]);
    println("\(e)");

    d.clear();
    println("\(d)");
    0
}
