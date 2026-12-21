/// Deserialize protocol and built-in conformances for constructing
/// user types from `Value` trees.
///
/// Conform your types to `Deserialize` so they can be decoded from
/// any `Format` implementation (JSON, TOML, etc.) without coupling
/// to a specific wire format. Helper functions (`findKey`,
/// `extractString`, etc.) simplify object field extraction.
///
/// # Examples
///
/// ```
/// let v = Value.Int(42);
/// let n = try Int64.fromValue(v);    // Ok(42)
///
/// let v2 = Value.Str("hello");
/// let s = try String.fromValue(v2);  // Ok("hello")
/// ```

module quill.deserialize

import quill.value.(Value)
import quill.error.(DeserializeError, DeserializeErrorKind)

// ============================================================================
// DESERIALIZE PROTOCOL
// ============================================================================

/// A type that can be constructed from a `Value` during
/// deserialization.
///
/// The conversion is fallible — `fromValue` returns a `Result` so
/// implementations can report type mismatches, missing keys, or
/// invalid data without panicking.
///
/// # Examples
///
/// ```
/// // Built-in conformance:
/// let v = Value.Str("hello");
/// let s = try String.fromValue(v);  // Ok("hello")
///
/// // Custom type:
/// // extend MyStruct: Deserialize {
/// //     public static func fromValue(value: Value) -> MyStruct throws DeserializeError {
/// //         let name = try extractString(from: value, key: "name");
/// //         .Ok(MyStruct(name))
/// //     }
/// // }
/// ```
public protocol Deserialize {
    static func fromValue(value: Value) -> Self throws DeserializeError
}

// ============================================================================
// BUILT-IN CONFORMANCES
// ============================================================================

/// Deserializes from `.Boolean`, or `.Text` reading `true` or `false`.
extend Bool: Deserialize {
    public static func fromValue(value: Value) -> Bool throws DeserializeError {
        match value {
            .Boolean(b) => .Ok(b),
            .Text(s) => {
                if s == "true" { return .Ok(true) }
                if s == "false" { return .Ok(false) }
                throw unparsable(s, "bool")
            },
            _ => throw DeserializeError.typeMismatch(expected: "bool", got: value.typeName())
        }
    }
}

/// Deserializes from `.Int`; rejects all other variants.
extend Int64: Deserialize {
    public static func fromValue(value: Value) -> Int64 throws DeserializeError {
        signedInteger(value)
    }
}

/// Deserializes from an integer in `Int8` range.
extend Int8: Deserialize {
    public static func fromValue(value: Value) -> Int8 throws DeserializeError {
        let n = try signedInteger(value);
        guard let some narrow = Int8(exactly: n) else { throw outOfRange(n, "Int8") }
        narrow
    }
}

/// Deserializes from an integer in `Int16` range.
extend Int16: Deserialize {
    public static func fromValue(value: Value) -> Int16 throws DeserializeError {
        let n = try signedInteger(value);
        guard let some narrow = Int16(exactly: n) else { throw outOfRange(n, "Int16") }
        narrow
    }
}

/// Deserializes from an integer in `Int32` range.
extend Int32: Deserialize {
    public static func fromValue(value: Value) -> Int32 throws DeserializeError {
        let n = try signedInteger(value);
        guard let some narrow = Int32(exactly: n) else { throw outOfRange(n, "Int32") }
        narrow
    }
}

/// Deserializes from a non-negative integer; accepts `.UInt` too.
extend UInt64: Deserialize {
    public static func fromValue(value: Value) -> UInt64 throws DeserializeError {
        unsignedInteger(value)
    }
}

/// Deserializes from an integer in `UInt8` range.
extend UInt8: Deserialize {
    public static func fromValue(value: Value) -> UInt8 throws DeserializeError {
        let n = try unsignedInteger(value);
        guard let some narrow = UInt8(exactly: n) else { throw outOfRange(n, "UInt8") }
        narrow
    }
}

/// Deserializes from an integer in `UInt16` range.
extend UInt16: Deserialize {
    public static func fromValue(value: Value) -> UInt16 throws DeserializeError {
        let n = try unsignedInteger(value);
        guard let some narrow = UInt16(exactly: n) else { throw outOfRange(n, "UInt16") }
        narrow
    }
}

/// Deserializes from an integer in `UInt32` range.
extend UInt32: Deserialize {
    public static func fromValue(value: Value) -> UInt32 throws DeserializeError {
        let n = try unsignedInteger(value);
        guard let some narrow = UInt32(exactly: n) else { throw outOfRange(n, "UInt32") }
        narrow
    }
}

