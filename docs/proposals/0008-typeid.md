# 0008: TypeId

- **Status:** Draft
- **Target release:** 0.21
- **Author:** jkpdino
- **Tracking issue / PR:** [#328](https://github.com/kestrellang/kestrel/issues/328)
- **Related:** [0007: Sealed Protocols](0007-sealed-protocols.md)

## Summary

The standard library gets `TypeId`, a small value that identifies a type at
run time. `TypeId.of[T]()` gives the id of a type, and `TypeId.of(x)` gives
the id of what a value really is, which for an existential is its payload's
type. Two ids are equal exactly when the types are the same. `TypeId` is
`Hashable`, so it can key a `Dictionary`.

## Motivation

`x is Circle` and `x as? Circle` already compare type identity at run time,
but that identity can't be stored, compared between two values or used as a
key. Several common jobs need it.

**Registries keyed by type.** A plugin host, a dependency container or an
entity-component store keeps one entry per type:

```kestrel
// Today: a string key the author must keep in sync by hand
var services: Dictionary[String, any Service] = [:];
services["Logger"] = ConsoleLogger();
```

A typo or a renamed type breaks the lookup silently, and two types with the
same name in different modules collide.

**Comparing two existentials.** `Equatable` can't be called through
`any P`, because `==` takes `Self`. To compare two `any Shape` values you
first need to know whether they hold the same type, and today the only way is
an `is` chain that lists every type:

```kestrel
func sameKind(a: any Shape, b: any Shape) -> Bool {
    (a is Circle and b is Circle) or (a is Rect and b is Rect)   // and so on
}
```

**Branching on a generic parameter.** `is` on a generic parameter is E152,
so generic code can't take a fast path for a type it knows, such as
`UInt8` in a byte buffer.

## Design

### For users

```kestrel
let a = TypeId.of[Circle]();
let b = TypeId.of[Rect]();
a == b                                   // false

let s: any Shape = Circle(r: 1);
TypeId.of(s) == TypeId.of[Circle]()      // true: the payload is a Circle
TypeId.of[any Shape]() == TypeId.of(s)   // false: that's the existential type
```

A registry keyed by type:

```kestrel
struct Services {
    var byType: Dictionary[TypeId, any Service] = [:]

    mutating func register(service: any Service) {
        self.byType[TypeId.of(service)] = service;
    }

    func lookup[T]() -> Optional[&T] where T: Service {
        guard let .Some(s) = self.byType[TypeId.of[T]()] else { return .None }
        s as? T
    }
}
```

Comparing two existentials:

```kestrel
func sameKind(a: any Shape, b: any Shape) -> Bool {
    TypeId.of(a) == TypeId.of(b)
}
```

A fast path in generic code:

```kestrel
func fill[T](mutating buffer: Buffer[T], value: T) where T: Copyable {
    if TypeId.of[T]() == TypeId.of[UInt8]() {
        // memset path
    }
    ...
}
```

### Detailed rules

#### The API

```kestrel
module std.core

public struct TypeId: Hashable, Comparable, Copyable, Formattable {
    /// The id of `T` itself.
    public static func of[T]() -> TypeId where T: not Copyable, T: not Static

    /// The id of what `value` holds: its payload's type if it is an
    /// existential, otherwise its own type.
    public static func of[T](value: T) -> TypeId where T: not Copyable, T: not Static
}
```

- **Borrowing:** `of(value)` borrows its argument, like any parameter
  without a mode, so it never copies or moves the value.
- **Which types:** every sized type has an id: structs, enums, tuples,
  function types, existentials (`any P` is a type of its own) and generic
  instantiations. `T: not Copyable, T: not Static` lifts the default bounds
  so move-only and reference-bearing types are included. A raw unsized type
  has no spelling, so it can't be named.
- **Same type, same id:** a type alias has its alias target's id.
  `Array[Int64]` and `Array[Int32]` differ. Associated types are resolved
  first, so `T.Item` with `Item = Int64` has `Int64`'s id. `any P` and
  `any[OwnedBox] P` are different types, so their ids differ. The order of a
  composition doesn't matter: `any P and Q` and `any Q and P` share an id. Each closure
  literal has an anonymous type of its own.
- **Of a type vs of a value:** `TypeId.of[T]()` is decided at compile time.
  `TypeId.of(x)` reads the payload's type out of an existential's function
  table at run time, and for any other value is the same as
  `TypeId.of[T]()`. Kestrel has no subclassing, so an existential is the only
  place where a value's type is not the type it is declared with. It looks
  through one level: the payload of an existential is never itself unwrapped
  further.
- **In generic code:** generic functions are compiled once per set of type
  arguments, so `TypeId.of[T]()` is a constant in each copy. With
  `T = any Shape`, `TypeId.of[T]()` is the id of `any Shape` and
  `TypeId.of(t)` is the id of the payload.
- **Agreement with `is`:** for an existential `x`, `x is C` is true exactly
  when `TypeId.of(x) == TypeId.of[C]()`. `is` and `as?` keep comparing
  function-table addresses, which is one pointer comparison, and don't go
  through `TypeId`.
- **Order:** `Comparable` gives a total order so ids can be sorted or used
  in a `SortedDictionary`. The order is arbitrary and can change between
  compiler versions; don't depend on it.
- **Formatting:** an id prints as `TypeId(0x…)`, its hash in hex. It doesn't
  carry the type's name (see [Open questions](#open-questions)).

#### Stability

An id is the same in every part of one program, including across modules
and across static libraries built by the same compiler. It is not promised
to be the same across compiler versions, so it must not be written to a file
or sent over a network. Persist a name you choose instead.

### Errors

`TypeId` adds no new diagnostics. Its functions are ordinary generic
functions, so a wrong use reports the usual type errors.

## Implementation notes

- **Representation:** a 128-bit hash of the type's canonical mangled name,
  the same name codegen already builds for symbols. The hash is computed at
  compile time, so `TypeId.of[T]()` is a constant and needs no runtime
  registry or startup work. At 128 bits a collision is not a practical
  concern for any program size.
- **Intrinsics:** `TypeId.of[T]()` is one intrinsic, `lang.typeid[T]()`, next
  to the existing `lang.sizeof[T]()`. `TypeId.of(value)` is a second,
  `lang.typeid_val`, which reads the function table for an existential and
  folds to the constant otherwise, like `lang.sizeof_val`.
- **Function tables:** each existential function table gains one field, the
  payload's `TypeId`, beside its drop, size, alignment and clone. That's 16
  bytes per table.
- **Incremental compilation:** the id depends only on the type's mangled
  name, so computing it in one module never needs another module's output.

## Compatibility

`TypeId` is a new std type, so nothing that compiles today changes, except
code that declares its own `TypeId` in a module that also sees std's; the
local one wins, as with any std name.

The hash itself is not part of the stable surface. Equality, hashing and
"same type, same id" are.

## Alternatives considered

- **The address of a per-type descriptor,** as Swift's metadata pointers
  are. Equality is one comparison and the name could live next to it, but
  every module that mentions a type needs the same symbol, which needs the
  linker to merge duplicates and breaks across dynamic libraries. A hash
  needs none of that.
- **Reuse the function-table address `is` compares.** It's free, but there is
  one table per box, payload type and protocol, so `any Shape` and
  `any Named` holding the same `Circle` would have different ids, and a type
  that is never boxed has no table at all.
- **A 64-bit hash.** Half the size, but collisions become plausible in large
  programs, which is why Rust moved from 64 to 128 bits.
- **A metatype value** (`Circle.self`, `T.Type`), as Swift has. It does more:
  it can call static members and initializers. It's also a much bigger
  feature, and the reflection work planned for 2.0 is the place to design
  it. `TypeId` answers only "which type", and a metatype can expose one later.
- **Only `TypeId.of[T]()`, with existentials getting a `typeId` member.**
  A member on `any P` would be found before the protocol's own members and
  could clash with a requirement named `typeId`. A static function keeps the
  existential's namespace clean.

## Prior art

| Language | What we take | What we avoid |
| --- | --- | --- |
| Rust `TypeId::of`, `Any::type_id` | A 128-bit hash, `Hash` and `Ord`, no stability across compilers | Requiring `'static` |
| Swift `ObjectIdentifier(T.self)`, `type(of:)` | Separate "of a type" and "of a value" | A full metatype system for this one job |
| C++ `typeid`, `std::type_index` | Hashable, comparable identity | Comparing names at run time across libraries |
| Go `reflect.TypeOf` | — | Pulling in reflection to compare types |

## Open questions

- **Should `TypeId` carry the type's name?** A name helps debugging and
  error messages. Recommended answer: not in `TypeId`, so it stays a 16-byte
  constant. Add a separate `typeName[T]() -> String` later, which can share
  the formatting that [0002](0002-assert.md) needs for `<Cart value>`.
- **Should `TypeId.of(value)` look through nested existentials?**
  Recommended answer: no. One level matches what `is` does, and a nested
  existential is rare.
- **Should ids match between a program and a dynamic library it loads?**
  With a hash of the mangled name they will, as long as both were built by
  the same compiler. Recommended answer: promise only that, and nothing
  across compiler versions.

## Future directions

- **`as?` from a generic parameter.** With `TypeId`, `t as? Int64` on a
  generic `T` could be a compile-time comparison of two constants, which
  would lift part of E152.
- **An `Any` protocol** that every type conforms to, so `any Any` can hold
  any value and recover it with `as?`, as Rust's `Any` does.
- **Metatypes and reflection** in 2.0, which can expose a `TypeId` for every
  type they describe.
