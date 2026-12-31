// test: diagnostics
// stdlib: true

// A property, a subscript, a slice method and the branches of an `if` or
// `match` can all hand out a reference to a local, so storing what they give
// in an outer binding is the same mistake as storing `View(r: k)`.
module Test

struct View: not Static { var r: &String }
struct Bag {
    var s: String
    var view: View { View(r: self.s) }
    subscript(i: Int64) -> View { View(r: self.s) }
}

func wrap(s: String) -> View { View(r: s) }

func properties(c: Bool, z: String) {
    var v = View(r: z);
    var first: Optional[&String] = .None;
    var chars = z.chars;
    if c {
        let a = Bag(s: "a");
        v = a.view; // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let b = ["b"];
        first = b.first; // ERROR(E509): a reference to 'b' is stored somewhere that outlives 'b'
        let d = "d" + z;
        chars = d.chars; // ERROR(E509): a reference to 'd' is stored somewhere that outlives 'd'
    }
}

func subscripts(c: Bool, z: String) {
    var v = View(r: z);
    var found: Optional[&String] = .None;
    if c {
        let a = Bag(s: "a");
        v = a(0); // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let d = ["k": "d"];
        found = d("k"); // ERROR(E509): a reference to 'd' is stored somewhere that outlives 'd'
    }
}

func branches(c: Bool, z: String) {
    var v = View(r: z);
    if c {
        let a = "a" + z;
        v = View(r: if c { a } else { z }); // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let b = "b" + z;
        v = View(r: match c { true => z, false => b }); // ERROR(E509): a reference to 'b' is stored somewhere that outlives 'b'
        let d = "d" + z;
        v = wrap(if c { z } else { d }); // ERROR(E509): a reference to 'd' is stored somewhere that outlives 'd'
    }
}

func slices(c: Bool, xs: [Int64], z: String) {
    var chunks = xs.chunks(of: 2);
    var parts = z.split(by: ",");
    if c {
        let a = [1, 2, 3];
        chunks = a.chunks(of: 2); // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let b = "b" + z;
        parts = b.split(by: ","); // ERROR(E509): a reference to 'b' is stored somewhere that outlives 'b'
    }
}

func chains(c: Bool, xs: [Int64], z: String) {
    var chunks = xs.chunks(of: 2);
    var bytes = z.bytes.chunks(of: 2);
    if c {
        let a = [1, 2, 3];
        chunks = a.asSlice().chunks(of: 2); // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let b = "b" + z;
        bytes = b.bytes.chunks(of: 2); // ERROR(E509): a reference to 'b' is stored somewhere that outlives 'b'
    }
}

struct Keeper: not Static {
    var chunks: ChunksView[UInt8]
    mutating func keep(bytes: &Slice[UInt8]) { self.chunks = bytes.chunks(of: 1); }
    mutating func keepLocal(c: Bool) {
        if c {
            let p = "p";
            self.keep(p.bytes); // ERROR(E509): a reference to 'p' is stored somewhere that outlives 'p'
        }
    }
}

// Lending bytes to a generic writer for one call is fine.
struct Sender[W]: not Copyable where W: Writable, W: not Copyable, W: not Static {
    var inner: W
    mutating func send(bytes: &Slice[UInt8]) -> Result[(), IoError] { self.inner.writeAll(from: bytes) }
    mutating func sendLocal(c: Bool) {
        if c {
            let p = "p";
            let _ = self.send(p.bytes);
        }
    }
}

// Views of something that lives as long as the binding are fine.
func fine(c: Bool, z: String) {
    let bag = Bag(s: "a");
    let xs = ["b", "c"];
    let nums = [1, 2, 3];
    var v = View(r: z);
    var first = xs.first;
    var chunks = nums.chunks(of: 2);
    var size = 0;
    if c {
        v = bag.view;
        v = bag(0);
        v = View(r: if c { bag.s } else { z });
        v = wrap(match c { true => z, false => bag.s });
        first = xs.last;
        chunks = nums.chunks(of: 1);
        let count = nums.chunks(of: 2).count;
        let local = [count];
        let total = local.count;
        size = local.first ?? 0;
        let text = "a" + z;
        size = text.bytes.count; // a plain number, read through a view of `text`
    }
}
