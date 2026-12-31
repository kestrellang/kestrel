# Protocols

Protocols define a set of requirements (methods, properties, and associated types) that a type must fulfill to conform to the protocol. They enable polymorphism and generic programming in Kestrel.

## On this page

- [Declaration Syntax](#declaration-syntax)
- [Method Requirements](#method-requirements)
- [Associated Types](#associated-types)
- [Generic Protocols](#generic-protocols)
- [Protocol Inheritance](#protocol-inheritance)
- [Conformance](#conformance)
- [Extensions](#extensions)
- [Protocol Extensions](#protocol-extensions)
- [Built-in Protocols](#built-in-protocols)
- [The Self Type](#the-self-type)
- [Validation Rules](#validation-rules)
- [Type-Directed Conformance](#type-directed-conformance)
- [Errors](#errors)
- [Grammar](#grammar)
- [Examples](#examples)
- [Best Practices](#best-practices)
- [See Also](#see-also)

## Declaration Syntax

### Basic Protocol

```kestrel
protocol Drawable {
    func draw()
}
```

### Protocol with Methods

```kestrel
protocol Ordered {
    func lessThan(other: Self) -> Bool
    func greaterThan(other: Self) -> Bool
    func same(as other: Self) -> Bool
}
```

### Public Protocol

```kestrel
public protocol Named {
    func name() -> String
}
```

### Empty (Marker) Protocol

```kestrel
protocol Marker { }
```

## Method Requirements

Protocols can require instance methods, static methods, and initializers.

### Instance Methods

Instance methods are declared without the `self` parameter (like all methods in Kestrel):

```kestrel
protocol Identified {
    func id() -> Int64
}
```

### Receiver Kinds

Methods can specify different receiver kinds:

```kestrel
protocol Counter {
    // Borrowing (default) - read-only access to self
    func value() -> Int

    // Mutating - can modify self
    mutating func increment()

    // Consuming - takes ownership of self
    consuming func dispose()
}
```

### Static Methods

```kestrel
protocol Factory {
    static func create() -> Self
}
```

### Initializers

```kestrel
protocol ExpressibleByIntLiteral {
    init(intLiteral value: lang.i64)
}
```

### Labeled Parameters

Method requirements can use labeled parameters:

```kestrel
protocol Greetable {
    func greet(with name: String)
}

// Implementation must match labels exactly
struct Person: Greetable {
    func greet(with name: String) { }
}
```

### Sugar-Only Requirements

A requirement that exists for a piece of syntax can be marked `@sugarOnly`. Conformers still implement it, but outside the protocol's module the only way to reach it is the syntax:

```kestrel
// lang/std/core/assign.ks
public protocol RemainderAssign[Other = Self] {
    @sugarOnly
    @builtin(.RemainderAssignMethod)
    mutating func remainderAssign(other: Other)
}

var a = 7;
a %= 3;                // OK: the syntax
a.remainderAssign(3);  // error E115: 'remainderAssign' can only be used through its syntax
```

The rule covers the requirement itself (`t.remainderAssign(3)` on `T: RemainderAssign`) and every type's implementation of it (`Int64.remainderAssign`). Three places may still call it by name:

- code in the protocol's own module;
- code in the module that wrote the implementation, so your own types keep calling their own methods and inits;
- the body of another sugar-only implementation, so a type's `init(stringLiteral:length:)` can build its `String` field with `String(stringLiteral:length:)`.

The standard library marks its operator, compound-assignment, comparison, range, `try`, `?.`/`??`/`!`, literal, pattern, interpolation and indexing hooks this way. Hooks that read well as methods stay public: `add`, `subtract`, `multiply`, `divide`, `modulo`, `negate`, `isEqual`, `compare`, `clone`, `next`, `iter`, and `Indirection.value` (the explicit way past auto-deref).

### Existential-Only Defaults

A default in `extend P` marked `@existentialOnly` is used only by `any P`, for a requirement its function table can't hold (a generic one, say). Conforming types don't inherit it and must still implement the requirement. See [Existential-only defaults](existentials.md#existential-only-defaults).

## Associated Types

Protocols can define associated types that conforming types must specify:

```kestrel
protocol Iterator {
    type Item
    func next() -> Item
}

struct Counter: Iterator {
    type Item = Int
    func next() -> Int { 0 }
}
```

### Associated Types with Defaults

```kestrel
protocol Parser {
    type Output = String
}
```

### Associated Types with Bounds

```kestrel
protocol Container {
    type Element: Equatable
    func contains(element: Element) -> Bool
}
```

### Same-Named Associated Types From Two Protocols

When one type conforms to two protocols that each declare an associated type
with the same name, name the protocol in the binding: `type Protocol.Name = T`.
One extension can then conform to both. The operator protocols are the common
case, since `Addable`, `Subtractable` and the rest each declare `Output`:

```kestrel
struct Stamp { let v: Int64 }
struct Span { let v: Int64 }

extend Stamp: Addable[Span], Subtractable[Stamp] {
    type Addable.Output = Stamp        // Stamp + Span -> Stamp
    type Subtractable.Output = Span    // Stamp - Stamp -> Span
    consuming func add(consuming other: Span) -> Stamp { Stamp(v: self.v + other.v) }
    consuming func subtract(consuming other: Stamp) -> Span { Span(v: self.v - other.v) }
}
```

An unqualified `type Output = T` is fine when only one of the type's
protocols declares `Output`.

The same qualified name works in a `where` clause, on a generic function or
on a protocol. It picks one of several same-named associated types:

```kestrel
func addThenSubtract[T](a: T, b: T, c: T) -> T
    where T: Addable, T: Subtractable, T: Copyable,
          T.Addable.Output = T, T.Subtractable.Output = T {
    a + b - c
}

// Every conformer must bind each `Output` to itself (E410 otherwise), and
// generic code bound by `Arithmetic` gets `T` back from `+` and `-`.
protocol Arithmetic: Addable, Subtractable
    where Self.Addable.Output = Self, Self.Subtractable.Output = Self {}
```

The standard library's `Numeric`, `Integer` and `FloatingPoint` protocols are
built this way.

### Using Self in Associated Types

```kestrel
protocol Collection {
    type Element
    func getAll() -> [Element]
}
```

## Generic Protocols

Protocols can have type parameters:

```kestrel
protocol Container[T] {
    func add(item: T)
    func read() -> T
}

struct Box[T]: Container[T] {
    var value: T

    func add(item: T) { self.value = item }
    func read() -> T { self.value }
}
```

### Multiple Type Parameters

```kestrel
protocol Mapping[K, V] {
    func get(key: K) -> V
    func set(key: K, value: V)
}
```

### Generic Protocols with Defaults

```kestrel
protocol Scalable[By = Self] {
    func scaled(by factor: By) -> Self
}

struct Number: Scalable {               // By = Number
    func scaled(by factor: Number) -> Number { ... }
}
```

## Protocol Inheritance

Protocols can inherit from other protocols:

```kestrel
protocol Drawable { }

protocol Shape: Drawable {
    func area() -> Int
}
```

### Multiple Inheritance

```kestrel
protocol Drawable { }
protocol Clickable { }

protocol Widget: Drawable, Clickable { }
```

### Inherited Methods

Types conforming to a child protocol must implement all methods from both the child and parent protocols:

```kestrel
protocol Drawable {
    func draw()
}

protocol Shape: Drawable {
    func area() -> Int
}

// Must implement both draw() and area()
// Must also explicitly conform to Drawable
struct Circle: Drawable, Shape {
    func draw() { }
    func area() -> Int { 42 }
}
```

## Conformance

### Struct Conformance

```kestrel
struct Point: Drawable {
    func draw() { }
}
```

### Multiple Conformances

```kestrel
protocol Drawable { }
protocol Equatable { }

struct Point: Drawable, Equatable {
    // Must implement all required methods
}
```

### Generic Conformance

```kestrel
struct Box[T]: Container[T] {
    // Implementation
}
```

### Conformance with Where Clause

```kestrel
struct Set[T]: Container[T] where T: Equatable {
    // Implementation
}
```

### Negative Conformance

Types can explicitly opt out of automatic protocol conformance:

```kestrel
struct File: not Copyable {
    // This type cannot be copied
}
```

This is primarily used with the `Copyable` protocol to indicate move-only types.

## Extensions

### Adding Conformance via Extension

```kestrel
struct Point { var x: Int; var y: Int }

protocol Identified {
    func id() -> Int
}

extend Point: Identified {
    func id() -> Int {
        self.x + self.y * 31
    }
}
```

### Multiple Conformances

```kestrel
extend Point: Identified, Equatable {
    func id() -> Int { self.x + self.y * 31 }
    func isEqual(to other: Point) -> Bool { self.x == other.x and self.y == other.y }
}
```

### Generic Extensions

```kestrel
struct Box[T] { var value: T }

extend Box[T] {
    func getValue() -> T { self.value }
}
```

### Specialized Extensions

```kestrel
// Extension only for Box[Int]
extend Box[Int] {
    func doubled() -> Int { self.value * 2 }
}
```

### Constrained Extensions

```kestrel
extend Box[T] where T: Equatable {
    func contains(item: T) -> Bool {
        self.value == item
    }
}
```

## Protocol Extensions

Protocols themselves can be extended to provide default implementations:

```kestrel
protocol Drawable {
    func draw()
}

extend Drawable {
    func clear() { }
    func redraw() {
        self.clear()
        self.draw()
    }
}

struct Circle: Drawable {
    func draw() { }
    // Gets clear() and redraw() for free
}
```

### Constrained Protocol Extensions

```kestrel
protocol Filterable {
    func filter()
}

protocol Sortable {
    func sort()
}

extend Filterable where Self: Sortable {
    func filterAndSort() {
        self.filter()
        self.sort()
    }
}
```

### Protocol Extension Specificity

When multiple protocol extensions provide the same method, the most constrained one is used:

```kestrel
extend Filterable {
    func process() { /* generic version */ }
}

extend Filterable where Self: Sortable {
    func process() { /* specialized version - wins when type conforms to both */ }
}
```

## Built-in Protocols

Kestrel provides several built-in protocols that have special compiler support, marked with the `@builtin` attribute.

### Copyable

The `Copyable` protocol indicates that a type can be copied by value. Most types in Kestrel implicitly conform to `Copyable` unless they opt out:

```kestrel
@builtin(.Copyable)
protocol Copyable { }

// Explicitly opt out
struct File: not Copyable {
    // Move-only type
}
```

### Cloneable

For types that support explicit cloning:

```kestrel
protocol Cloneable: Copyable {
    func clone() -> Self
}
```

### Equatable

For types that support equality comparison (`==` and `!=`):

```kestrel
protocol Equatable {
    func isEqual(to other: Self) -> Bool
}
```

### Comparable

For types that support ordering. One `compare` gives a type `<`, `<=`, `>` and `>=`:

```kestrel
protocol Comparable: Equatable {
    func compare(other: Self) -> Ordering
}
```

### Literal Protocols

These protocols enable custom types to be created from literals:

```kestrel
@builtin(.ExpressibleByIntLiteral)
protocol ExpressibleByIntLiteral {
    init(intLiteral value: lang.i64)
}

@builtin(.ExpressibleByFloatLiteral)
protocol ExpressibleByFloatLiteral {
    init(floatLiteral value: Float64)
}

@builtin(.ExpressibleByStringLiteral)
protocol ExpressibleByStringLiteral {
    init(stringLiteral ptr: lang.ptr[lang.i8], length: lang.i64)
}

@builtin(.ExpressibleByBoolLiteral)
protocol ExpressibleByBoolLiteral {
    init(boolLiteral value: Bool)
}

@builtin(.ExpressibleByNullLiteral)
protocol ExpressibleByNullLiteral {
    init()
}
```

Example usage:

```kestrel
struct Percentage: ExpressibleByIntLiteral {
    var value: Int

    init(intLiteral value: lang.i64) {
        let v: Int = value;   // the raw literal converts to `Int` through its annotation
        self.value = v;
    }
}

let p: Percentage = 50;  // Uses intLiteral initializer
```

### Operator Protocols

Operators in Kestrel are protocol-based. Types implement operators by conforming to operator protocols:

```kestrel
// Arithmetic operators (lang/std/core/arithmetic.ks; abridged)
public protocol Addable[Other = Self] {
    type Output
    static var zero: Self { get }
    consuming func add(consuming other: Other) -> Output
}

public protocol Subtractable[Other = Self] {
    type Output
    consuming func subtract(consuming other: Other) -> Output
}

public protocol Multipliable[Other = Self] {
    type Output
    static var one: Self { get }
    consuming func multiply(consuming other: Other) -> Output
}

public protocol Divisible[Other = Self] {
    type Output
    consuming func divide(consuming other: Other) -> Output
}

// Comparison operators (lang/std/core/protocols.ks)
public protocol Equatable {
    func isEqual(to other: Self) -> Bool          // == and !=
}

public protocol Comparable: Equatable {
    func compare(other: Self) -> Ordering         // <, <=, > and >=
}

// Unary operators
public protocol Negatable {
    type Output
    consuming func negate() -> Output
}
```

A type conforming to two operator protocols binds each `Output` by its protocol
(`type Addable.Output = …`); a bare `type Output` is ambiguous (E445).

Example implementation:

```kestrel
struct Number: Addable, Subtractable {
    type Addable.Output = Number
    type Subtractable.Output = Number
    var value: Int

    static var zero: Number { Number(value: 0) }

    consuming func add(consuming other: Number) -> Number {
        Number(value: self.value + other.value)
    }

    consuming func subtract(consuming other: Number) -> Number {
        Number(value: self.value - other.value)
    }
}

let a = Number(value: 5);
let b = Number(value: 3);
let sum = a + b;      // Calls a.add(b)
let diff = a - b;     // Calls a.subtract(b)
```

## The Self Type

The `Self` type refers to the conforming type:

```kestrel
protocol Equatable {
    func isEqual(to other: Self) -> Bool
}

protocol Cloneable: Copyable {
    func clone() -> Self
}
```

When a concrete type conforms, `Self` is replaced with that type:

```kestrel
struct Point: Equatable {
    var x: Int
    var y: Int

    // Self = Point
    func isEqual(to other: Point) -> Bool {
        self.x == other.x and self.y == other.y
    }
}
```

## Validation Rules

### Conformance Validation

A type must implement all required methods to conform to a protocol:

```kestrel
protocol Drawable {
    func draw()
    func clear()
}

struct Circle: Drawable {
    func draw() { }
    // Error: does not implement method 'clear'
}
```

### Method Signature Matching

Implementations must exactly match the protocol requirement:

```kestrel
protocol Identified {
    func id() -> Int
}

struct Point: Identified {
    func id() -> String { "" }
    // Error: method 'id' has wrong return type
}
```

### Label Matching

Parameter labels must match:

```kestrel
protocol Greetable {
    func greet(with name: String)
}

struct Person: Greetable {
    func greet(using name: String) { }
    // Error: does not implement method 'greet'
}
```

### Receiver Kind Matching

The receiver kind must match:

```kestrel
protocol Factory {
    static func create() -> Self
}

struct Item: Factory {
    func create() -> Item { }  // Missing 'static'
    // Error: receiver kind mismatch
}
```

Instance receivers must match exactly too: a `mutating` requirement needs a
`mutating` method and a `consuming` requirement a `consuming` one. A plain
method does not satisfy either, even though it does less — the declaration
must say what callers get. Parameter conventions follow the same rule
(E469): each `consuming`, `mutating`, or plain parameter must match the
requirement's.

```kestrel
protocol Disposable {
    consuming func dispose()
}

struct Handle: Disposable {
    func dispose() { }  // Error E477: expected a `consuming` method
}
```

### Inherited Protocol Requirements

Conforming to a child protocol conforms to its parents too; they don't need to be listed again. Their requirements still have to be implemented (E454 otherwise):

```kestrel
protocol Drawable {
    func draw()
}

protocol Shape: Drawable {
    func area() -> Int
}

struct Circle: Shape {      // also a Drawable
    func draw() { }
    func area() -> Int { 42 }
}

func render[T](x: T) where T: Drawable { x.draw() }
render(Circle());           // OK
```

Listing a parent anyway (`struct Circle: Drawable, Shape`) is allowed and means the same thing.

### Associated Type Conflicts

Diamond inheritance with conflicting associated types is an error:

```kestrel
protocol A {
    type Element
}

protocol B {
    type Element
}

protocol C: A, B { }
// Error: conflicting associated type 'Element'
```

A `where` clause that pins every one of them settles the conflict, for the
protocol and for anything that refines it:

```kestrel
protocol C: A, B where Self.A.Element = Self, Self.B.Element = Self { }  // OK
```

However, child protocols can redeclare parent associated types:

```kestrel
protocol Parent {
    type Element
}

protocol Child: Parent {
    type Element  // OK - refining parent's associated type
}
```

## Type-Directed Conformance

When a type has multiple initializers with the same label but different parameter types, the compiler selects based on the argument type:

```kestrel
protocol Convertible[T] {
    init(from other: T)
}

struct Target: Convertible[Small], Convertible[Large] {
    init(from other: Small) { ... }
    init(from other: Large) { ... }
}

let s = Small()
let t = Target(from: s)  // Calls init(from: Small)
```

## Errors

Common protocol-related errors:

| Error | Message |
|-------|---------|
| Missing method | "does not implement method 'methodName'" |
| Wrong return type | "method 'methodName' has wrong return type" |
| Wrong parameter count | "does not implement method 'methodName'" |
| Wrong label | "does not implement method 'methodName'" |
| Receiver kind mismatch | "receiver kind mismatch" |
| Conflicting associated type | "conflicting associated type 'TypeName'" |
| Pinned associated type bound to something else (E410) | "'T' binds 'P.Name' to 'X', but protocol 'Q' requires 'Y'" |
| Duplicate protocol method | "ambiguous method 'methodName'" |
| Missing associated type | "does not provide associated type 'TypeName'" |

## Grammar

```ebnf
protocol_declaration =
    visibility? "protocol" identifier type_parameter_list? protocol_inheritance? where_clause? "{" protocol_body "}"

protocol_inheritance =
    ":" protocol_conformance_list

protocol_conformance_list =
    protocol_conformance ("," protocol_conformance)*

protocol_conformance =
    type_expr

protocol_body =
    protocol_member*

protocol_member =
    | method_requirement
    | initializer_requirement
    | associated_type
    | static_method_requirement

method_requirement =
    receiver_kind? "func" identifier parameter_list return_type?

initializer_requirement =
    generic_clause? "init" parameter_list

associated_type =
    "type" identifier (":" type_bound_list)? ("=" type_expr)?

receiver_kind =
    | "mutating"
    | "consuming"
    | "static"

conformance_declaration =
    type_name ":" protocol_conformance_list

extension_conformance =
    "extend" type_expr (":" protocol_conformance_list)? where_clause? "{" extension_body "}"

protocol_extension =
    "extend" protocol_name where_clause? "{" extension_body "}"

negative_conformance =
    "not" identifier

builtin_attribute =
    "@builtin" "(" "." builtin_feature ")"

builtin_feature =
    | "Copyable"
    | "ExpressibleByIntLiteral"
    | "ExpressibleByFloatLiteral"
    | "ExpressibleByStringLiteral"
    | "ExpressibleByBoolLiteral"
    | "ExpressibleByNullLiteral"
```

## Examples

### Complete Example: Collection Protocol

```kestrel
protocol Collection {
    type Element

    func count() -> Int
    func isEmpty() -> Bool
    func contains(element: Element) -> Bool where Element: Equatable
}

extend Collection {
    // Default implementation
    func isEmpty() -> Bool {
        self.count() == 0
    }
}

struct IntArray: Collection {
    type Element = Int
    var items: [Int]

    func count() -> Int { items.length }
    func contains(element: Int) -> Bool { ... }
}
```

### Complete Example: Operator Overloading

```kestrel
struct Vector: Addable, Subtractable, Equatable {
    type Addable.Output = Vector
    type Subtractable.Output = Vector
    var x: Int
    var y: Int

    static var zero: Vector { Vector(x: 0, y: 0) }

    consuming func add(consuming other: Vector) -> Vector {
        Vector(x: self.x + other.x, y: self.y + other.y)
    }

    consuming func subtract(consuming other: Vector) -> Vector {
        Vector(x: self.x - other.x, y: self.y - other.y)
    }

    func isEqual(to other: Vector) -> Bool {
        self.x == other.x and self.y == other.y
    }
}

let v1 = Vector(x: 1, y: 2);
let v2 = Vector(x: 3, y: 4);
let sum = v1 + v2;           // Vector(x: 4, y: 6)
let diff = v1 - v2;          // Vector(x: -2, y: -2)
let same = v1 == v2;         // false
```

### Complete Example: Generic Protocol with Constraints

```kestrel
protocol Iterator {
    type Item
    mutating func next() -> Item?
}

protocol Iterable {
    type Iter: Iterator
    func iter() -> Iter
}

struct Range: Iterable {
    type Iter = RangeIterator
    var start: Int
    var end: Int

    func iter() -> RangeIterator {
        RangeIterator(current: start, end: end)
    }
}

struct RangeIterator: Iterator {
    type Item = Int
    var current: Int
    var end: Int

    mutating func next() -> Int? {
        if current < end {
            let value = current
            current = current + 1
            return value
        }
        return null
    }
}
```

## Best Practices

1. **Keep protocols focused**: Each protocol should represent a single, coherent capability.

2. **Use protocol extensions for defaults**: Provide default implementations when possible to reduce boilerplate.

3. **Favor composition over inheritance**: Combine multiple small protocols rather than creating deep inheritance hierarchies.

4. **Use associated types for flexibility**: Associated types allow protocols to be more generic without requiring type parameters.

5. **Mark protocols public when needed**: Only expose protocols that are part of your public API.

6. **Use `Self` for fluent interfaces**: Return `Self` from methods to enable method chaining.

7. **Consider negative conformance**: Use `not Copyable` for types that manage resources and should not be copied.

## See Also

- [Generics](generics.md) - Generic programming with type parameters and constraints
- [Enums](enums.md) - Enumerated types that can also conform to protocols
- [Semantics](semantics.md) - Memory model and type system behavior
- [Deriving Conformances](derive.md) - `@derive` writes `Equatable`, `Hashable`, `Formattable` and others for you
