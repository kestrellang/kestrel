# Kestrel Language Guide

Welcome to the Kestrel programming language documentation.

## Getting Started

- **[Syntax Guide](syntax.md)** - Complete syntax reference
- **[Language Semantics](semantics.md)** - How the language works
- **[Types](types.md)** - Type system overview

## Features

- **[Structs](structs.md)** - Data structures, fields, and methods
- **[Enums](enums.md)** - Sum types and pattern matching
- **[Functions](functions.md)** - Function declarations, parameters, and methods
- **[Closures](closures.md)** - First-class functions, captures, the five closure kinds, and `some` / `any` closure types
- **[Protocols](protocols.md)** - Traits and interfaces
- **[Deriving Conformances](derive.md)** - `@derive(Equatable, Hashable, ...)`
- **[Generics](generics.md)** - Parametric polymorphism
- **[Opaque Types](opaque-types.md)** - `some Protocol` return types
- **[Pattern Matching](pattern-matching.md)** - Destructuring and matching
- **[References](references.md)** - Borrowed references (`&T`)
- **[Existentials](existentials.md)** - `any Protocol` values and their boxes
- **[Indirection](indirection.md)** - Wrappers that act like their target: member and argument peel, `DecaysFrom`
- **[Unsafe](unsafe.md)** - `unsafe func`, `unsafe` expressions and blocks, unsafe protocols
- **[Error Handling](error-handling.md)** - `Result`, `throws`, and `try`
- **[Optional Chaining](optional-chaining.md)** - `a?.b`, mutation through `?.`, and the `OptionalChain` protocol
- **[Modules](modules.md)** - Module system and imports
- **[Extensions](extensions.md)** - Adding functionality to existing types
- **[Variables and Properties](let-var-static-computed.md)** - `let`, `var`, static, and computed declarations
- **[Computed Properties](computed-properties.md)** - Getters and setters
- **[Subscripts](subscripts.md)** - Index-based access
- **[Compound Assignment](compound-assignment.md)** - `+=`, `-=`, and friends
- **[String Interpolation](string-interpolation.md)** - `\(expr)` and format specifiers
- **[Entry Points](entry-points.md)** - `@main` and program startup

## Deeper reading

- **[Memory model](../memory-model/overview.md)** - Copy, clone, move and drop rules in depth, and current limitations
