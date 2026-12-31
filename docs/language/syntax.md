# Kestrel Syntax Guide

This guide covers the essential syntax of the Kestrel programming language.

> **Note**: Features marked as *(Future)* are planned but not yet fully implemented in the parser/compiler.

## Variables and Constants

```kestrel
// Immutable binding (default)
let x: Int = 42;
let message = "Hello"; // Type inferred

// Mutable variable
var count: Int = 0;
count = count + 1;

// Type Aliases
type ID = String;
type Handler = (Int) -> Bool;
```

## Functions

```kestrel
// Basic function
func add(a: Int, b: Int) -> Int {
    a + b
}

// Function with generics
func identity[T](value: T) -> T {
    value
}

// Labeled arguments (External parameter names)
func move(to point: Point, duration seconds: Float64) {
    // ...
}
// Called as: move(to: Point(0, 0), duration: 1.5)

// A single-name parameter has no external label
func split(string: String, by separator: Char) { ... }
// Called as: split("a,b", by: ',')
```

## Structs

```kestrel
// Basic struct
struct Point {
    var x: Int;
    var y: Int;
}

// Generic struct
struct Pair[T, U] {
    let first: T;
    let second: U;
}

// Methods and initializers
struct Circle {
    var radius: Float64;
    
    // Initializer
    init(radius radius: Float64) {
        self.radius = radius;
    }
    
    // Method - NOTE: Unlike Rust, methods do NOT take `self` as a parameter.
    // `self` is implicitly available inside the method body.
    func area() -> Float64 {
        3.14159 * self.radius * self.radius
    }
    
    // WRONG (Rust-style) - Do NOT write methods like this:
    // func area(self) -> Float64 { ... }
    // func area(&self) -> Float64 { ... }
    
    // Mutating method - can modify self
    mutating func scale(by factor: Float64) {
        self.radius = self.radius * factor;
    }
    
    // Static method - no self available
    static func unit() -> Circle {
        Circle(radius: 1.0)
    }
}

// Deinitializer (RAII): only on a `not Copyable` type (E514 otherwise)
struct FileHandle: not Copyable {
    let fd: Int;

    deinit {
        // Close the descriptor
    }
}
```

## Enums

```kestrel
// Simple enum
enum Direction {
    case North
    case South
    case East
    case West
}

// Enum with associated values (Sum Type)
enum Shape {
    case Circle(radius: Float64)
    case Rectangle(width: Float64, height: Float64)
    case Point // No associated value
}

// Recursive enum: `indirect` boxes the recursive cases (E429 without it)
indirect enum List[T] {
    case Cons(head: T, tail: List[T])
    case Empty
}

// Implicit Member Access
let d: Direction = .North;
```

## Control Flow

```kestrel
// If-else
if x > 10 {
    print("Large");
} else if x > 5 {
    print("Medium");
} else {
    print("Small");
}

// Guard statement
guard x > 0 else {
    return .Err(Error.InvalidInput);
}

// While loop
while count > 0 {
    count = count - 1;
}

// While-let (Pattern matching loop)
while let .Some(item) = iterator.next() {
    process(item);
}

// Loop (Infinite)
loop {
    if condition { break; }
}

// Labeled loops
outer: loop {
    var i = 0;
    while i < 10 {
        var j = 0;
        while j < 10 {
            if i * j > 50 { break outer; }
            j = j + 1;
        }
        i = i + 1;
    }
}

// For loop — over an Iterable it calls `iter()` (borrowing the collection);
// over an Iterator it consumes that iterator directly
for item in collection {
    process(item);
}
for (i, item) in collection.iter().enumerate() { }

// Match expression (Pattern Matching)
let desc = match direction {
    .North => "Up",
    .South => "Down",
    .East or .West => "Sideways",
    _ => "Other" // Wildcard
};
```

## Pattern Matching

```kestrel
match value {
    // Literal
    0 => "Zero",
    
    // Enum destructuring
    .Circle(r) if r > 10.0 => "Big Circle", // Guard clause
    
    // Variable binding
    .Rectangle(w, h) => "Rect",
    
    // Wildcard
    _ => "Other"
}

// If-let
if let .Some(val) = optionalVal {
    print(val);
}
```

## Protocols (Traits)

```kestrel
// Protocol definition
protocol Drawable {
    func draw()
}

// Protocol implementation via Extension
extend Shape: Drawable {
    func draw() {
        // Implementation
    }
}

// Generic constraint
func render[T](item: T) where T: Drawable {
    item.draw();
}

// Built-in attributes
@builtin(.Copyable)
protocol Copyable {}
```

