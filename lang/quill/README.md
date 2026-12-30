# Quill

Format-agnostic serialization for Kestrel. Quill provides an intermediate Value representation and protocols for converting types to and from any data format.

## Installation

```toml
[dependencies]
"kestrel/quill" = "^0.3.0"
```

## Overview

Quill separates serialization into two concerns:

1. **Type conversion** - your types conform to `Serialize` and `Deserialize` to convert to/from `Value`
2. **Format encoding** - format libraries (quill-json, quill-toml) conform to `Format` to encode/decode `Value` to/from strings

This means you write serialization logic once and get support for every format.

## Value

The core intermediate representation:

```kestrel
// Value is an enum with these cases:
// .Null, .Boolean(Bool), .Int(Int64), .UInt(UInt64), .Float(Float64),
// .Str(String), .Text(String), .Bytes([UInt8]), .Arr([Value]), .Obj(Object)
```

- `.Text` is untyped text from formats that have no other scalar types (CSV,
  `.env`, forms and query strings). It deserializes as whatever the target asks
  for: a `String` as is, a number or `Bool` by parsing, and `null` for an
  `Optional` when empty. Typed formats (JSON, YAML, TOML) produce `.Str`, which
  stays strict. Encoders write `.Text` like `.Str`. This mirrors how serde's
  csv, envy and serde_urlencoded parse fields on demand while serde_json
  doesn't.

- `Object` is an insertion-ordered map, so a decode/encode round trip keeps
  keys in the order they were written. Build one with a dictionary literal:
  `let obj: Object = ["name": Value.Str("quill")]`.
- An integer is `.Int` whenever it fits in `Int64`; `.UInt` only holds values
  above `Int64.maxValue`. `Value.integer(n)` picks the right case for a `UInt64`.
- `.Bytes` is native in binary formats. Text formats write it as an array of
  integers, which decodes back into `[UInt8]`.

## Serialize Protocol

```kestrel
protocol Serialize {
    func toValue() -> Value throws SerializeError
}
```

Built-in conformances: Bool, every signed and unsigned integer width, Float32,
Float64, String, Optional, Array, Dictionary with String keys, Value.

## Deserialize Protocol

```kestrel
protocol Deserialize {
    static func fromValue(value: Value) -> Self throws DeserializeError
}
```

Built-in conformances match `Serialize`. Narrow integers are range-checked.
Errors carry the path to the bad field (`servers.1.port: ...`); the
`extract[T](from:_:)` and `extractOptional[T](from:_:)` helpers add the key
for you:

```kestrel
extend Server: Deserialize {
    static func fromValue(value: Value) -> Server throws DeserializeError {
        let host = try extract[String](from: value, "host");
        let port = try extract[UInt16](from: value, "port");
        Server(host: host, port: port)
    }
}
```

## Format Protocol

```kestrel
protocol Format {
    type Encoded            // String for text formats, [UInt8] for binary ones
    static func encode(value: Value) -> Encoded throws SerializeError
    static func decode(source: Encoded) -> Value throws DeserializeError
    static func contentType() -> String
}
```

## Format Libraries

- **kestrel/quill-json** - JSON, JSON Lines, and JSON5 / JSONC (lenient reading)
- **kestrel/quill-toml** - TOML 1.0
- **kestrel/quill-form** - `application/x-www-form-urlencoded` (form bodies, query strings)
- **kestrel/quill-env** - `.env` files
- **kestrel/quill-cbor** - CBOR (RFC 8949), the first binary format
- **kestrel/quill-msgpack** - MessagePack
- **kestrel/quill-csv** - CSV and TSV (RFC 4180)
- **kestrel/quill-yaml** - YAML 1.2 (core schema)

Text formats share `quill.cursor.TextCursor`, and their parse errors are a
`SyntaxError` with line and column, wrapped as `DeserializeErrorKind.Syntax`.
