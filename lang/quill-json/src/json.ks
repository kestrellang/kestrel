/// JSON serialization format for the quill framework.
///
/// This module provides `Json`, a `Format` conformer that encodes and
/// decodes quill `Value` trees as JSON text, plus `toJson`,
/// `toJsonPretty` and `fromJson`, which combine (de)serialization and
/// encoding in one call. `Json5` and `fromJson5` read the lenient JSON5
/// superset (comments, trailing commas, unquoted keys) for config files.
///
/// # Examples
///
/// ```
/// import quill.json.(Json, toJson, toJsonPretty, fromJson)
///
/// let encoded = try Json.encode(Value.Int(42));   // "42"
/// let decoded = try Json.decode(encoded);         // Value.Int(42)
///
/// let compact = try toJson(myStruct);
/// let pretty  = try toJsonPretty(myStruct);
/// let back    = try fromJson[MyStruct](compact);
/// ```

module quill.json

import quill.value.(Value)
import quill.error.(SerializeError, DeserializeError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.json.parser.(parseJson, parseJson5)
import quill.json.emitter.(emitJson, emitJsonPretty)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// JSON as a quill `Format`.
///
/// A stateless type whose static methods convert between `Value` and
/// JSON text. Encoding never fails; decoding reports syntax errors with
/// their line and column.
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["name": Value.Str("Alice"), "age": Value.Int(30)]);
/// let json = try Json.encode(v);   // "{\"name\":\"Alice\",\"age\":30}"
/// let back = try Json.decode(json);
/// ```
public struct Json: Format {
    /// JSON is text.
    type Encoded = String

    /// Encodes a `Value` as compact JSON. Always succeeds; see
    /// `emitJson` for how bytes and non-finite floats are written.
    public static func encode(value: Value) -> String throws SerializeError {
        emitJson(value)
    }

    /// Decodes JSON text into a `Value`.
    ///
    /// # Errors
    ///
    /// Throws a `.Syntax` `DeserializeError` for malformed input.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseJson(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `"application/json"`.
    public static func contentType() -> String { "application/json" }
}

/// JSON5 as a quill `Format`: reads the JSON5 superset and writes plain
/// JSON, which every JSON5 reader accepts.
///
/// JSON5 adds `//` and `/* */` comments, trailing commas, unquoted and
/// single-quoted keys, single-quoted strings, hex numbers, a leading
/// `+`, leading or trailing decimal points, and `Infinity` / `NaN`. It
/// also covers JSONC (JSON with comments).
public struct Json5: Format {
    /// JSON5 is text.
    type Encoded = String

    /// Encodes a `Value` as compact JSON.
    public static func encode(value: Value) -> String throws SerializeError {
        emitJson(value)
    }

    /// Decodes JSON5 text into a `Value`.
    ///
    /// # Errors
    ///
    /// Throws a `.Syntax` `DeserializeError` for malformed input.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseJson5(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `"application/json5"`.
    public static func contentType() -> String { "application/json5" }
}

// ============================================================================
// CONVENIENCE API
// ============================================================================

/// Serializes any `Serialize` value to compact JSON.
///
/// # Examples
///
/// ```
/// try toJson([1, 2]);   // "[1,2]"
/// ```
public func toJson[T](value: T) -> String throws SerializeError where T: Serialize {
    emitJson(try value.toValue())
}

/// Serializes any `Serialize` value to JSON with 2-space indentation.
public func toJsonPretty[T](value: T) -> String throws SerializeError where T: Serialize {
    emitJsonPretty(try value.toValue())
}

/// Parses JSON text and deserializes it as `T`.
///
/// Syntax errors carry the line and column; type errors carry the path
/// to the bad field.
///
/// # Examples
///
/// ```
/// let ports = try fromJson[[UInt16]]("[80, 443]");
/// ```
public func fromJson[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Json.decode(source))
}

/// Parses JSON5 text and deserializes it as `T`.
///
/// # Examples
///
/// ```
/// let config = try fromJson5[Config]("{ port: 8080, // dev\n }");
/// ```
public func fromJson5[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Json5.decode(source))
}