## Closures

```kestrel
// Basic syntax
let add = { (a: Int, b: Int) in a + b };

// Implicit parameter (for single argument closures)
let double = { it * 2 };

// Trailing closure syntax
numbers.map { it * 2 };

// Multiple trailing closures
button.setActions(
    onPress: { print("pressed") },
    onRelease: { print("released") }
);
```

## Modules and Imports

```kestrel
// Module declaration (required first line, no semicolon)
module my_app.utils

// The std is imported automatically. Other packages need an import:
import util.lib.(greeting)
import util.lib.(greeting as hello) // Renaming
```

## Access Control

```kestrel
public struct A { ... }     // Visible everywhere
internal struct B { ... }   // Visible in this module (default)
private struct C { ... }    // Visible in this file/scope
```

## Expressions and Operators

```kestrel
// Ranges — usable as values, in for-in loops, and in match arms
let r = 0..<10;          // half-open range
for i in 0..=9 { }       // inclusive range
let tail = xs(n - 2..);  // from `n - 2` to the end; `..<n` / `..=n` up to `n`
// In match arms:
//   0..<10 => "under ten",
//   10..=100 => "up to hundred",

// Casting - (Future)
// let y = x as Float64

// Null Coalescing
let val = optional ?? defaultVal;

// Pipe — `x |> f` is `f(x)`; a `_` slot takes the value directly
let report = path |> read |> parse |> render;
let n = text |> Int64.parse(_, radix: 16) |> clamp(_, min: 0, max: 255);

// Placeholders — `_` in a call's arguments builds a closure (see closures.md)
let addOne = add(_, 1);           // { (a) in add(a, 1) }
let names = users.map(_.name);    // users.map { it.name }

// Optional chaining — see optional-chaining.md
let city = user?.address?.city;   // String?, .None if any link is .None
cache?.items.push(entry);         // mutates the payload in place

// String interpolation — see string-interpolation.md
let greeting = "Hello, \(name)!";
```

### Operator precedence

Loosest first. Every binary operator is left-associative except `??`.

| Operators | Notes |
|-----------|-------|
| `\|>` | pipe: the whole left side is piped (`a + b \|> f` is `f(a + b)`) |
| `or` | |
| `??` | right-associative |
| `and` | |
| `==` `!=` `<` `>` `<=` `>=` `is` | |
| `..=` `..<` | also the one-sided `a..`, `..<b`, `..=b` |
| `+` `-` `\|` `^` | |
| `*` `/` `%` `&` | |
| `<<` `>>` | |
| `as?` | |

Because `|>` binds loosest, `x |> f ?? d` is `x |> (f ?? d)`. Write
`(x |> f) ?? d` to default the result.

A one-sided range groups like a binary range missing an end, so arithmetic
stays inside it: `x + 1..` is `(x + 1)..`, `..<n - 1` is `..<(n - 1)`, and
`-2..` starts at `-2`.

## Error Handling

See [Error Handling](error-handling.md) for the full model (`Result`, the `T throws E` sugar, `throw`, and `try`).

```kestrel
// Function returning Result
func openFile(path: String) -> Result[File, any Error] {
    // ...
    .Ok(file)
}

// Try operator
func readConfig() -> Result[Config, any Error] {
    let file = try openFile("config.txt");
    // ...
    .Ok(config)
}
```

## Semicolon Rules

Kestrel requires semicolons to terminate statements. This is different from languages like Swift or Kotlin that make semicolons optional.

### Required Semicolons

Semicolons are **required** after:
- Variable declarations: `let x = 1;` and `var y = 2;`
- Type aliases: `type ID = String;`
- Struct/enum field declarations: `var x: Int;`
- Expression statements: `doSomething();`
- Assignment statements: `count = count + 1;`
- Module declarations and imports take no semicolon: `module my_app.utils`, `import util.lib.(greeting)`.

### Optional/Omitted Semicolons

Semicolons are **not needed** after:
- Control flow blocks (`if`, `while`, `loop`, `match`, `for`)
- Function/struct/enum/protocol declarations (after the closing `}`)
- The final expression in a block (implicit return)
- Match arm expressions (after `=>`)

```kestrel
func example() -> Int {
    let x = 1;          // Required - variable declaration
    var y = 2;          // Required - variable declaration
    y = y + 1;          // Required - assignment statement
    
    if x > 0 {          // No semicolon after if block
        print("hi");    // Required - expression statement
    }
    
    x + y               // No semicolon - implicit return
}
```
