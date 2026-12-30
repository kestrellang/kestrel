# Quill-TOML

TOML support for the quill serialization framework.

## Installation

```toml
[dependencies]
"kestrel/quill" = "^0.3.0"
"kestrel/quill-toml" = "^0.3.0"
```

## Usage

```kestrel
import quill.value.(Value)
import quill.toml.(Toml, toToml, fromToml)

// Encode a Value to TOML
let value = Value.Obj(["name": Value.Str("my-package"), "version": Value.Str("0.1.0")]);
let tomlStr = try Toml.encode(value);

// Decode TOML to a Value (keys keep their order)
let parsed = try Toml.decode("name = \"my-package\"\nversion = \"0.1.0\"");

// Convenience functions for Serialize/Deserialize types
let output = try toToml(mySerializableValue);
let back = try fromToml[MyType](output);
```

## Key Types

- **Toml** - implements the quill `Format` protocol for TOML
- Content type: `application/toml`
- Parse errors are quill `SyntaxError`s with line and column

## Functions

- `toToml(value:)` - serialize any `Serialize` type to TOML
- `fromToml[T](source:)` - parse TOML and deserialize it as `T`

## Features

TOML 1.0:

- Bare, quoted, literal and dotted keys; key order is kept
- `[tables]` and `[[arrays of tables]]`, with TOML's redefinition rules
- Basic, literal and multiline strings, with `\u`/`\U` escapes
- Decimal, hex, octal and binary integers; floats with `inf`/`nan`
- Multiline arrays with comments and trailing commas; inline tables
- Dates and times, decoded as RFC 3339 strings (quill has no datetime value)

The emitter writes plain keys first, then `[section]` and `[[section]]`
blocks. TOML has no null, so `.Null` under a key is omitted.
