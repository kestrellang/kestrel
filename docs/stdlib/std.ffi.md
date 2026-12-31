# std.ffi

## struct `CString`

```kestrel
public struct CString { /* private fields */ }
```

A null-terminated, non-owning byte pointer suitable for `@extern(.C)` boundaries.

`CString` is an FFI shim — it carries a `Pointer[UInt8]` that
the C side will treat as `const char *`, but it does **not** own
the memory. The pointer's lifetime, validity, and disposal are
entirely the caller's responsibility. Two common ownership
patterns: (1) the C side returns a pointer into static or
`environ` memory — wrap it in a `CString` and read, but never
free; (2) the Kestrel side allocates via `String.toCString()` —
the caller must `free()` the result.

### Examples

```
@extern(.C, mangleName: "puts")
func puts(s: CString) -> Int32

let cstr = "Hello, C!".toCString();
unsafe { puts(cstr) };   // extern calls are unsafe
cstr.free();
```

### Safety

- The pointer must remain valid for as long as the `CString` is used.
- The pointed-to bytes must end with a `0` terminator.
- `length` is computed by scanning to the terminator — quadratic
  if you build long strings by repeated reads of `length`.
- The caller chooses whether `free()` is appropriate (yes for
  self-allocated, no for borrowed pointers).

### Representation

A single `Pointer[UInt8]` field. No length is cached.

### Memory Model

Non-owning. Conforms to `FFISafe` so it passes through
`@extern(.C)` signatures unchanged.

_Defined in `lang/std/ffi/cstring.ks`._

### Members

#### initializer `From Pointer`

```kestrel
public init(raw: Pointer[UInt8])
```

Wraps an existing pointer as a `CString`.

Performs no validation — the caller affirms that the pointer
is null or points at null-terminated memory.

##### Safety

- `rawPtr` must be null or point at a null-terminated byte
  sequence.
- The pointed-to bytes must remain valid for the lifetime of
  the `CString`.
- The caller decides whether `free()` is later appropriate.

_Defined in `lang/std/ffi/cstring.ks`._

#### function `free`

```kestrel
public func free()
```

Frees the buffer pointed to by this `CString` via libc `free`.

No-op when the pointer is null. After this call the `CString`
is dangling — do not read its bytes or call any other method
that touches the pointer.

##### Safety

Only call this on `CString`s whose pointer was produced by a
prior `malloc` (e.g. via `String.toCString()`). Calling on a
borrowed pointer (returned by `getenv`, a string literal,
etc.) is undefined behaviour.

_Defined in `lang/std/ffi/cstring.ks`._

#### field `isNull`

```kestrel
public var isNull: Bool { get }
```

True if the wrapped pointer is null.

A null `CString` should not be passed to a C function that
expects a string; check this before calling.

_Defined in `lang/std/ffi/cstring.ks`._

#### field `length`

```kestrel
public var length: Int64 { get }
```

Length of the string in bytes, **excluding** the null terminator.

Computed by linear scan — O(n). Cache the result if you
need it more than once. Returns `0` for a null pointer
(defensive: avoids dereferencing).

_Defined in `lang/std/ffi/cstring.ks`._

#### field `raw`

```kestrel
public var raw: Pointer[UInt8]
```

The underlying pointer to the null-terminated bytes.

_Defined in `lang/std/ffi/cstring.ks`._

### Implements `FFISafe`

## protocol `FFISafe`

```kestrel
public protocol FFISafe
```

Marker protocol for types that can cross an `@extern(.C)` boundary.

`FFISafe` is empty — conformance is purely a contract that the
type's in-memory layout matches what a C function expects.
Conformance is *not* automatically transitive at the type level:
the compiler checks `FFISafe` constraints separately on each
generic instantiation. The conformance rules:

  - Primitive numeric types and `Bool` conform automatically.
  - `Pointer[T]` conforms iff `T: FFISafe`.
  - Tuples of `FFISafe` types conform.
  - User structs may opt in (`struct Foo: FFISafe`); every field
    must itself be `FFISafe`.

String and other heap-managed types do **not** conform — convert
at the boundary with `String.toCString()` and pass `CString`.

### Examples

```
struct Point: FFISafe { var x: Int32; var y: Int32 }

@extern(.C, mangleName: "process_point")
func processPoint(p: Point) -> Int32
```

_Defined in `lang/std/ffi/ffi.ks`._

## struct `NullableCFunction`

```kestrel
public struct NullableCFunction[F] where F: not Static { /* private fields */ }
```

A C function of type `F` (`@extern(.C) (…) -> …`), or C's `NULL`.

A C function type is never null, so a C API whose callback is optional
takes a `NullableCFunction` instead: an `FFISafe` struct field or
`@extern` parameter of this type has exactly the layout of a C function
pointer, and the `null` literal is `NULL`.

### Examples

```
@export(.C, mangleName: "on_log")
func onLog(level: Int32, message: CString) { ... }

var hooks = Hooks(log: NullableCFunction(onLog), panic: null)
if let .Some(log) = hooks.log.function {
    unsafe log(1, message)
}
```

`F` must be a C function type (E647).

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

### Members

#### initializer `From Function`

```kestrel
public init(F)
```

`f`, never null.

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

#### initializer `Null Literal`

```kestrel
public init()
```

C's `NULL` (`null`), for a callback left unset.

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

#### field `function`

```kestrel
public var function: F? { get }
```

The C function, or `None` when this is `null`.

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

#### field `isNull`

```kestrel
public var isNull: Bool { get }
```

Whether this is `null`.

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

#### field `pointer`

```kestrel
public var pointer: RawPointer { get }
```

The address as an untyped pointer.

_Defined in `lang/std/ffi/nullable_cfunction.ks`._

### Implements `FFISafe`

### Implements `ExpressibleByNullLiteral`

