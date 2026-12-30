// test: diagnostics
// stdlib: true

// A temporary a `let` keeps alive still dies with the call.
module Test

struct Text: not Static { var r: &String }

func keep(mutating t: Text) {
    let local = Text(r: "a" + "b");
    t = local; // ERROR(E494): cannot keep a reference to a temporary in `t`: it does not outlive the call
}
