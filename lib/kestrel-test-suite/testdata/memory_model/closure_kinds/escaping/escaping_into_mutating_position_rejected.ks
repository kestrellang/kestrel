// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md — the passing table:
// `any consuming` -> mutating is rejected. A one-shot closure can be called only
// once, so it can never supply the repeated exclusive calls a `mutating`
// closure parameter demands, even though it owns its environment.
module Test

func each(mutating f: mutating () -> ()) { f(); }

func makeSink() -> any consuming () -> () {
    var n: lang.i64 = 0;
    { n = 1; }                 // owning one-shot bodies may assign their own captures
}

func test() {
    var g = makeSink();
    each(g); // ERROR(E624)
}
