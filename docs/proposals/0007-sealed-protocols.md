# 0007: Sealed Protocols

- **Status:** Draft
- **Target release:** 0.21
- **Author:** jkpdino
- **Tracking issue / PR:** [#327](https://github.com/kestrellang/kestrel/issues/327)
- **Related:** [0008: TypeId](0008-typeid.md)

## Summary

A protocol marked `sealed` can only be conformed to inside the module that
declares it. Because the compiler then knows every conforming type, a `match`
over `any P` that has an `is` arm for each of them is exhaustive and needs no
`_` arm. Adding a new conformer makes every such `match` that misses it a
compile error, the same way adding an enum case does.

## Motivation

There are two ways to model "one of a fixed set of shapes" today, and each
gives up something.

An enum is closed, so `match` is exhaustive. But the cases can't have their
own methods or conformances, and every operation is one big `match`:

```kestrel
enum Shape {
    case Circle(r: Int64)
    case Rect(w: Int64, h: Int64)
}
```

A protocol lets each type carry its own methods, fields and conformances, and
`any Shape` holds any of them. But the set of conformers is open, so a `match`
can never be exhaustive. Every `match` needs a `_` arm, even when the author
knows it can't be reached:

```kestrel
protocol Shape { func area() -> Int64 }
struct Circle: Shape { ... }
struct Rect: Shape { ... }

func describe(s: any Shape) -> String {
    match s {
        c is Circle => "circle of radius \(c.r)",
        r is Rect => "\(r.w) by \(r.h) rectangle",
        _ => fatalError("unreachable"),   // required today
    }
}
```

When a `Triangle` is added later, `describe` still compiles and fails at run
time. The `_` arm hides exactly the mistake exhaustiveness checking exists to
catch.

This comes up for syntax trees, events, messages between parts of a program,
and error types. Each is a closed family of types that also want their own
methods.

## Design

### For users

Write `sealed` before `protocol`:

```kestrel
public sealed protocol Shape {
    func area() -> Int64
}

public struct Circle: Shape {
    public var r: Int64
    public func area() -> Int64 { 3 * self.r * self.r }
}

public struct Rect: Shape {
    public var w: Int64
    public var h: Int64
    public func area() -> Int64 { self.w * self.h }
}

func describe(s: any Shape) -> String {
    match s {
        c is Circle => "circle of radius \(c.r)",
        r is Rect => "\(r.w) by \(r.h) rectangle",
    }
}
```

Adding `struct Triangle: Shape` now makes `describe` fail to compile:

```text
error[E305]: non-exhaustive match: 'is Triangle' is not covered
```

Code in another module can use `Shape`, store `any Shape`, call its
requirements and match on it. It can't add a conformer:

```kestrel
module app
import geometry.(Shape)

struct Hexagon {}
extend Hexagon: Shape { ... }   // error: 'Shape' is sealed
```

### Detailed rules

#### Which conformances are allowed

- **Where:** every conformance to a sealed protocol, inline (`struct C: P`)
  or in an extension (`extend C: P`), must be written in the same top-level
  module as the protocol. That is the boundary `internal` already uses, so
  submodules and every file of the module may add conformers.
- **Refining protocols:** a protocol that refines a sealed protocol
  (`protocol Round: Shape`) must also be declared in that module. Otherwise a
  type outside could conform to `Round` and so to `Shape`. A conformer of
  `Round` counts as a conformer of `Shape`. The refining protocol itself may
  be sealed or not; that only decides who can conform to it.
- **Visibility is separate:** `sealed` controls who can conform, not who can
  see the protocol. A `public sealed protocol` can be used everywhere.
- **Requirements are unchanged:** a sealed protocol declares methods,
  properties, associated types and defaults like any other protocol.

#### Exhaustive matching

A `match` on an existential whose protocol is sealed is exhaustive when its
arms cover every conformer. The set it must cover is:

- **For `any P`:** every type that conforms to `P`, directly or through a
  refining protocol.
- **For `any P and Q`:** the conformers of the sealed protocol, minus those
  that can never conform to `Q`. "Can never conform" is the test that the
  E149 warning already uses, so a conformer drops out only when no module
  could ever add the conformance. When more than one protocol in the
  composition is sealed, a type has to be in every set.
- **Any box:** `any P`, `any[CowBox] P` and `any[OwnedBox] P` all match the
  same way.
- **Struct patterns count:** `is Rect { w, .. }` covers `Rect` when the inner
  pattern is irrefutable, as it would for a plain struct.
- **Guards don't count:** an arm with an `if` guard covers nothing, as today.

The error lists every missing conformer, so it reads as a to-do list.
A `_` arm after every conformer is covered is unreachable (warning E306), as
it is for an enum.

#### Generic conformers

A generic type can conform: `struct Tagged[T]: Shape`. An `is` pattern names
one instantiation (`is Tagged[Int64]`), and the set of instantiations is
open. So a generic conformer can only be covered by a `_` arm, and the error
says so:

```text
error[E305]: non-exhaustive match: 'Tagged[T]' is generic, so 'is' arms cannot cover it; add a '_' arm
```

The same holds for a conditional conformance (`extend Array: Shape where
T: Shape`). A future `is Tagged[_]` pattern would close this gap (see
[Future directions](#future-directions)).

#### Conformers you can't see

A conformer that isn't visible at the `match` (an `internal` type matched
from another module) can't be named in an `is` arm. Such a match is only
exhaustive with a `_` arm, and the error says how many conformers are hidden:

```text
error[E305]: non-exhaustive match: 2 conformers of 'Shape' are not visible here; add a '_' arm
```

This lets a library seal a protocol, keep some conformers private, and still
match exhaustively inside its own module.

#### The existential itself

`any P` conforms to `P` when every requirement can be called through it (see
[existentials](../language/existentials.md)). For a sealed protocol that
would make `any[OwnedBox] Shape` a conformer of `Shape`, so generic code could
box it into an `any Shape` that none of the `is` arms match. This proposal
does not give `any P` that conformance when `P` is sealed: passing `any Shape`
where `T: Shape` is needed is E146, with the reason `'Shape' is sealed`. Match
it first, or write the generic function over `any Shape`. See
[Open questions](#open-questions) for loosening this.

#### `is`, `as?` and generics

Nothing else changes. `x is Circle` and `x as? Circle` work as before, and an
`is` test on a generic parameter is still E152. A `some Shape` value has a
type known at compile time, so there is nothing to match.

#### Keyword

`sealed` is a modifier only directly before `protocol`. It stays usable as a
name everywhere else.

### Errors

| Condition | Message |
| --- | --- |
| A conformance outside the protocol's module | cannot conform '{type}' to '{P}': '{P}' is sealed, so only module '{module}' can add conformers |
| A protocol refining a sealed protocol outside its module | protocol '{Q}' cannot refine '{P}': '{P}' is sealed, so only module '{module}' can refine it |
| An existential of a sealed protocol used where `T: P` is needed | E146, with the reason `'{P}' is sealed` |
| `sealed` on anything but a protocol | 'sealed' can only be applied to a protocol |
| A missing conformer | E305 non-exhaustive match: '{is T}' is not covered (one line per missing conformer) |
| A generic conformer | E305 non-exhaustive match: '{T}' is generic, so 'is' arms cannot cover it; add a '_' arm |
| Hidden conformers | E305 non-exhaustive match: {n} conformers of '{P}' are not visible here; add a '_' arm |

The first two get new codes from the declarations range.

## Implementation notes

- **Parser and AST:** a `sealed` modifier on protocol declarations, stored as
  a flag on the protocol entity.
- **Conformance checking:** where a conformance is recorded, compare the
  conforming declaration's top-level module with the protocol's. The same
  check runs on protocol inheritance clauses.
- **Conformer set:** a query that returns a sealed protocol's conformers,
  computed from the conformances of its own module. Since every conformer is
  in that module, the result for a module only changes when that module
  changes, which keeps downstream modules' incremental builds unaffected
  unless the sealed module's conformer list changes.
- **Exhaustiveness:** the pattern checker already models `is T` as a
  constructor of the existential and treats the constructor set as open. For
  a sealed protocol it gets a finite set from the conformer query, the way an
  enum supplies its cases. Missing-case reporting already exists.
- **Codegen:** unchanged. A `match` still tests function-table addresses one
  arm at a time. The fall-through after the last arm becomes an unreachable
  trap, as for an exhaustive enum `match`.

## Compatibility

`sealed` is a contextual modifier, so nothing that compiles today changes.
Sealing an existing protocol breaks only code outside its module that
conforms to it, which is the point.

Adding a conformer to a `public sealed protocol` is a source-breaking change
for every other module that matches on it without a `_` arm, the same as
adding a case to a public enum. Libraries that want to keep adding
conformers can leave a `_` arm in their documentation examples, or not seal.

## Alternatives considered

- **Use an enum whose cases wrap structs** (`case Circle(Circle)`). This works
  today and is exhaustive, but each operation is a `match` that unwraps and
  forwards, and the enum can't be used where a `T: Shape` bound is needed. A
  sealed protocol gives each type its own methods and keeps the protocol.
- **A list of permitted conformers** (`sealed protocol Shape permits Circle,
  Rect`), as Java does. It makes the set visible in one place, but every new
  conformer edits two declarations, and the compiler can already compute the
  list. A tool such as the language server can show it instead.
- **Same file instead of same module,** as Scala 2 does. Simpler to check,
  but it forces every conformer of a large family, such as a syntax tree,
  into one file.
- **The private-supertrait pattern,** as Rust code does it. It already works
  in Kestrel for preventing outside conformances, but it gives no
  exhaustiveness, which is the main reason to seal.
- **Seal by default.** Protocols are mostly extension points, and closing
  them by default would break retroactive conformance.

## Prior art

| Language | What we take | What we avoid |
| --- | --- | --- |
| Kotlin `sealed interface` | Module-wide boundary, exhaustive `when` | Subclass hierarchies |
| Java `sealed ... permits` | Exhaustive `switch` over a closed set | A separate list of permitted types |
| Scala 3 `sealed trait` | Exhaustiveness with a warning per missing type | The same-file rule |
| Swift enums and `@frozen` | A new case breaks exhaustive matches | Keeping open and frozen as separate concepts |
| Rust sealed traits | Preventing outside impls | Needing a pattern for it, with no exhaustiveness |

## Open questions

- **Should `any P` conform to a sealed `P`?** This draft says no, so generic
  code can't nest an existential inside another one that no arm matches.
  Recommended answer: keep it off for 0.21. Turning it on later doesn't break
  any code, but turning it off would. If it's needed, the boxing conversion
  can look through an existential of the same protocol and box its payload
  instead.
- **Should a conformer outside the module be allowed with an explicit opt
  in,** for test doubles? Recommended answer: no. Tests that live in the
  module, which [0001](0001-basic-tests.md) allows, can already add one.
- **Should a missing conformer be an error or a warning?** Enums make it an
  error. Recommended answer: an error, for the same reasons.

## Future directions

- **`is Tagged[_]` patterns** that cover every instantiation of a generic
  conformer, so generic conformers can be matched exhaustively too.
- **Sealed protocols as closed sums in layout:** since every conformer is
  known, a future `enum`-like box could store `any Shape` inline at the size
  of the largest conformer, with no heap allocation.
- **Listing conformers** in the language server and `kestrel-doc`, so the
  closed set is visible where the protocol is documented.