/// Reads `.Int`, or `.Text` holding a decimal integer; a `.UInt` is by
/// definition above `Int64.maxValue`.
func signedInteger(value: Value) -> Int64 throws DeserializeError {
    match value {
        .Int(n) => .Ok(n),
        .UInt(n) => throw outOfRange(n, "Int64"),
        .Text(s) => {
            if let some n = Int64(parsing: s) { return .Ok(n) }
            if let some n = UInt64(parsing: s) { throw outOfRange(n, "Int64") }
            throw unparsable(s, "int")
        },
        _ => throw DeserializeError.typeMismatch(expected: "int", got: value.typeName())
    }
}

/// Reads a non-negative `.Int`, any `.UInt`, or `.Text` holding a
/// decimal integer as `UInt64`.
func unsignedInteger(value: Value) -> UInt64 throws DeserializeError {
    match value {
        .Text(s) => {
            if let some n = UInt64(parsing: s) { return .Ok(n) }
            if let some n = Int64(parsing: s) { throw outOfRange(n, "UInt64") }
            throw unparsable(s, "int")
        },
        .Int(n) => {
            guard let some wide = UInt64(exactly: n) else { throw outOfRange(n, "UInt64") }
            wide
        },
        .UInt(n) => .Ok(n),
        _ => throw DeserializeError.typeMismatch(expected: "int", got: value.typeName())
    }
}

/// The error for `.Text` that doesn't parse as `expected`.
func unparsable(text: String, expected: String) -> DeserializeError {
    DeserializeError.invalidValue("expected \(expected), got '\(text)'")
}

/// The error for an integer that doesn't fit the requested type.
func outOfRange[N](n: N, typeName: String) -> DeserializeError where N: Formattable {
    DeserializeError.invalidValue("\(n) is out of range for \(typeName)")
}

/// Deserializes from `.Float`, widens `.Int` to `Float64`, or parses
/// `.Text`.
extend Float64: Deserialize {
    public static func fromValue(value: Value) -> Float64 throws DeserializeError {
        match value {
            .Float(f) => .Ok(f),
            .Text(s) => {
                guard let some f = Float64(parsing: s) else { throw unparsable(s, "float") }
                f
            },
            .Int(n) => .Ok(Float64(rounding: n)),
            .UInt(n) => .Ok(Float64(rounding: n)),
            _ => throw DeserializeError.typeMismatch(expected: "float", got: value.typeName())
        }
    }
}

/// Deserializes like `Float64`, then rounds to the nearest `Float32`.
extend Float32: Deserialize {
    public static func fromValue(value: Value) -> Float32 throws DeserializeError {
        let wide = try Float64.fromValue(value);
        Float32(rounding: wide)
    }
}

/// Deserializes from `.Str` or `.Text`; rejects all other variants.
extend String: Deserialize {
    public static func fromValue(value: Value) -> String throws DeserializeError {
        match value {
            .Str(s) or .Text(s) => .Ok(s),
            _ => throw DeserializeError.typeMismatch(expected: "string", got: value.typeName())
        }
    }
}

/// Deserializes `.Null` and empty `.Text` (a blank CSV field or
/// `?page=`) as `.None`; all other variants are forwarded to the inner
/// type's `fromValue` and wrapped in `.Some`.
extend Optional[T]: Deserialize where T: Deserialize {
    public static func fromValue(value: Value) -> Optional[T] throws DeserializeError {
        match value {
            .Null => .Ok(.None),
            .Text(s) if s.isEmpty => .Ok(.None),
            _ => {
                let inner = try T.fromValue(value);
                .Ok(.Some(inner))
            }
        }
    }
}

/// Deserializes from `.Arr`, decoding each element via `T.fromValue`.
extend Array[T]: Deserialize where T: Deserialize {
    public static func fromValue(value: Value) -> Array[T] throws DeserializeError {
        match value {
            .Arr(arr) => {
                var result = Array[T]();
                for (index, element) in arr.iter().enumerate() {
                    match T.fromValue(element) {
                        .Ok(item) => result.append(item),
                        .Err(e) => throw e.prefixed(with: "\(index)")
                    }
                }
                .Ok(result)
            },
            _ => throw DeserializeError.typeMismatch(expected: "array", got: value.typeName())
        }
    }
}

