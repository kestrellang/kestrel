# Closures

Closures are anonymous functions that capture values from their surrounding scope. They are first-class values: pass them as arguments, store them in variables, fields, and enum payloads, and — with the right type — return them from functions.

A Kestrel closure holds its environment the way its **kind** says it does, and the kind is spelled in the type. There are five:

```kestrel
              (Int64) -> Int64   // normal        — read-only views of the frame
mutating      (Int64) -> Int64   // mutating      — writes back to the originals
any consuming (Int64) -> Int64   // any consuming — owns its captures (boxed), runs once
any           (Int64) -> Int64   // any           — owns its captures (boxed, shared), outlives the frame, read-only
any mutating  (Int64) -> Int64   // any mutating  — like `any`, but its calls may write its own captures
```

> **Renamed.** `escaping (T) -> U` is now `any (T) -> U` (E812 points at the old spelling), and a bare `consuming (T) -> U` is now `any consuming (T) -> U` (E813). The `any` holder says the closure is boxed and erased, the same word as `any P` for protocols. See [the closure types plan](../plans/closure-types/closure-types-design.md) for where this is heading.

Plain `(T) -> U` is right for the vast majority of closures. The keywords appear only when an API needs write-back, hand-off, or storage beyond the frame. You never write a kind on the closure *literal* — the expected type picks the kind, and the literal is built for it.

