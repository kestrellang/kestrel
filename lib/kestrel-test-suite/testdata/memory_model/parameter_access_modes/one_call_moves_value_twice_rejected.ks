// test: diagnostics
// stdlib: true
//
// A call moves each operand before it reads the next one, so using a value
// again later in the same call is a use after move. Every kind of call used to
// let it through to an internal compiler error.
module Test

struct NC: not Copyable {
    var v: lang.i64
    consuming func eat(consuming other: NC) { }
}

struct Pair: not Copyable { var a: NC var b: NC }
struct Mixed: not Copyable { var a: NC var n: lang.i64 }
struct Inited: not Copyable {
    var a: NC
    init(consuming x: NC, consuming y: NC) { self.a = x; }
}
enum Two: not Copyable { case Both(NC, NC) }

struct S {
    static func make(consuming a: NC, consuming b: NC) -> S { S() }
    static func lend(a: NC, consuming b: NC) -> S { S() }
    func method(consuming a: NC, consuming b: NC) { }
    subscript(consuming a: NC, consuming b: NC) -> lang.i64 { get { 3 } }
}

func both(consuming a: NC, consuming b: NC) { }
func over(consuming a: NC, consuming b: NC) { }
func over(consuming a: NC, consuming x b: NC) { }
func same(consuming a: NC) -> NC { a }
func peek(a: NC) -> lang.i64 { 1 }

func function(consuming n: NC) { both(n, n); } // ERROR(E500): use of moved value 'n'
func overloaded(consuming n: NC) { over(n, x: n); } // ERROR(E500): use of moved value 'n'
func nested(consuming n: NC) { both(n, same(n)); } // ERROR(E500): use of moved value 'n'
func memberwise(consuming n: NC) { let p = Pair(a: n, b: n); } // ERROR(E500): use of moved value 'n'
func laterRead(consuming n: NC) { let p = Mixed(a: n, n: peek(n)); } // ERROR(E500): use of moved value 'n'
func explicitInit(consuming n: NC) { let p = Inited(n, n); } // ERROR(E500): use of moved value 'n'
func enumCase(consuming n: NC) { let p = Two.Both(n, n); } // ERROR(E500): use of moved value 'n'
func implicitCase(consuming n: NC) { let p: Two = .Both(n, n); } // ERROR(E500): use of moved value 'n'
func staticMethod(consuming n: NC) { let s = S.make(n, n); } // ERROR(E500): use of moved value 'n'
func implicitStatic(consuming n: NC) { let s: S = .make(n, n); } // ERROR(E500): use of moved value 'n'
func implicitLend(consuming n: NC) { let s: S = .lend(n, n); } // ERROR(E510): cannot consume 'n' while the same call borrows it
func method(s: S, consuming n: NC) { s.method(n, n); } // ERROR(E500): use of moved value 'n'
func subscripted(s: S, consuming n: NC) { let i = s(n, n); } // ERROR(E500): use of moved value 'n'
func receiver(consuming n: NC) { n.eat(n); } // ERROR(E500): use of moved value 'n'
