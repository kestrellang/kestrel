// test: execution
// stdlib: true
// backends: cranelift, llvm

// Locals bound inside the operand of `&` belong to the closure around it.
// They used to be taken for captures, which crashed the compiler.
module Test

@main
func main() -> lang.i64 {
    let xs = [10, 20, 30];
    let byMatch = { (i: Int64) in let r = &xs(match i { n if n > 1 => 1, m => m - 1 }); r + i };
    if byMatch(1) != 11 { return 1 }
    if byMatch(5) != 25 { return 2 }
    let byClosure = { (i: Int64) in let r = &xs({ (k: Int64) in let j = k + 1; j }(i)); r + i };
    if byClosure(1) != 31 { return 3 }
    0
}