For the full semantics (drop order, provenance, the exact freeze algorithm), see [the memory model's closure chapter](../memory-model/closures.md).

## On this page

- [Basic Syntax](#basic-syntax)
- [Implicit `it` Parameter](#implicit-it-parameter)
- [Trailing Closure Syntax](#trailing-closure-syntax)
- [Closures Over References](#closures-over-references)
- [Placeholders](#placeholders)
- [Multi-Statement Closures](#multi-statement-closures)
- [The Five Kinds](#the-five-kinds)
- [Capture Semantics](#capture-semantics)
- [`mutating`: Writing Back](#mutating-writing-back)
- [`any`: Closures That Outlive the Frame](#any-closures-that-outlive-the-frame)
- [`consuming`: One-Shot Hand-Off](#consuming-one-shot-hand-off)
- [Capture-Free Closures Satisfy Every Kind](#capture-free-closures-satisfy-every-kind)
- [Passing Closures Around](#passing-closures-around)
- [Generic Closures: `some` and the Callable Protocols](#generic-closures-some-and-the-callable-protocols)
- [Parameter Conventions](#parameter-conventions)
- [`return` Inside a Closure](#return-inside-a-closure)
- [Type Inference](#type-inference)
- [Closures as Values](#closures-as-values)
- [Nested Closures](#nested-closures)
- [Immediate Invocation](#immediate-invocation)
- [Type Checking](#type-checking)
- [Higher-Order Functions](#higher-order-functions)
- [Common Patterns](#common-patterns)
- [Grammar](#grammar)
- [Diagnostics You May Hit](#diagnostics-you-may-hit)
- [Limitations](#limitations)
- [See Also](#see-also)

## Basic Syntax

### No Parameters

The simplest closure has no parameters and no `in` keyword:

```kestrel
let f: () -> Int64 = { 42 };
f()  // Returns 42
```

With explicit empty parameters and the `in` keyword:

```kestrel
let f: () -> Int64 = { () in 42 };
```

### Single Parameter

With explicit type annotation:

```kestrel
let double: (Int64) -> Int64 = { (x: Int64) in x * 2 };
```

With inferred type (requires context):

```kestrel
let double: (Int64) -> Int64 = { (x) in x * 2 };
```

### Multiple Parameters

```kestrel
let add: (Int64, Int64) -> Int64 = { (x: Int64, y: Int64) in x + y };
let add: (Int64, Int64) -> Int64 = { (x, y) in x + y };          // inferred
let f:   (Int64, String) -> Int64 = { (x: Int64, y) in x };      // mixed
```

### Shorthand Parameters

Untyped parameters can drop the parentheses. `_` ignores a parameter:

```kestrel
xs.map { c in c * 10 }
xs.iter().fold(from: 0) { acc, x in acc + x }
apply { _ in 7 }                       // the argument is unused
```

To give a parameter a type, or to destructure it, use the parenthesized
form: `{ (x: Int64) in … }`, `{ ((a, b)) in … }`.

## Implicit `it` Parameter

When a closure has exactly one parameter and the expected type is known, use the implicit `it` parameter instead of declaring one:

```kestrel
func apply(f: (Int64) -> Int64, x: Int64) -> Int64 {
    f(x)
}

let result = apply({ it * 2 }, 21);  // Returns 42
```

### Rules for `it`

- `it` is only available when the expected function type has exactly 1 parameter
- Using `it` when arity is 0 or 2+ is an error (reported by the solver as **E108**)
- Explicit parameters shadow `it` — you cannot use both
- `it` belongs to the innermost enclosing closure **written without a parameter list**. A nested closure that declares its parameters (`{ (y) in … }`) is transparent: an `it` inside it is the enclosing closure's.
- When a closure's `it` hides another `it` in scope, it still refers to the closure's own parameter, and the compiler warns: **E142** if the hidden `it` belongs to an enclosing closure, **E143** if it is any other binding (a `let it`, a parameter named `it`). A closure never captures an outer binding named `it` through the implicit parameter.

```kestrel
// ERROR[E108]: it used but arity is 0
let f: () -> Int64 = { it };

// ERROR[E108]: it used but arity is 2
let g: (Int64, Int64) -> Int64 = { it };

// ERROR: it not available with explicit params
let h: (Int64) -> Int64 = { (x) in it };

// `it` reaches through a closure that declares its parameters
let counts = xs.map { ys.filter(where: { (y) in y == it }).count };  // `it` is the map element

// WARNING[E142]: nested it shadows the outer closure's it
func apply(f: (Int64) -> Int64) -> Int64 {
    f(10)
}

let f: (Int64) -> Int64 = {
    let outer = it;
    apply({ it + outer })  // inner `it` is a different parameter
};

// WARNING[E143]: the closure's it shadows the outer `let it`
let it = 100;
let r = xs.map { it + 1 };  // `it` is the element, not 100
```

## Trailing Closure Syntax

When a closure is the last argument to a function, write it outside the parentheses (and drop its label):

```kestrel
func apply(f: () -> Int64) -> Int64 { f() }

apply { 42 }                    // instead of apply({ 42 })
```

With other arguments before it:

```kestrel
func fold(initial: Int64, f: (Int64, Int64) -> Int64) -> Int64 {
    f(initial, 10)
}

fold(0) { (acc, n) in acc + n }
```

A trailing closure fills an unlabeled parameter first. Failing that, it
fills a *labeled* parameter whose type is a function type, so labeled
closure parameters need no label at the call site:

```kestrel
func run(times n: Int64, body f: (Int64) -> Int64) -> Int64 { f(n) }

run(times: 4) { it * 2 }                   // fills `body:`
xs.iter().filter { it > 0 }                // fills `filter(where:)`
xs.iter().fold(from: 0) { (acc, x) in acc + x }   // fills `by:`
```

If it could fill more than one parameter (say two defaulted closure
parameters), the call is ambiguous (E113): pass it inside the parentheses
with its label.

Combined with `it`, this is the idiomatic collection style:

```kestrel
let numbers = [1, 2, 3];
let doubled = numbers.map { it * 2 };          // [2, 4, 6]

var total: Int64 = 0;
[1, 2, 3, 4].iter().forEach { total = total + it };   // total == 10
```

In the head of an `if`, `while`, `for` or `match`, a `{` usually starts the
body. It is a trailing closure only when the body's own `{` still follows
on the same line:

```kestrel
match xs.find { it > 1 } {                 // `{ it > 1 }` is the closure
    .Some(v) => println("\(v)"),
    .None => {},
}
if xs.any { it == 3 } and ready { go() }
```

## Closures Over References

A closure can take a reference. Adapters over `refs()` and `mutatingRefs()`
hand each `&T` / `&mutating T` item straight to the closure, with no copy:

```kestrel
let total = people.refs().fold(from: 0, by: { (acc, p) in acc + p.age });
people.mutatingRefs().forEach { (p) in p.age += 1; };
```

The parameter's reference type is inferred from the iterator; an explicit
`&T` annotation on a parameter is still E480 (parameters spell a
convention, not a reference type). A function type that *returns* a
reference stays illegal (E491): `-> &T` is a return convention, not part
of a function type.

## Placeholders

A `_` in a call's arguments builds a closure without writing one out.

**Holes.** A bare `_` argument leaves that slot open. The call becomes a
closure with one parameter per hole, left to right:

```kestrel
let addOne = add(_, 1);                  // { (a) in add(a, 1) }
let between = clamp(_, min: 0, max: _);  // { (x, hi) in clamp(x, min: 0, max: hi) }
let make = Point(x: _, y: _);            // { (x, y) in Point(x: x, y: y) }
```

**Argument placeholders.** A `_` inside a larger argument makes that
*argument* a one-parameter closure. Every `_` in it is the same value:

```kestrel
let names = users.map(_.name);               // users.map { it.name }
let adults = users.filter(where: _.age >= 18);
let full = users.map(_.first + " " + _.last);
let doubled = xs.map(_ + _);                 // { x in x + x }, one parameter
let tags = users.map("\(_.name)!");          // interpolation passes through
```

Rules:

- **Nearest wins.** A hole binds to the innermost call (`f(g(_))` is
  `f({ p in g(p) })`); an argument placeholder binds to the innermost argument
  (`xs.map(f(_.x))` is `xs.map(f({ p in p.x }))`).
- **Closures are a boundary.** `_` doesn't reach into a closure literal:
  `f({ _.x })` is an error (E811). Use `it` there.
- **Everything else in the call runs on every call.** `log(_, timestamp())`
  calls `timestamp()` each time the closure runs, not once.
- **The parameter type comes from context**, as for `{ it.name }`. With no
  expected function type (`let f = keep(_.name)`), it can't be inferred.
- `_` outside a call's arguments (`let f = _.name`) is E811.

## Multi-Statement Closures

Closures can contain multiple statements. The last expression is the result:

```kestrel
let compute: (Int64, Int64) -> Int64 = { (x, y) in
    let sum = x + y;
    let doubled = sum * 2;
    doubled + 1
};
```

They support the full statement language:

```kestrel
// Local mutable variables
let process: (Int64) -> Int64 = { (x) in
    var acc = 0;
    acc = acc + x;
    acc = acc + x;
    acc
};

// if expressions
let absolute: (Int64) -> Int64 = { (x) in
    if x > 0 { x } else { -x }
};

// while loops
let sumTo: (Int64) -> Int64 = { (n) in
    var i = 0;
    var sum = 0;
    while i < n {
        sum = sum + i;
        i = i + 1;
    }
    sum
};
```

## The Five Kinds

A function type may carry a kind prefix:

```
fn_type ::= ['mutating' | 'any' | 'any' 'mutating' | 'any' 'consuming'] '(' param_types ')' '->' type
```

| kind | captures | body may | callable | copy class | leaves the frame |
|---|---|---|---|---|---|
| **normal** — `(T) -> U` | views of the frame | read | many times, from a `let` | Copyable | no |
| **`mutating`** — `mutating (T) -> U` | `&mutating` views | write back to the originals | many times; calls are exclusive (needs a `var`) | not Copyable | no |
| **`any consuming`** — `any consuming (T) -> U` | owned (moved / copied in) | move captures out | exactly once — the call consumes it | not Copyable | yes |
| **`any`** — `any (T) -> U` | owned snapshots, **shared** | read its own state | many times, from a `let` | Cloneable (clone = share) | yes |
| **`any mutating`** — `any mutating (T) -> U` | owned snapshots, **shared** | read and write its own state | many times; calls are exclusive (needs a `var`) | Cloneable (clone = share) | yes |

The prefix is a normal part of the type, so it appears anywhere a function type does: `let` annotations, parameters, return types, struct fields, generic arguments, and protocol requirements.

```kestrel
let f: any () -> Int64 = { 7 };                   // let annotation
func store(f: any () -> Int64) { }                // parameter
func make() -> any () -> Int64 { { 7 } }          // return type
struct Button { let onClick: any () -> () }       // field
var fns = Array[any () -> Int64]();               // generic argument
```

### Which kind should I use?

| you want to… | use |
|---|---|
| filter, transform, compare, or visit — the callback just reads | **normal** (write nothing) |
| let the callback update a variable in the calling function | **`mutating`** |
| return a closure, or store one in a field that outlives the call | **`any`** |
| hand a resource to a callback that runs at most once | **`consuming`** |

Start with normal. Reach for a keyword when the compiler tells you to — E603 points at `mutating`, and E494 points at `any` / `consuming`.

## Capture Semantics

### Normal Closures Capture Views

> **This changed.** Normal closures used to snapshot their captures. They now hold **views** — live references into the enclosing frame — exactly like a named reference binding (`let r = &x;`). Reads see later writes.

```kestrel
var x = 10;
let f = { x };   // live view of x, not a copy
x = 20;
f()              // 20  (was 10 under the old snapshot model)
```

Nothing is copied or moved at creation time, so building a view closure is free. Copies of a normal closure share the same views:

```kestrel
let k = 7;
let f = { k + 1 };
let g = f;       // normal closures are Copyable
g()              // 8 — same views as f
```

A view over an immutable `let` is indistinguishable from a snapshot, so most existing code is unaffected. The difference only shows when the captured place is written afterwards.

Normal captures are **read-only**. Writing one is E603, whether it is an assignment (including a projection like `c.n = 5`), `+=`, a `mutating` method such as `append`, or passing it to a `mutating` parameter:

```kestrel
var total: Int64 = 0;
let f: () -> Int64 = {
    total = total + 1;   // ERROR[E603]: cannot assign to captured variable 'total'
    total
};
```

> `error[E603]` … *a normal closure captures read-only views; give it a `mutating` expected type (e.g. `mutating () -> ()`) to write back to the original, or fold the value and return it instead*

### Owning Kinds Capture Snapshots

A `consuming` or `any` environment must own its contents, so each captured place is copied, cloned, or moved **at creation time**:

```kestrel
var x = 10;
let g: any () -> Int64 = { x };   // snapshots x == 10
x = 20;
g()                                     // 10 — the source is untouched
```

| captured place is | owning capture does | source afterwards |
|---|---|---|
| Copyable | bit-copy | untouched |
| Cloneable | `clone()` | untouched |
| non-Copyable, owned by the frame | **move** | dead — later use is E500 |
| carries frame provenance (a view closure, a ref binding) | rejected — E624 | — |

Remember the one-line rule: **view kinds see later writes; owning kinds are snapshots.**

### Captures Are Place-Based

The compiler captures the narrowest *place* the body actually uses, widening only when it must:

```kestrel
{ self.data }          // captures the place `self.data`, not all of `self`
{ self.data.count }    // captures just `self.data.count`
{ self.method() }      // needs the receiver → widens to `self`
{ x + x.f }            // overlapping places merge → one capture of `x`
```

So a closure inside a method on a non-`Copyable` type can use the receiver's fields freely without touching `self`.

### Capturing Non-Copyable Values

A view kind does **not** move a non-`Copyable` capture — it aliases the original's storage, so the source stays live:

```kestrel
struct Res: not Copyable {
    var id: Int64
    func peek() -> Int64 { self.id }
    deinit { }
}

let r = Res(id: 7);
let f = { () in r.peek() };   // view of `r` — nothing is moved
f();                          // 7
r.peek();                     // 7 — `r` is still live
f();                          // 7 again
```

An **owning** kind does move it, and the original is dead afterwards:

```kestrel
let r = Res(id: 7);
let g: any () -> Int64 = { r.peek() };   // moves `r` into the environment
r.id   // ERROR[E500]: use of moved value 'r'
```

A multi-call body — normal, `mutating`, or `any` — owns at most one copy of each capture, so moving a capture *out* of the body is E506:

```kestrel
func runNormal(f: () -> Res) -> Int64 { f().id }

let a = Res(id: 7);
runNormal({ () in a })   // ERROR[E506]: cannot move captured value 'a' out of a closure
```

Only a `consuming` body, which runs at most once, may move its captures out.

### The Freeze Rule (E507)

A view must not dangle. While a normal or `mutating` closure that views a place is still live, that place is **frozen against destruction**: it cannot be moved, passed to a `consuming` parameter, or destroyed with `deinit x;`.

```kestrel
func sink(consuming r: Res) { }

let r = Res(id: 1);
let f = { r.id };   // views `r.id`
sink(r);            // ERROR[E507]: cannot consume 'r.id' while a closure capturing it is live
f();
```

Three things to know about "frozen":

1. **Plain reassignment stays legal.** Writing to the place is a write *through* a live view, which references already permit. Only destruction is blocked.

   ```kestrel
   struct P { var a: Int64; var b: Int64 }

   var p = P(a: 1, b: 2);
   let f = { p.a };
   p = P(a: 10, b: 20);   // fine — a write, not a destruction
   f();                   // 10 — the view reads the new value
   p.a = 30;
   f();                   // 30
   ```

2. **It is place-granular.** Capturing `self.data` freezes `self.data`, not all of `self`. (One exception today: a capture reached through a *nested* closure widens to the whole enclosing local, so the freeze is coarser there.)

3. **It is lexical.** The freeze runs to the end of the scope of every binding that may carry the view — including struct fields and copies of the closure. Once those scopes end, the place thaws:

   ```kestrel
   let r = Res(id: 7);
   if cond {
       let f = { r.id };   // freeze starts here…
       f();
   }                       // …and ends with this block
   sink(r);                // legal again
   ```

The rule has a second half: a value carrying a view may not be stored into a binding that **outlives** the captured place, even if nothing is ever destroyed.

```kestrel
var g: () -> Int64 = { () in 0 };   // capture-free literal: carries no view
if cond {
    let n: Int64 = 9;
    g = { n };   // ERROR[E507]: a closure viewing 'n' cannot outlive 'n'
}                // `n` dies here; `g` would dangle
g()
```

Owning kinds freeze nothing — their captures are theirs.

### Parameter Shadowing

Closure parameters shadow captured variables with the same name:

```kestrel
let x = 100;
let f: (Int64) -> Int64 = { (x) in x + 20 };
f(22)  // Returns 42 — uses the parameter (22), not the captured x (100)
```

### Loop Captures

A view-kind closure over something declared inside a loop body is only valid for that iteration, and storing it somewhere longer-lived is E507:

```kestrel
var g: () -> Int64 = { () in 0 };
for i in 1..=3 {
    let n = i * 10;
    g = { n };   // ERROR[E507]: a closure viewing 'n' cannot outlive 'n'
}
```

Collecting closures for later use is exactly what the owning kinds are for. Give the container an `any` element type and each iteration snapshots its own values:

```kestrel
var fns = Array[any () -> Int64]();
for i in 1..=3 {
    fns.append({ i * 10 });   // the element type supplies the `any` kind
}
(fns(0))();   // 10 — still valid after the loop ended
(fns(2))();   // 30
```

## `mutating`: Writing Back

A `mutating` closure captures `&mutating` views, so its assignments hit the enclosing variables:

```kestrel
var total: Int64 = 0;
var count: Int64 = 0;
var bump: mutating (Int64) -> () = {
    total = total + it;
    count = count + 1;
};
bump(5);
bump(7);
// total == 12, count == 2 — the writes went back
```

Two consequences:

- Calling one is an **exclusive** use, so it must live in a `var` (or a `mutating` parameter). Calling a `let`-held `mutating` closure is E203.
- The value is **not Copyable** — that is what keeps write-back sound without aliasing analysis. Binding it to a second name is a move.

Like a `mutating` method, it cannot leave its frame (E494).

The standard library uses `mutating` for its eager side-effecting callbacks — `Iterator.forEach` / `tryForEach`, and `inspect` / `inspectErr` on `Optional` and `Result` — so the accumulator idiom just works:

```kestrel
var total: Int64 = 0;
[1, 2, 3, 4].iter().forEach { total = total + it };
// total == 10
```

A read-only closure value passes into a `mutating` parameter too (see [the passing table](#passing-closures-around)), so an existing `let`-bound callback keeps working:

```kestrel
public var log: Int64 = 0;

let record: (Int64) -> () = { (x) in log = log * 10 + x };
[1, 2, 3].iter().forEach(record);
[4].iter().forEach(record);          // still usable — the adapter didn't consume it
```

There is no exclusivity rule: two `mutating` closures over the same place are permitted.

## `any`: Closures That Outlive the Frame

An `any` closure owns snapshots of its captures in a **shared heap environment**. It is the kind that makes closure factories work. A plain `any` body only reads its captures (writing one is E603); write `any mutating` when the body updates its own state:

```kestrel
func makeCounter(start: Int64) -> any mutating () -> Int64 {
    var count = start;
    { () in count = count + 1; count }   // snapshots count; mutates its own copy
}

var next = makeCounter(10);   // an exclusive call needs a `var`
next();   // 11
next();   // 12
```

### Reference Semantics

An `any` closure is **Cloneable, not bitwise-Copyable**: duplicating a handle *shares* the environment rather than duplicating it. Copies of an `any mutating` closure see one another's mutations. This is the deliberate exception to Kestrel's value semantics, and the keyword marks it.

```kestrel
var next = makeCounter(10);
next();             // 11
var alias = next;   // shares the environment
alias();            // 12
next();             // 13 — one counter, two handles
```

### Storing Closures in Fields

An `any` field keeps a struct storable long-term, and the aggregate copy rules follow: the struct becomes Cloneable and copying it shares the handle.

```kestrel
struct Button {
    let onClick: any mutating () -> Int64
}

func makeButton() -> Button {
    var clicks = 0;
    Button(onClick: { clicks = clicks + 1; clicks })
}

var b = makeButton();     // callable long after makeButton returned
var b2 = b;               // struct copy shares (retains) the environment
(b.onClick)();            // 1
(b2.onClick)();           // 2 — the alias observes b's mutation
```

A field of *normal* kind is fine for short-lived helper structs, but it makes the whole struct frame-bound — it cannot be returned or stored beyond the frame.

### Cleanup and Cycles

Captures in an acyclic environment are dropped exactly once, at the last release — so a captured resource's `deinit` runs at a predictable point:

```kestrel
func makeReader() -> any () -> Int64 {
    let r = Res(id: 7);
    { r.peek() }         // `r` is moved into the environment
}
// when the last handle dies, `r.deinit` runs — exactly once
```

**Caveat:** the environment is refcounted, and refcounting does not collect strong cycles. A cycle of `any` closure environments leaks, and its captures are never deinitialized. Break such cycles explicitly until weak references exist.

## `consuming`: One-Shot Hand-Off

An `any consuming` closure owns its captures in a unique (unshared) environment. Calling it **consumes** it, so a second call is an ordinary use-after-move:

```kestrel
func runTwice(consuming f: any consuming () -> Int64) -> Int64 {
    let a = f();
    let b = f();   // ERROR[E500]: use of moved value 'f'
    a + b
}
```

Because it runs at most once, its body is the one place allowed to move captures *out* — E506 is lifted there. That makes it the kind for transferring a resource into a callback:

```kestrel
func transfer(consuming r: Res) { }
func onDone(consuming f: any consuming () -> ()) { f(); }

let file = Res(id: 3);
onDone({ () in transfer(file) });   // `file` moves in, then out — deinit runs exactly once
```

It owns everything it holds, so it may leave the frame:

```kestrel
func makeThunk(n: Int64) -> any consuming () -> Int64 {
    { n + 1 }
}

let t = makeThunk(41);
t();   // 42
```

`any consuming` closures are not Copyable — handing one around is a move — and an `any consuming` closure that is never called still drops its environment, dropping every capture exactly once.

## Capture-Free Closures Satisfy Every Kind

A closure with no captures — or a named function used as a value — is a bare function pointer. It has no environment, never allocates, satisfies **every** kind, and escapes freely.

```kestrel
func seven() -> Int64 { 7 }

func constant() -> () -> Int64 {
    { 42 }                                  // no captures: freely returnable
}

let cb: any () -> Int64 = { 7 };       // no allocation; null environment
var m:  mutating () -> Int64 = seven;
let c:  any consuming () -> Int64 = seven;
```

## Passing Closures Around

The expected type declares both how the callee may call the closure and what ownership it receives. A **literal** is built directly for the expected kind. For an existing closure **value**:

| have ↓ \ expected → | normal | `mutating` | `any consuming` | `any` | `any mutating` |
|---|---|---|---|---|---|
| normal | ✓ | ✓ | ✗ a frame view is not owned | ✗ frame-bound | ✗ frame-bound |
| `mutating` | ✗ | ✓ | ✗ a frame view is not owned | ✗ frame-bound | ✗ frame-bound |
| `any consuming` | ✗ | ✗ | ✓ | ✗ one-shot | ✗ one-shot |
| `any` | ✓ | ✓ | ✓ | ✓ | ✓ |
| `any mutating` | ✗ exclusive calls | ✓ | ✓ | ✗ exclusive calls | ✓ |

A rejected cell is **E624**, with a note naming the property the source cannot supply. The two you are most likely to hit:

```kestrel
func store(f: any () -> Int64) { }

var x: Int64 = 1;
let view = { x };
store(view);
// error[E624]: closure kind mismatch: expected an 'any' closure, found a normal closure
//            = a frame-view closure is frame-bound and can never be boxed into an 'any' slot
```

```kestrel
func callTwice(f: (Int64) -> ()) { f(1); f(2); }

var bump: mutating (Int64) -> () = { total = total + it; };
callTwice(bump);   // error[E624] — weakening an exclusive-call value to a shared slot
```

The fix in both cases is usually to write the literal directly against the expected type instead of routing it through a `let`:

```kestrel
store({ x });   // OK — built as an owning literal, snapshotting x
```

An owning literal also refuses to launder frame-bound state into owned storage: capturing a ref binding (`let r = &x;`) in an `any` or `consuming` literal is E624. Copy the referenced value into a `let` first and capture that.

A conversion never recompiles the body or grants it new capture powers. Normal → `mutating` is an exclusive-call adapter over the same frame views, and `any` → normal lends the callee the shared environment for the call:

```kestrel
func callNormal(f: () -> Int64) -> Int64 { f() }
func callMut(mutating f: mutating () -> Int64) -> Int64 { f() }
func makeConst(k: Int64) -> any () -> Int64 { { k } }

let k = makeConst(5);     // any () -> Int64
callNormal(k);            // 5
var next = makeCounter(0);
callMut(next);            // 1 — the callee drives the same shared environment
next();                   // 2 — the caller's handle still sees it
```

### Kind and Access Mode Must Agree

The kind also dictates the parameter access mode needed to call it: a `mutating`-kind parameter must be declared `mutating`, and a `consuming`-kind parameter `consuming`. A mismatch is **E625**:

```kestrel
func each(action: mutating (Int64) -> ()) { }
// error[E625]: a 'mutating' closure parameter must have the 'mutating' access mode

func each(mutating action: mutating (Int64) -> ()) { }   // OK
```

The two keywords sit next to each other in the `consuming` case — the first is the parameter's access mode, the second is the closure's kind:

```kestrel
func onDone(consuming f: any consuming () -> ()) { f(); }
//          ^^^^^^^^^    ^^^^^^^^^
//          access mode  closure kind
```

## Generic Closures: `some` and the Callable Protocols

Every function type, and any type you write yourself, can be called through three protocols in `std.core`. Each one is weaker than the one below it:

| Protocol | Requirement | Callee may |
|---|---|---|
| `ConsumingCallable` | `consuming func callOnce(args: Args) -> Result` | call once |
| `MutatingCallable: ConsumingCallable` | `mutating func callMutating(args: Args) -> Result` | call repeatedly, mutating state |
| `Callable: MutatingCallable` | `func call(args: Args) -> Result` | call repeatedly, shared |

`Args` is the argument tuple (`(Int64,)`, `(Int64, Int64)`, `()`), and `Result` is the return type. The stronger protocols supply the weaker requirements by default, so a type only writes the strongest call it supports.

`some (A) -> R` in a parameter is sugar for a generic bounded by those protocols:

| You write | Means |
|---|---|
| `f: some (A) -> R` | `F: Callable` where `F.Args == (A,)`, `F.Result == R` |
| `mutating f: some mutating (A) -> R` | `F: MutatingCallable`, same `Args`/`Result` |
| `consuming f: some consuming (A) -> R` | `F: ConsumingCallable`, same `Args`/`Result` |

The same bound can be written in a where clause: `where F: (Int64) -> Int64`.

A `some` parameter accepts a named function, a closure literal, an `any` closure, or a user type that conforms by hand, and `f(x)` calls it through the protocol:

```kestrel
func apply(f: some (Int64) -> Int64, x: Int64) -> Int64 { f(x) }

func inc(x: Int64) -> Int64 { x + 1 }
let k = 10;
apply(inc, 1);                          // 2
apply({ it * k }, 1);                   // 10
let g: any (Int64) -> Int64 = { it * k };
apply(g, 3);                            // 30

struct Adder { let base: Int64 }
extend Adder: Callable {
    type Args = (Int64,);
    type Result = Int64;
    public func call(args: (Int64,)) -> Int64 { self.base + args.0 }
}
apply(Adder(base: 5), 1);               // 6
Adder(base: 5)(1);                      // call syntax works on any conformer
```

A `some consuming` parameter is consumed by its first call. Calling it twice is **E500**, the same as for an `any consuming` value.

Unlike an ordinary generic parameter, a `some` closure bound does not require the argument to be `Static` or `Copyable`. That is what lets a closure that views the caller's frame, or an `any consuming` closure, be passed to it.

### Closure literals have their own type

A closure literal written where a `some` holder expects it gets a type of its own: a struct of its captures, with no box and no allocation. How it holds its captures depends on where it goes:

| Destination | Captures |
|---|---|
| a borrowed or `mutating` `some` parameter | by reference, like a view: writes reach the caller's variables |
| a `consuming` parameter (any calling tier) | by value: the callee may keep it, as the lazy iterator adapters do |
| a `some consuming` parameter | by value: the one call may move them out |
| a `some (A) -> R` return type | by value: the closure outlives the frame |

So a function can return a capturing closure without boxing it:

```kestrel
func makeCounter(start: Int64) -> some mutating () -> Int64 {
    var n = start;
    { n = n + 1; n }        // owns its own `n`
}

var a = makeCounter(10);
a();                        // 11
a();                        // 12
```

The lazy iterator adapters are generic over their closure the same way (`MapIterator[I, U, F]` with `F: mutating (I.Item) -> U`), so `xs.iter().map { it * k }` stores the literal unboxed and calls it statically. An adapter may also hold a function view (`map(as: view)`); it is then not `Static`, so it can be used locally but not erased into an `any` box or returned, since an `any` payload must be `Static`.

A `some` parameter that only reads its arguments spells them `&T` (`filter(where: some (&T) -> Bool)`, `sort(by: some (&T, &T) -> Bool)`): its `Args` lend each argument, so the caller keeps it. A closure literal's parameter there is a plain borrowed `T`, as in a named function. A function value fits too: a named function, a `(&T) -> R` view, or a `(T) -> R` view, which acts as `(&T) -> R` for that one call. The same goes for any mix of parameter conventions: a function value typed `(&T, mutating U, V) -> R` fills a `some (&T, mutating U, V) -> R` slot, and a named function's `mutating` parameters count as declared.

A returned `some` closure is move-only for now. A literal everywhere else (a `let`, a view parameter, an `any` slot) still builds a function value of the kind its expected type names, as described above.

## Parameter Conventions

A closure's *parameters* carry access modes just like a function's, and this axis is **independent of the closure's kind**. `(mutating T) -> R` says the callback mutates its argument; it says nothing about how the closure captures.

The convention may be written on the literal or inferred from the expected type — including a `let` annotation:

```kestrel
struct Counter { var n: Int64 }

func apply(mutating c: Counter, with f: (mutating Counter) -> Int64) -> Int64 {
    f(c)
}

let f: (mutating Counter) -> Int64 = { (x) in x.n = x.n + 3; x.n };
let g = f;                    // still normal kind: Copyable, `let`-bound

var c = Counter(n: 10);
apply(c, with: f);            // 13
apply(c, with: g);            // 16 — c.n is now 16
```

The convention can also be written explicitly on the literal:

```kestrel
apply(c, with: { (mutating x: Counter) in x.n = x.n + 3; x.n });
```

Conventions are checked contravariantly: a closure whose parameter is `mutating` cannot be passed where a plain (borrowing) parameter is expected. Only `mutating` is spellable inside a function type today — `consuming` parameter conventions in function types are not yet supported.

Closure parameters are immutable by default — assigning to one is an error (E200, the same error as any `let`):

```kestrel
let f: (Int64) -> Int64 = { (x) in
    x = 10;   // ERROR[E200]: cannot assign to immutable variable 'x'
    x
};
```

Use a local mutable variable instead:

```kestrel
let f: (Int64) -> Int64 = { (x) in
    var temp = x;
    temp = temp * 2;
    temp
};
```

## `return` Inside a Closure

`return` in a closure body returns **from the closure**, not from the enclosing function:

```kestrel
func callTwice(f: () -> Int64) -> Int64 { f() + f() }
func pick(n: Int64, f: (Int64) -> Int64) -> Int64 { f(n) }

callTwice({ return 5 });   // 10 — both calls run; the caller is not diverted

pick(3, { (x) in
    if x > 0 { return x * 10 };
    -1
});   // 30 — an early return plus a fallthrough tail, both closure-local
```

## Type Inference

Kestrel infers closure types from context. Type information flows from:

1. **The expected type** — function parameter, variable annotation, return type, field type
2. **The closure body** — the result type comes from the trailing expression

```kestrel
// Parameter types inferred from the expected type
let f: (Int64) -> Int64 = { (x) in x + 1 };

// Return type inferred from the body
let g: (Int64) -> Int64 = { (x: Int64) in x * 2 };

// Both inferred from the call site
func transform(x: Int64, f: (Int64) -> Int64) -> Int64 { f(x) }
transform(5, { (x) in x * 2 });

// ERROR[E105]: could not infer type — no context for `x`
let h = { (x) in x };
```

The expected type also supplies the **kind**. An expected normal type is never silently upgraded — if the body writes to a capture, you get E603 rather than an implicit `mutating`. Without any expected type, a read-only body infers normal, assignment through a capture infers `mutating`, and moving a capture out infers `any consuming`; `any` is never inferred, so the marker stays honest.

### Type Inference with `it`

`it`'s type comes from the expected function type:

```kestrel
func apply(f: (Int64) -> Int64, x: Int64) -> Int64 { f(x) }

apply({ it * 2 }, 21);   // `it` is Int64
```

## Closures as Values

### Stored in Variables

```kestrel
let f: (Int64) -> Int64 = { it * 2 };
f(21)  // 42
```

### Passed as Arguments

```kestrel
func apply(x: Int64, f: (Int64) -> Int64) -> Int64 { f(x) }

apply(10, { it + 1 })  // 11
```

### Returned from Functions

A capture-free closure returns at any kind. A **capturing** closure must be returned at an owning kind — write `any` (shared, multi-call) or `consuming` (unique, one-shot) in the return type:

```kestrel
func makeTripler() -> (Int64) -> Int64 {
    { (x) in x * 3 }            // OK: captures nothing
}

func makeMultiplier(n: Int64) -> any (Int64) -> Int64 {
    { (x) in x * n }            // OK: owned snapshot of `n`
}

func makeAdder(n: Int64) -> (Int64) -> Int64 {
    { it + n }                  // ERROR[E494]: captures local `n`, which does
                                //              not outlive the call
}
```

The E494 diagnostic tells you the fix directly:

> *a normal or `mutating` closure holds VIEWS into this frame, so it cannot leave it*
> *write a boxed kind in the expected/return type — `any (…) -> …` (shared environment, callable many times) or `any consuming (…) -> …` (unique environment, called once) — and the literal is rebuilt with owned captures*

The check is provenance-based, not syntactic, so laundering a view closure through a `let` binding is caught too:

```kestrel
func make() -> () -> Int64 {
    let n: Int64 = 41;
    let f: () -> Int64 = { () in n + 1 };
    f                            // ERROR[E494] — tracked through the binding
}
```

A struct field or enum payload can't hold a view closure at all (E626), so a view closure can't leave through one either; see [Stored in Structs](#stored-in-structs).

### Stored in Structs

A stored field holds an owning kind: `any` (shared, callable many times) or `any consuming` (called once). A normal or `mutating` function type in a field is E626, because a view closure would keep views into the frame that built the struct.

```kestrel
struct Handler {
    let action: any (Int64) -> Int64
}

let h = Handler(action: { it * 2 });
(h.action)(21)  // 42
```

Parentheses around the field access are required when calling: `(h.action)(arg)`.

### Stored in Enums

```kestrel
enum Action {
    case Transform(f: any (Int64) -> Int64)   // payloads follow the field rule (E626)
    case NoOp
}

let action = Action.Transform(f: { it * 2 });

match action {
    .Transform(f: f) => f(21),
    .NoOp => 0
}
```

### Generic Containers

```kestrel
struct Provider[T] {
    let provide: any () -> T
}

let p = Provider[Int64](provide: { 42 });
(p.provide)()  // 42
```

Kinds participate in type identity, so `Array[any () -> Int64]` and `Array[() -> Int64]` are different types, and a protocol requirement's kind must match its witness exactly:

```kestrel
protocol Runner {
    func runOnce(consuming f: any consuming () -> Int64) -> Int64
    func runEach(mutating f: mutating (Int64) -> ())
    func store(f: any () -> Int64) -> Int64
}
```

## Nested Closures

Closures can contain other closures. An inner closure may capture from the outer one, as long as it doesn't escape the frame it was created in:

```kestrel
func apply(f: () -> Int64) -> Int64 { f() }

// OK: the inner closure captures `x` but is only passed down
let f: (Int64) -> Int64 = { (x) in
    apply({ x + 1 })
};
```

Currying needs an owning inner kind, because the inner closure is *returned* out of the outer closure's frame:

```kestrel
// ERROR[E494]: the inner closure captures `x` and escapes the outer frame
let g: (Int64) -> (Int64) -> Int64 = { (x) in { (y) in x + y } };

// OK once the inner type owns its captures
func adderFactory(x: Int64) -> any (Int64) -> Int64 {
    { (y) in x + y }
}
```

An `any` closure's body may still build ordinary view closures — they are rooted in the *call's* frame, not the environment:

```kestrel
func makeAccumulator(start: Int64) -> any mutating (Int64) -> Int64 {
    var total = start;
    { (n) in
        let double = { n * 2 };      // nested view closure: this call's frame
        total = total + double();
        total
    }
}
```

### Nested `it` Shadowing

Each closure written without a parameter list has its own `it`; the innermost one wins, and hiding an outer `it` is warned about (E142):

```kestrel
func apply(f: (Int64) -> Int64) -> Int64 { f(5) }

let f: (Int64) -> Int64 = {
    let outer = it;           // outer closure's it
    apply({ it + outer })     // WARNING[E142]: inner closure's it is different
};
```

Name the parameter to make the intent explicit and silence the warning: `apply({ (x) in x + outer })`.

## Immediate Invocation

Closures can be invoked immediately where they're defined:

```kestrel
let x = { 42 }();                                    // 42
let sum = { (x: Int64, y: Int64) in x + y }(10, 20); // 30

let result = {
    let a = 10;
    let b = 20;
    a + b
}();   // 30 — a and b are not visible outside
```

## Type Checking

The compiler validates closure types against the expected type:

```kestrel
// ERROR[E601]: arity mismatch — too few parameters
let f: (Int64, Int64) -> Int64 = { (x) in x };

// ERROR[E601]: arity mismatch — too many parameters
let g: (Int64) -> Int64 = { (x, y) in x + y };

// ERROR: return type mismatch
let h: (Int64) -> String = { (x) in x * 2 };

// ERROR[E109]: parameter type mismatch (E602 is reserved and not implemented)
let i: (Int64) -> Int64 = { (x: String) in 42 };

// ERROR: closure assigned to non-function type
let j: Int64 = { 42 };
```

## Higher-Order Functions

### Composition

Composition builds a closure over its arguments and returns it, so both the parameters and the result are `any`:

```kestrel
func compose(
    f: any (Int64) -> Int64,
    g: any (Int64) -> Int64
) -> any (Int64) -> Int64 {
    { (x) in g(f(x)) }
}

let add10: any (Int64) -> Int64 = { it + 10 };
let double: any (Int64) -> Int64 = { it * 2 };
let composed = compose(add10, double);
composed(11)  // (11 + 10) * 2 = 42
```

### Apply Twice

A callback that is only *called*, never stored, stays normal:

```kestrel
func applyTwice(f: (Int64) -> Int64, x: Int64) -> Int64 {
    f(f(x))
}

applyTwice({ (x) in x + 10 }, 22)  // 42
```

That split is the stdlib's rule of thumb too: eager operations (`fold`, `sorted(by:)`, `any(where:)`, `find(where:)`) take normal closures; the lazy iterator adapters (`Iterator.map`, `filter`, `filterMap`, `scan`) take a generic closure and hold it inline, so a view fills them; builders that store the callback type-erased (`StringSlice.split(where:)`, `Slice.split(where:)`) take `any` ones.

## Common Patterns

### Factory Functions

```kestrel
func makeCounter(start: Int64) -> any mutating () -> Int64 {
    var count = start;
    { () in
        count = count + 1;
        count
    }
}

var next = makeCounter(0);
next();  // 1
next();  // 2
```

### Callbacks

```kestrel
struct Button {
    let onClick: any () -> ()
}

let button = Button(onClick: {
    println("Button clicked!");
});
```

### Configuration

```kestrel
struct Builder { var width: Int64; var height: Int64 }

func configure(mutating b: Builder, f: (mutating Builder) -> ()) {
    f(b);
}

var myBuilder = Builder(width: 0, height: 0);
configure(myBuilder) { (b) in
    b.width = 100;
    b.height = 200;
}
```

(A trailing closure fills an unlabeled parameter or a labeled closure-typed one, such as `Iterator.filter(where:)`: `filter { it > 0 }`.)

### Accumulating

```kestrel
var total: Int64 = 0;
[1, 2, 3, 4].iter().forEach { total = total + it };
```

### Resource Hand-Off

```kestrel
func onDone(consuming f: any consuming () -> ()) { f(); }

let file = openFile();
onDone({ () in close(file) });   // `file` moves into the closure, then out
```

## Grammar

```
closure ::= '{' closure_params? body '}'

closure_params ::= '(' param_list ')' 'in'
                 | '(' ')' 'in'

param_list ::= param (',' param)*

param ::= 'mutating'? identifier (':' type)?

body ::= statement* expression?
       | expression

fn_type ::= closure_kind? '(' param_types ')' '->' type
           | 'some' ('mutating' | 'consuming')? '(' param_types ')' '->' type

closure_kind ::= 'mutating' | 'any' ('mutating' | 'consuming')?

// Note: when no closure_params are given and the body uses `it`,
// the implicit single-parameter form is used.
```

### Syntax Notes

- No `in` keyword when there are no explicit parameters; empty `()` requires `in`
- Parameters can mix typed and untyped forms
- The body is a block that can contain statements and a trailing expression
- There is **no kind on the literal** — the kind comes from the expected type
- Parenthesizing a kinded function type preserves the kind: `(mutating () -> ())` is still the mutating kind
- There is no explicit return-type annotation syntax; the return type is inferred

## Diagnostics You May Hit

| Code | Meaning |
|---|---|
| [E203](../error-codes.md#e200e211--mutability-access-modes--assignment) | Calling a `mutating`-kind closure held in a `let` — calls are exclusive, so hold it in a `var` |
| [E494](../error-codes.md#e480e499--references--escape-checking) | A view-kind closure (or a value carrying one) would leave its frame — use `any` / `consuming` |
| [E500](../error-codes.md#e500e507--moves--ownership) | Use after an owning capture moved a non-`Copyable`; also a second call of an `any consuming` closure |
| [E503](../error-codes.md#e500e507--moves--ownership) | Owning capture of a non-`Copyable` value the frame only borrows |
| [E506](../error-codes.md#e500e507--moves--ownership) | Moving a capture out of a normal / `mutating` / `any` body (lifted in `consuming`) |
| [E507](../error-codes.md#e500e507--moves--ownership) | The freeze rule: destroying a viewed place, or letting a view outlive it |
| [E108](../error-codes.md#e100e141--type-checking-names-parameters--literals) | `it` used where the expected arity isn't 1 — caught by the solver (the E600 descriptor is reserved and never fires) |
| [E601](../error-codes.md#e600e614-e623--closures-externs--declaration-shape) | Closure parameter count doesn't match the expected type |

| [E603](../error-codes.md#e600e614-e623--closures-externs--declaration-shape) | Assigning to a capture in a normal body — the note points at `mutating` |
| [E604](../error-codes.md#e600e614-e623--closures-externs--declaration-shape) | Assigning to a closure parameter (in practice the general E200 fires first) |
| [E606](../error-codes.md#e600e614-e623--closures-externs--declaration-shape) | Could not infer a closure parameter type — add an annotation or context (only when inference reported nothing else; usually you see E105) |
| [E624](../error-codes.md#e624e625--closure-kinds) | Passing-table rejection; also an owning capture of a frame-provenance value |
| [E625](../error-codes.md#e624e625--closure-kinds) | A `mutating` / `consuming`-kind parameter declared with the wrong access mode |

## Limitations

- **Recursive closures** (`let f = { ... f(...) ... }`) are not expressible — the binding is not in scope inside its own initializer. Use a named function.
- **No capture lists.** There is no Swift-style `[x]` capture list and no kind-on-literal syntax; the expected type is the only control.
- **No explicit return-type annotation** on a literal.
- **`consuming` parameter conventions inside function types** (`(consuming T) -> R`) are not yet supported; only `mutating` is.
- **Nested-closure captures widen** to the whole enclosing local rather than the narrowest place, which makes the freeze rule coarser inside nested closures.
- **Strong cycles between `any` environments leak** — refcounting does not collect them, and the captures are never deinitialized.

## See Also

- [Closures and Capture](../memory-model/closures.md) — the memory-model view: capture modes, drop order, provenance, the full diagnostics table
- [Closure Semantics](../design/closures.md) — the design document behind the four kinds
- [Functions](functions.md) — parameter access modes (`mutating` / `consuming`) and function types
- [References](references.md) — `&T`, provenance, and the escape rule that view closures share