/// Deserializes each entry of an `.Obj`, producing a dictionary.
// `quill.value.Value` spelled out: inside `extend Dictionary`, a bare `Value`
// names Dictionary's own associated type (the dictionary literal's `Value`).
extend Dictionary[String, V, H]: Deserialize where V: Deserialize {
    public static func fromValue(value: quill.value.Value) -> Dictionary[String, V, H] throws DeserializeError {
        guard let some obj = value.asObject() else {
            throw DeserializeError.typeMismatch(expected: "object", got: value.typeName())
        }
        var result: Dictionary[String, V, H] = [:];
        for (key, item) in obj.iter() {
            match V.fromValue(item) {
                .Ok(decoded) => { let _ = result.insert(key.clone(), decoded); },
                .Err(e) => throw e.prefixed(with: key)
            }
        }
        .Ok(result)
    }
}

/// Identity — a `Value` always deserializes to itself.
extend Value: Deserialize {
    public static func fromValue(value: Value) -> Value throws DeserializeError {
        .Ok(value)
    }
}

// ============================================================================
// HELPER FUNCTIONS
// ============================================================================

/// Looks up a required key in an `.Obj` value and deserializes it as `T`.
///
/// Errors from `T` carry `key` at the front of their path, so a failure
/// deep in a nested struct reads `server.tls.port: ...`.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["port": Value.Int(8080)]);
/// let port = try extract[UInt16](from: obj, "port");  // Ok(8080)
/// ```
public func extract[T](from value: Value, key: String) -> T throws DeserializeError where T: Deserialize {
    let found = try findKey(from: value, key);
    match T.fromValue(found) {
        .Ok(decoded) => .Ok(decoded),
        .Err(e) => throw e.prefixed(with: key)
    }
}

/// Like `extract`, but a missing key or `.Null` gives `null` instead of an
/// error.
public func extractOptional[T](from value: Value, key: String) -> T? throws DeserializeError where T: Deserialize {
    guard let some found = try findKeyOpt(from: value, key) else { return .Ok(null) }
    Optional[T].fromValue(found).mapErr { it.prefixed(with: key) }
}

/// Looks up a required key in an `.Obj` value.
///
/// Returns the value at `key`, or an error if the key is missing or
/// the value is not an object.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["name": Value.Str("Alice")]);
/// let v = try findKey(from: obj, key: "name");  // Ok(.Str("Alice"))
/// ```
public func findKey(from value: Value, key: String) -> Value throws DeserializeError {
    match value {
        .Obj(obj) => {
            guard let some found = obj(key) else {
                throw DeserializeError.missingKey(key)
            }
            .Ok(found)
        },
        _ => throw DeserializeError.typeMismatch(expected: "object", got: value.typeName())
    }
}

/// Looks up an optional key in an `.Obj` value.
///
/// Returns `Some(value)` if the key exists, `None` if missing, or an
/// error if the value is not an object.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["a": Value.Int(1)]);
/// let v = try findKeyOpt(from: obj, key: "a");  // Ok(Some(.Int(1)))
/// let m = try findKeyOpt(from: obj, key: "b");  // Ok(None)
/// ```
public func findKeyOpt(from value: Value, key: String) -> Value? throws DeserializeError {
    match value {
        .Obj(obj) => .Ok(obj(key)),
        _ => throw DeserializeError.typeMismatch(expected: "object", got: value.typeName())
    }
}

/// Extracts a `String` from an `.Obj` by key.
///
/// Shorthand for `extract` at `String`.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["name": Value.Str("Alice")]);
/// let s = try extractString(from: obj, key: "name");  // Ok("Alice")
/// ```
public func extractString(from value: Value, key: String) -> String throws DeserializeError {
    extract(from: value, key)
}

/// Extracts an `Int64` from an `.Obj` by key.
///
/// Shorthand for `extract` at `Int64`.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["age": Value.Int(30)]);
/// let n = try extractInt(from: obj, key: "age");  // Ok(30)
/// ```
public func extractInt(from value: Value, key: String) -> Int64 throws DeserializeError {
    extract(from: value, key)
}

/// Extracts a `Float64` from an `.Obj` by key.
///
/// Shorthand for `extract` at `Float64`, so it also widens integers.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["pi": Value.Float(3.14)]);
/// let f = try extractFloat(from: obj, key: "pi");  // Ok(3.14)
/// ```
public func extractFloat(from value: Value, key: String) -> Float64 throws DeserializeError {
    extract(from: value, key)
}

/// Extracts a `Bool` from an `.Obj` by key.
///
/// Shorthand for `extract` at `Bool`.
///
/// # Examples
///
/// ```
/// let obj = Value.Obj(["active": Value.Boolean(true)]);
/// let b = try extractBool(from: obj, key: "active");  // Ok(true)
/// ```
public func extractBool(from value: Value, key: String) -> Bool throws DeserializeError {
    extract(from: value, key)
}
