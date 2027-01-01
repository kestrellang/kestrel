// test: execution
// stdlib: true
// backends: cranelift, llvm
// expect-exit: 0
// expect-stdout: 10\n1 5\nab 7 cd\n9 left 3\n6 7\n21\n3 x 4\n12

// A destructured parameter's bindings are locals too. The parameters after it
// used to be looked up among them, which crashed the compiler.
module Main

struct Pair { var x: Int64; var y: Int64 }
struct Acc {
    var total: Int64;
    init((a, b): (Int64, Int64), scale: Int64) { self.total = (a + b) * scale; }
    mutating func add((a, b): (Int64, Int64), times: Int64) { self.total = self.total + (a + b) * times; }
}
struct Handle: not Copyable { var id: Int64 }

func both((a, b): (Int64, Int64), (c, d): (Int64, Int64)) -> Int64 { a + b + c + d }
func then((a, _): (Int64, Int64), n: Int64) -> String { "\(a) \(n)" }
func text((a, n): (String, Int64), (m, b): (Int64, String)) -> String { "\(a) \(n + m) \(b)" }
func write((a, name): (Int64, String), mutating out: Int64, k: Int64) -> String { out = a + k; name }
func take(consuming (a, b): (Handle, Int64), consuming h: Handle) -> String { "\(a.id + b) \(h.id)" }
func fields(Pair { x, y }: Pair, p: Pair) -> Int64 { x + y + p.x + p.y }
func labeled(from (a, b): (Int64, Int64), to s: String) -> String { "\(a) \(s) \(b)" }

@main
func main() {
    println(both((1, 2), (3, 4)));
    println(then((1, 2), 5));
    println(text(("ab", 3), (4, "cd")));
    var out = 0;
    let name = write((3, "left"), out, 6);
    println("\(out) \(name) 3");
    println(take((Handle(id: 4), 2), Handle(id: 7)));
    println(fields(Pair(x: 1, y: 2), Pair(x: 8, y: 10)));
    println(labeled(from: (3, 4), to: "x"));
    var acc = Acc((1, 1), 2);
    acc.add((1, 3), 2);
    println(acc.total);
}
