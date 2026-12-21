# Closures

Full reference: the Closures page at https://kestrel-lang.com/docs.

```kestrel
let add = { (a: Int64, b: Int64) in a + b };
let double: (Int64) -> Int64 = { it * 2 };     // single param → `it`
numbers.map { it * 2 }                          // trailing closure
```

## Closure Kinds

A function type may carry a **kind** prefix. The kind decides how the closure holds its
captures, how it can be called, and whether it can leave the frame. Kinds are spelled
**on types only — never on a literal**; a literal is built for whatever kind its expected
type asks for.

```kestrel
(Int64) -> Int64             // normal (default) — read-only VIEWS of the frame
mutating (Int64) -> ()       // &mutating views — assignments write back to the caller
any consuming () -> File     // owns its captures; called exactly once; may move them out
any () -> Int64              // owns snapshots in a shared heap env; may outlive the frame; body READS only
any mutating () -> Int64     // like `any`, but the body may write its own captures; calls need `var`
```

| kind | captures | callable | copy class | can leave frame |
|---|---|---|---|---|
| normal | views (see later writes) | many times, from `let` | Copyable | no (E494) |
| `mutating` | `&mutating` views | many times, needs `var` | `not Copyable` | no |
| `consuming` | owned; body may move them **out** | exactly once | `not Copyable` | yes |
| `any` | owned snapshots, **shared**, read-only | many times, from `let` | Cloneable (clone = retain) | yes |
| `any mutating` | owned snapshots, **shared**, writable | many times, needs `var` | Cloneable (clone = retain) | yes |

Which to reach for: **normal** for predicates/transforms/visitors — the default and ~86% of
the stdlib; **`mutating`** when the callback writes back into caller variables (`forEach`);
**`any`** when the callee stores or returns the callback type-erased (struct fields),
**`any mutating`** if that stored callback updates its own state (writing a capture in a
plain `any` body is **E603**); **`some`** for a generic callback held inline (see below);
**`consuming`** for a one-shot hand-off that transfers a resource.

A kind goes anywhere a function type goes — params, return types, `let` annotations, struct
fields, protocol requirements, type aliases. `any` is a contextual keyword (still usable
as an identifier); `mutating`/`consuming` are reserved.

```kestrel
func each(mutating action: mutating (Int64) -> ()) { }        // kind + matching access mode
func store(consuming f: any () -> Int64) -> Holder { }
func makeCounter(start: Int64) -> any mutating () -> Int64 {
    var count = start;
    { count = count + 1; count }                               // writes a capture: `any mutating`
}
struct Button { let onClick: any mutating () -> Int64 }        // storable long-term
var b2 = b; (b2.onClick)();                                    // shares one environment
```

## Capture Semantics per Kind

Normal/`mutating` capture **views** — later writes are visible. `any`/`consuming`
capture **owned snapshots** at creation (bit-copy Copyable, `clone()` Cloneable, **move**
non-Copyable → source dead, E500 on later use).

```kestrel
var x = 10;
let f = { x };                            // view
x = 20;
f()                                        // 20  — NOT a snapshot

var y = 10;
let g: any () -> Int64 = { y };           // snapshot of 10
y = 20;
g()                                        // 10
```

`any` closures have **reference semantics**: `clone`/copy retains one shared heap
environment, so aliases of an `any mutating` closure see each other's mutations, and the captures drop once at last
release. Refcounting does not collect **strong cycles** — a cycle of `any` closure environments
leaks and its captures are never deinitialized.

## Passing Rules (the ones that bite)

| have ↓ \ expected → | normal | `mutating` | `any consuming` | `any` | `any mutating` |
|---|---|---|---|---|---|
| normal | ✓ | ✓ (adapter) | ✗ E624 | ✗ E624 | ✗ E624 |
| `mutating` | ✗ | ✓ | ✗ | ✗ | ✗ |
| `any consuming` | ✗ | ✗ | ✓ | ✗ | ✗ |
| `any` | ✓ | ✓ | ✓ | ✓ | ✓ |
| `any mutating` | ✗ E624 | ✓ | ✓ | ✗ E624 | ✓ |

