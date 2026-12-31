# Limitations

Kestrel's memory model makes deliberate trade-offs for simplicity. This document describes what is supported, what is deliberately restricted, and the workarounds.

## References Are Second-Class

Kestrel *does* have reference types — `&T` (shared) and `&mutating T` (exclusive) — but they are deliberately **second-class**: they can travel through a computation, not live in one place indefinitely. Safety comes from provenance-based escape checking (E494 family, see [diagnostics.md](diagnostics.md)), not from lifetime annotations.

### What Works

**Returning borrowed data** (parameter-rooted):

```kestrel
struct Person {
    var age: Int64
    func ageRef() -> &Int64 { self.age }
    mutating func ageMut() -> &mutating Int64 { self.age }
}

var p = Person(age: 42);
let a = p.ageRef();     // binding a ref-returning CALL decays: `a` is an owned copy
p.ageMut() = 50;        // ref results are places: assign/compound-assign through them
```

**Named reference bindings** (`&place` in a `let` initializer names the place; reads see later writes, and bindings thread across `if`/`match` merges):

```kestrel
var x = 10;
let r = &x;             // shared view of the place
x = 20;
print(r);               // 20

let m = &mutating x;    // exclusive view
m = m + 1;              // writes the referent (no rebinding spelling exists)
```

