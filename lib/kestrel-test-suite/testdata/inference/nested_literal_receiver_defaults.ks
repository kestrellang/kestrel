// test: execution
// stdlib: true
// expect-exit: 0

// Each defaulted literal can expose the next: `b(0)(0)` needs the outer array
// settled, then the inner one, before `id` is looked up.
module Test

struct R { var id: Int64 }

@main
func main() -> Int64 {
    let b = [[R(id: 1)]];
    if b(0)(0).id != 1 { return 1 }
    let c = [[[R(id: 2)]]];
    let d = c(0)(0);
    if d(0).id != 2 { return 2 }
    0
}
