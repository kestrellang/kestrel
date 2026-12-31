# Quill-JSON

JSON support for the quill serialization framework.

## Installation

```toml
[dependencies]
"kestrel/quill" = "^0.3.0"
"kestrel/quill/json" = "^0.3.0"
```

## Usage

```kestrel
import quill.value.(Value)
import quill.json.(Json, toJson, toJsonPretty, fromJson)

// Encode a Value to JSON
let value = Value.Obj(["name": Value.Str("Alice"), "age": Value.Int(30)]);
let json = try Json.encode(value);
// {"name":"Alice","age":30}  (keys keep their order)

// Decode JSON to a Value
let parsed = try Json.decode("{\"x\": 1}");

// Convenience functions for Serialize/Deserialize types
let jsonStr = try toJson(mySerializableValue);
let pretty = try toJsonPretty(mySerializableValue);
let back = try fromJson[MyType](jsonStr);
```

## Key Types

- **Json** - implements the quill `Format` protocol for JSON
- Content type: `application/json`

## Functions

- `toJson(value:)` - serialize any `Serialize` type to compact JSON
- `toJsonPretty(value:)` - serialize to pretty-printed JSON
- `fromJson[T](source:)` - parse JSON and deserialize it as `T`

- `parseJsonLines` / `emitJsonLines`, `fromJsonLines[T]` / `toJsonLines`, and the
  `JsonLines` format - JSON Lines (NDJSON), one value per line
- `parseJson5`, `fromJson5[T]` and the `Json5` format - read JSON5 (and JSONC):
  comments, trailing commas, unquoted and single-quoted keys, single-quoted
  strings, hex numbers, leading `+`, leading or trailing `.`, `Infinity` and
  `NaN`. `Json5` writes plain JSON, which every JSON5 reader accepts.

Integers above `Int64.maxValue` decode as `.UInt`. `.Bytes` is written as an
array of integers, and NaN or infinity as `null`. Parse errors are quill
`SyntaxError`s with line and column, and nesting is capped at 512 levels.