**References in struct fields, tuples, and generic arguments** (the aggregate becomes non-`Static` — it can't outlive the borrow either):

```kestrel
struct Cursor {
    var item: &Int64
    var count: Int64
}

let opt: Optional[&Int64] = ...;   // Optional[T] declares `where T: not Static`
```

**Conformances on references** — `extend &T: P` makes `&T` satisfy protocol bounds (e.g. the stdlib's `Equatable`/`Comparable` on `&T` where the pointee conforms):

```kestrel
extend &T: Probe where T: Probe {
    public func probe() -> Int64 { self.probe() }
}
```

**Dangling references are rejected, not inexpressible** — the escape checker roots every reference and refuses any that outlives its root:

```kestrel
func bad() -> &Int64 {
    let x = 42;
    x                    // ERROR(E494): `x` dies at return
}
```

### What Is Restricted

| Restriction | Code |
|-------------|------|
| A ref-typed parameter with a `mutating`/`consuming` keyword, or through a type alias | E480 |
| `&x` at a **call site** — borrowing is the callee's convention, never spelled by the caller | E488 |
| Ref type in a `let`/`var` **annotation** — write `let r = &x;`, not `let r: &Int64 = ...` | E482 |
| Ref returns inside **function types** | E486 |
| Nested references (`&&T`) | E487 |
| Refs in **globals / static storage** — long-lived storage requires `Static` types | E505 |
| Ref-returning functions as **first-class values** | E491/E492 |
| A ref expression held open **across a control-flow merge** (hoist to a binding first) | E497 |
| Closures **capturing** a ref binding | E212 |

### When This Still Hurts

- **Zero-copy iterators yielding references** — iteration is by value; `for x in xs` copies/clones elements (ref-based iteration composes with accessors, e.g. `&arr(i)`, but there is no `Iterator` over `&T` elements in the stdlib's main loop path yet).
- **Long-lived views** — a struct holding `&T` cannot itself be stored long-term (non-`Static`); views are for passing down and across, not for keeping.
- **Unchecked: changing the owner of a live heap reference** — `let e = &xs(0)` points into `xs`'s heap buffer. Calling a `mutating` method (`xs.append(..)`), reassigning `xs`, or `deinit xs` while `e` is still used can reallocate or free that buffer, leaving `e` dangling. So can a plain element write: arrays are copy-on-write, so `xs(1) = v` while a copy of `xs` exists moves `xs` to a new buffer, and `e` then dies with the copy. The compiler does not reject this: Kestrel has no exclusivity rule, and a fix waits on a future exclusive-access feature. Copy the element (`let e = xs(0)`) or use the reference within one expression instead. References to locals and their fields (`&x`, `&s.name`) are not affected — that storage stays put for the whole scope.

- **Unchecked: the same through a pattern binding** (#348) — a binding that matches the payload of an `Optional[&T]` is a hidden reference into the collection, with no `&` written: `if let some v = d(k)`, `guard let some v = xs.first`, a `.Some(v) =>` arm, and the element of `for r in xs.refs()`. While `v` is in use, mutating the collection (`clear`, `append`, `insert`, `remove`, an element write) or reassigning it can free the storage `v` points into, and the compiler does not reject it yet. Consuming the collection is safe: a Copyable one is copied so `v` stays valid, and a `not Copyable` owner is rejected (E498). Reading the collection, or changing other variables, is fine. Copy the value out first (`let v = xs(0)`, or `let copy = v;` before the change) when the body needs to change the collection.

---

## No Lifetime Annotations

Kestrel will never have explicit lifetime annotations (`'a`). The escape checker is intentionally simpler than a full borrow checker: a reference's validity is tied to a single **root**, and multi-source returns (`if c { a.field } else { b.field }`) are rejected rather than given a lifetime union. For most application code this never surfaces; for complex borrow topologies, return owned data instead.

---

## No Self-Referential Structs

A struct cannot contain itself by value (E449/E450 at declaration), and a struct cannot hold a reference **into its own storage** — constructing one would root the ref at a local that the escape checker refuses to let escape alongside the struct. Use indices instead:

```kestrel
struct Buffer {
    var data: Array[Int64]
    var cursorIndex: Int64

    func current() -> Int64 {
        self.data(self.cursorIndex)
    }
}
```

Recursive *enums* are supported via `indirect enum` (heap indirection).

---

## View-Kind Closures Cannot Escape

A normal or `mutating` closure holds **views** into the frame that created it, so it cannot be returned or stored beyond that frame (E494), and the places it views are frozen against destruction for its lexical extent (E507). To leave the frame, spell an owning kind in the expected type: `escaping` (owned snapshots in a shared, refcounted environment — reference semantics, `Cloneable`) or `consuming` (a unique environment, callable exactly once). Capture-free closures are unrestricted at every kind. See [closures.md](closures.md).

Remaining limits: `escaping` environments are refcounted, so a **strong cycle of escaping closures leaks** (no weak references yet); captures reached through a *nested* closure still collapse to the whole enclosing local rather than the narrowest place; and there is no kind-on-literal syntax or Swift-style capture list — the expected type is the only way to select a kind.

---

## Copyable-by-Default Generics

Generic code assumes `Copyable` by default:

```kestrel
func duplicate[T](item: T) -> (T, T) {
    (item, item)
}

duplicate(myFileHandle);  // ERROR: FileHandle !: Copyable
```

Use a `not Copyable` bound for generic code that should accept move-only types (see [generics.md](generics.md)).

### Known gap: incomplete instantiation-time enforcement

The default bound is enforced at annotations, generic calls, and container construction, but **not on every inferred instantiation path**. In particular, array literals of non-Copyable elements currently slip through (`[Res(...), Res(...)]` forms an `Array[Res]`), and Copyable-default element access then bit-copies the element, producing a double-deinit at runtime. Until this is closed, keep non-Copyable values out of `Array`.

---

## Summary of Trade-offs

| Limitation | Benefit | Cost |
|------------|---------|------|
| Second-class references | No lifetime annotations; single-root escape checking | Long-lived views inexpressible |
| No lifetime annotations | Gentler learning curve | Multi-source borrows must return owned data |
| No self-referential structs | Move safety, simpler semantics | Must use indices |
| Stack-allocated closure environments | Zero-allocation closures | Capturing closures can't escape (yet) |
| Copyable-by-default generics | Application code just works | Library authors must opt out |

---

## Design Rationale

These limitations are intentional trade-offs for Kestrel's goals:

1. **Application-first**: Most application code doesn't need long-lived zero-copy views
2. **Gentle learning curve**: No lifetime language to learn — the compiler explains escapes in terms of "this value dies at return"
3. **Value semantics**: Reasoning about code is simpler when values are independent

If you consistently hit these limitations, you may be writing systems-level code that would benefit from Rust's full lifetime system. Kestrel prioritizes the common case over the complex case.
