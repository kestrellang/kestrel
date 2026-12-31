/// TOML serialization format for the quill framework.
///
/// This module provides `Toml`, a `Format` conformer that encodes and
/// decodes quill `Value` trees as TOML 1.0 text, plus `toToml` and
/// `fromToml`, which combine (de)serialization and encoding in one call.
///
/// # Examples
///
/// ```
/// import quill.toml.(Toml, toToml, fromToml)
///
/// let v = Value.Obj(["name": Value.Str("my-pkg"), "version": Value.Str("0.1.0")]);
/// let text = try Toml.encode(v);   // "name = \"my-pkg\"\nversion = \"0.1.0\"\n"
/// let manifest = try fromToml[Manifest](text);
/// ```

module quill.toml

import quill.value.(Value)
import quill.error.(SerializeError, DeserializeError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.toml.parser.(parseToml)
import quill.toml.emitter.(emitToml)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// TOML as a quill `Format`.
///
/// The value must be an `.Obj` at the top level, since a TOML document
/// is always a table. Dates and times decode as RFC 3339 `.Str`s.
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["debug": Value.Boolean(true)]);
/// try Toml.encode(v);              // "debug = true\n"
/// try Toml.decode("debug = true"); // .Obj(["debug": .Boolean(true)])
/// ```
public struct Toml: Format {
    /// TOML is text.
    type Encoded = String

    /// Encodes a `Value.Obj` as a TOML document.
    ///
    /// # Errors
    ///
    /// Throws for a non-object root, a `.Null` inside an array, or a
    /// `.UInt` (TOML integers are 64-bit signed).
    public static func encode(value: Value) -> String throws SerializeError {
        emitToml(value)
    }

    /// Decodes TOML text into a `Value.Obj`.
    ///
    /// # Errors
    ///
    /// Throws a `.Syntax` `DeserializeError`, with line and column, for
    /// malformed input or a forbidden redefinition.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseToml(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `"application/toml"`.
    public static func contentType() -> String { "application/toml" }
}

// ============================================================================
// CONVENIENCE API
// ============================================================================

/// Serializes any `Serialize` value to TOML. The value must serialize to
/// an `.Obj`.
public func toToml[T](value: T) -> String throws SerializeError where T: Serialize {
    emitToml(try value.toValue())
}

/// Parses TOML text and deserializes it as `T`.
///
/// # Examples
///
/// ```
/// let manifest = try fromToml[Manifest](File.readText("flock.toml").unwrap());
/// ```
public func fromToml[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Toml.decode(source))
}
