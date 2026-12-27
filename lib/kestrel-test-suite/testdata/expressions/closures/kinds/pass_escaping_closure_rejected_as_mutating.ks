// test: diagnostics
// stdlib: true

// Passing table, `any consuming` row: a one-shot closure passes only as
// `any consuming`, NOT as `mutating`, whose callee may call it many times.
// See docs/plans/closure-types/closure-types-design.md — "Coercions".
module Test

func takesMutating(mutating f: mutating () -> lang.i64) -> lang.i64 { f() }

func escapingToMutating(x: lang.i64) -> lang.i64 {
    var e: any consuming () -> lang.i64 = { x };
    takesMutating(e) // ERROR(E624)
}
