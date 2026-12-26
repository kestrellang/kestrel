// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, "The eight forms": a
// `some consuming` closure is unboxed and called once, so its body may move
// a non-Copyable capture out. Each token is dropped exactly once.
module Test

import std.numeric.Int64

var drops: Int64 = 0

struct Token: not Copyable {
    let id: Int64
    deinit { drops = drops + 1; }
}

func run(consuming f: some consuming () -> Token) -> Int64 {
    let t = f();
    t.id
}
func makeTaker(consuming t: Token) -> some consuming () -> Token { { t } }

@main
func main() -> lang.i64 {
    let t = Token(id: 7);
    if run({ t }) != 7 { return 1; }
    if drops != 1 { return 2; }
    let g = makeTaker(Token(id: 9));
    if run(g) != 9 { return 3; }
    if drops != 2 { return 4; }
    0
}
