// test: execution
// stdlib: true
// backends: cranelift, llvm

// A function value whose parameter is a reference to an unsized type gets both
// words of it. The call used to pass no argument at all and segfault.
module Test

func viaSlice(xs: &Slice[Int64], f: (&Slice[Int64]) -> Int64) -> Int64 { f(xs) }
func viaText(xs: &StringSlice, f: (Int64, &StringSlice, Int64) -> Int64) -> Int64 { f(1, xs, 2) }
func viaBoxed(xs: &Slice[Int64], f: any (&Slice[Int64]) -> Int64) -> Int64 { f(xs) }
func total(xs: &Slice[Int64]) -> Int64 { xs.iter().sum() }

@main
func main() -> lang.i64 {
    let a = [1, 2, 3];
    if viaSlice(a, { it.count }) != 3 { return 1 }
    if viaSlice(a, { it(0) + it(2) }) != 4 { return 2 }
    if viaSlice(a, total) != 6 { return 3 }
    let base = 100;
    if viaSlice(a, { base + it.count }) != 103 { return 4 }
    if viaText("hello", { (x, s, y) in x * 100 + s.bytes.count * 10 + y }) != 152 { return 5 }
    let boxed: any (&Slice[Int64]) -> Int64 = { it.count + base };
    if viaBoxed(a, boxed) != 103 { return 6 }
    0
}
