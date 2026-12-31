// test: diagnostics
// stdlib: true

// A struct or case that borrowed a local can't be returned.
module Test

struct R { var id: Int64 }
struct View: not Static { var r: &R }
enum Read: not Static { case One(&R) }

func field() -> View { let p = R(id: 1); View(r: p) } // ERROR(E494)
func payload() -> Read { let p = R(id: 1); .One(p) } // ERROR(E494)
func fine(p: &R) -> View { View(r: p) }
