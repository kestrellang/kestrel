// test: execution
// stdlib: true
// expect-stdout: 5 1 3 7 712 3\n

// A function value fills a `some (&T) -> R` slot, as a closure literal does:
// a named function, a `let` view typed `(T) -> R`, and one typed `(&T) -> R`
// all conform through std's borrowed-parameter `Callable` extensions. A
// `(T) -> R` value acts as `(&T) -> R` for that call only, so the same value
// still fills a by-value slot (`forEach`) elsewhere.
module Test

public var log: Int64 = 0;

func isBig(x: Int64) -> Bool { x > 4 }
func ascending(a: &Int64, b: &Int64) -> Bool { a < b }

@main
func main() -> lang.i64 {
    let arr = [1, 5, 3];
    let found = arr.iter().find(where: isBig) ?? 0;

    var sorted = [3, 1, 2];
    sorted.sort(by: ascending);

    let descending: (&Int64, &Int64) -> Bool = { (a, b) in a > b };
    var desc = [3, 1, 2];
    desc.sort(by: descending);

    let record: (Int64) -> () = { (x) in log = log * 10 + x };
    let seven: Int64? = .Some(7);
    let kept = seven.inspect(record);
    [1, 2].iter().forEach(record);

    let small: (Int64) -> Bool = { (x) in x < 4 };
    let smallCount = arr.iter().filter(where: { it < 4 }).count() + arr.iter().find(where: small).unwrap();
    print("\(found) \(sorted(0)) \(desc(0)) \(kept ?? 0) \(log) \(smallCount)\n");
    0
}
