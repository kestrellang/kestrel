# Quill-CBOR

CBOR (RFC 8949) support for quill: a compact binary encoding of the JSON data
model plus byte strings. `Cbor` is quill's first binary `Format`, with
`Encoded = [UInt8]`.

## Usage

```kestrel
import quill.value.(Value)
import quill.cbor.(Cbor, toCbor, fromCbor)

let bytes = try Cbor.encode(Value.Obj(["a": Value.Int(1)]));   // A1 61 61 01
let back = try Cbor.decode(bytes);
let user = try fromCbor[User](bytes);
```

- Integers use the shortest head; floats are written as single precision when
  exact, else double.
- Decoding accepts definite and indefinite lengths and half, single and double
  floats. Tags are dropped (their content is kept), `undefined` becomes `.Null`,
  and map keys must be text strings.
- Errors name the byte offset. Nesting is capped at 512 levels.
- Content type: `application/cbor`
