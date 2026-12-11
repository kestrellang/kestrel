// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md passing table, row
// `any consuming` → `mutating`: ✗. A one-shot closure can be called only once,
// so it can never supply the repeated calls a `mutating` slot demands (E624).
module Test

func each(mutating action: mutating (lang.i64) -> ()) {
    action(1);
}

func test() {
    var seen = 0;
    var tally: any consuming (lang.i64) -> () = { seen = lang.i64_add(seen, it); };
    each(tally); // ERROR(E624)
}
