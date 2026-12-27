// test: execution
// stdlib: true
// expect-exit: 0
// expect-stdout: 2\n1\n2\n1\n2\n1\n2\n1\n1\n1\n1\n2\n

// References a `mutating` receiver may keep, however they reach it: branches,
// `match`, loops, late initialization, tuples, calls and generic storage.
module Test

struct V: not Static { var r: &Int64  func same() -> V { self }  func clone2() -> V { V(r: self.r) } }
struct H: not Static { var v: V  var o: V?
 mutating func pick(b: V, c: Bool) { self.v = if c { b } else { self.v }; }
 mutating func pickm(b: V, n: Int64) { self.v = match n { 0 => b, _ => self.v }; }
 mutating func opt() { if let some x = self.o { self.v = x; } }
 mutating func optSet(b: V) { self.o = .Some(b); }
 mutating func call(b: V) { self.v = b.same(); self.v = self.v.clone2(); }
 mutating func loops(b: V, n: Int64) { var t = self.v; for i in 0..<n { t = b; } self.v = t; }
 mutating func tup(b: V) { let (x, y) = (b, 1); self.v = x; }
 mutating func whole(b: V) { self = H(v: b, o: self.o); }
 mutating func late(b: V, c: Bool) { var t: V; if c { t = b; } else { t = self.v; } self.v = t; }
}
struct G[T]: not Static where T: not Static { var t: T  var o: T?
 mutating func put(consuming t: T) { self.t = t; }
 mutating func swapIn(t: T) -> T { let old = self.t; self.t = t; old }
 mutating func takeOpt() { if let some x = self.o { self.t = x; } self.o = null; }
}
func gswap[T](mutating a: T, mutating b: T) where T: not Static { let t = a; a = b; b = t; }
func ptr(mutating a: V, p: Pointer[Int64]) { a = unsafe { V(r: p.value) }; }
@main
func main() -> Int64 { let z = 1; let y = 2; var h = H(v: V(r: z), o: null); let b = V(r: y);
 h.pick(b, true); println(h.v.r); h.pickm(V(r: z), 0); println(h.v.r); h.optSet(b); h.opt(); println(h.v.r);
 h.call(V(r: z)); println(h.v.r); h.loops(b, 2); println(h.v.r); h.tup(V(r: z)); println(h.v.r); h.whole(b); println(h.v.r); h.late(V(r: z), true); println(h.v.r);
 var g = G[V](t: b, o: h.v); g.put(h.v); println(g.t.r); let o = g.swapIn(b); println(o.r); g.takeOpt(); println(g.t.r); var k = V(r: z); var k2 = V(r: y); gswap(k, k2); println(k.r); 0 }
