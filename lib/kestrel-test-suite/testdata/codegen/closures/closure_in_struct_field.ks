// test: execution
// stdlib: true

module Test

struct Handler {
    let action: any (std.numeric.Int64) -> std.numeric.Int64
}

@main
func main() -> lang.i64 {
    let h = Handler(action: { (x) in x * 2 });
    if (h.action)(21) != 42 { return 1 }
    0
}
