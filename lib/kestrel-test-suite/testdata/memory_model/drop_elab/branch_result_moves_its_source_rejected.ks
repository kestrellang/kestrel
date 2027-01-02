// test: diagnostics
// stdlib: true
//
// The value of an `if` or `match` is owned by whoever uses it, so a local
// named as a branch's result moves out. Using it later was accepted, and it
// was dropped twice.
module Test

struct NC: not Copyable { var v: Int64 }
struct Box: not Copyable { var i: NC }

func both(consuming a: NC, consuming b: NC) { }
func peek(a: NC) -> Int64 { a.v }

func argument(consuming n: NC, c: Bool) { both(if c { n } else { NC(v: 2) }, n); } // ERROR(E501): value 'n' may have been moved
func borrowed(consuming n: NC, c: Bool) -> Int64 {
    let x = peek(if c { n } else { NC(v: 2) });
    x + n.v // ERROR(E501): value 'n' may have been moved
}
func bound(consuming n: NC, c: Bool) -> Int64 {
    let m = match c { true => n, false => NC(v: 2) };
    n.v // ERROR(E501): value 'n' may have been moved
}
func assigned(consuming n: NC, mutating b: Box, c: Bool) -> Int64 {
    b.i = if c { n } else { NC(v: 2) };
    n.v // ERROR(E501): value 'n' may have been moved
}
func discarded(consuming n: NC, c: Bool) -> Int64 {
    if c { n } else { NC(v: 2) };
    n.v // ERROR(E501): value 'n' may have been moved
}
func everyBranch(consuming n: NC, c: Bool) -> Int64 {
    let m = if c { n } else { n };
    n.v // ERROR(E500): use of moved value 'n'
}
func otherBranchLeaves(consuming n: NC, c: Bool) -> Int64 {
    let m = if c { n } else { return 0 };
    n.v // ERROR(E500): use of moved value 'n'
}
func looped(consuming n: NC, c: Bool) {
    var i = 0;
    while i < 2 {
        let m = if c { n } else { NC(v: 2) }; // ERROR(E501): value 'n' may have been moved
        i += 1;
    }
}
func captured(consuming n: NC, c: Bool) {
    let f = { () in peek(if c { n } else { NC(v: 2) }) }; // ERROR(E506): cannot move captured value 'n' out of a closure
}
