# Quill-MsgPack

MessagePack support for quill: a compact binary encoding of the JSON data model
plus byte strings, with `Encoded = [UInt8]`.

## Usage

```kestrel
import quill.value.(Value)
import quill.msgpack.(MsgPack, toMsgPack, fromMsgPack)

let bytes = try MsgPack.encode(Value.Obj(["a": Value.Int(1)]));   // 81 A1 61 01
let back = try MsgPack.decode(bytes);
let user = try fromMsgPack[User](bytes);
```

- Integers use the smallest fixint, `uint` or `int` form; floats are written as
  `float32` when exact, else `float64`. `.Bytes` is `bin`.
- Decoding accepts every format in the spec. Extension values (`ext`,
  `fixext`) decode as `.Bytes` of their data, and map keys must be strings.
- Errors name the byte offset. Nesting is capped at 512 levels.
- Content type: `application/msgpack`