- A closure **literal** adapts automatically — the expected type retrofits the kind, trailing
  closures included. An already-bound closure **value** does not: `let p = { x > f };
  text.split(where: p)` is **E624**. Fix by annotating the expected kind where the closure is
  created: `let p: any (Char) -> Bool = { … };` (it is then built with owned
  captures) — never by re-annotating the existing value.
- A `mutating`-kind value must be held in `var` to be called; calling one held in `let` is the
  **E203** family, not E624.
- Kind and access mode must pair: `mutating` kind on a `mutating` param, `consuming` kind on a
  `consuming` param, else **E625**. The kind is independent of a *param's own* convention
  inside the type — `(mutating T) -> R` is still a normal closure.
- Named/capture-free functions satisfy every kind.
- **Parameter conventions must match exactly.** A function value's `mutating` params must line
  up with the slot's: `bump(mutating x:)` can't fill `(Int64) -> ()`, and a by-value `show(x:)`
  can't fill `(mutating Int64) -> ()` (E109). Wrap it in a closure instead.
- **Generic closures:** `f: some (A) -> R` (also `some mutating` / `some consuming`, or
  `where F: (A) -> R`) is a generic over `Callable` / `MutatingCallable` / `ConsumingCallable`
  with `Args == (A,)`, `Result == R`. It takes named functions, function values of any
  parameter conventions, literals, `any` closures and user types that conform by hand
  (`type Args = (Int64,); type Result = Int64; public func call(args: (Int64,)) -> Int64`).
  A `&T` param (`some (&T) -> Bool`) lends the argument. `f(x)` on any conformer calls
  through the protocol.
- **`some` closure returns:** `func makeCounter() -> some mutating () -> Int64 { var n = 0; { n = n + 1; n } }`
  returns an unboxed closure that owns its captures (move-only). A literal passed to a `some`
  param is unboxed too and views the frame (`some consuming` owns its captures and may move them out).

## The Freeze Rule (view kinds)

While a live normal/`mutating` closure views a place, that place is frozen against
**destruction** — it cannot be moved, passed to a `consuming` param, or `deinit`ed (**E507**).
Plain reassignment stays legal. A view-carrying value also cannot be stored into a
longer-lived binding than its captures (E507 "cannot outlive").

```kestrel
let r = Res(v: 3);
let f = { r.v };        // views r
sink(r);                // ERROR E507 — consuming a frozen place
```

```kestrel
var g: () -> lang.i64 = { 0 };
if cond {
    let r = Res(v: 9);
    g = { r.v };        // ERROR E507 — the view would outlive `r`
}
```

Assigning to a capture in a **normal** body is **E603** (including through a field,
`c.n = 5`) — the fix is a `mutating` expected type. Moving a capture out is E506 except in a
`consuming` body. Returning/storing a view closure is **E494**; the fix-it is an owning kind
in the expected type.

## Which kind the stdlib asks for

- `mutating`: `Iterator.forEach` / `tryForEach`, `Optional.inspect`,
  `Result.inspect` / `inspectErr`.
- `some`: the lazy iterator adapters, which hold the closure inline
  (`Iterator.map(as:)`, `filter(where:)`, `filterMap`, `scan`, …), and hot eager
  APIs (`find(where:)`, `sort(by:)`, `Slice.filter`, …).
- `any`: builders that store the callback type-erased
  (`Slice.split(where:)`, `StringSlice.split(where:)`).
- Normal: everything else (`fold`, `sorted(by:)`, `any(where:)`, …).

## Gotchas

- Kinds live on function types only. There is no `{ mutating () in … }`
  literal syntax and no capture list.
- `it` works inside string-interpolation holes: `map { "x \(it)" }`.
- A trailing closure binds only to an unlabeled closure param. When a
  trailing closure fails with "wrong label", spell the label:
  `xs.iter().filter(where: { it > 0 })`.
- Calling a closure held in a field from outside the type needs parens:
  `(h.action)()`. Inside the type, `self.action(x)` works.
- Shorthand params: `{ a, b in a + b }`; typed: `{ (a: Int64, b: Int64) in a + b }`.
