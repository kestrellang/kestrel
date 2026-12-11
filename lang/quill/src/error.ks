/// Error types for serialization and deserialization failures.
///
/// Two parallel hierarchies — `SerializeError` / `SerializeErrorKind`
/// for encoding, and `DeserializeError` / `DeserializeErrorKind` for
/// decoding — plus `SyntaxError`, which every text format's parser
/// throws. Deserialization errors carry a `path` that records the key
/// trail from the document root to the failing node, making
/// nested-object errors easy to diagnose.
///
/// # Examples
///
/// ```
/// let e = DeserializeError.typeMismatch(expected: "int", got: "string");
/// e.description();  // "deserialize error: type mismatch: expected int, got string"
///
/// let e2 = SerializeError.custom("overflow");
/// e2.description();  // "serialize error: overflow"
/// ```

module quill.error

// ============================================================================
// SYNTAX ERROR
// ============================================================================

/// Malformed input found by a format's parser, with its 1-based line and
/// column (in characters, not bytes).
///
/// # Examples
///
/// ```
/// let e = SyntaxError(message: "expected ':'", line: 3, column: 9);
/// e.description();  // "line 3, column 9: expected ':'"
/// ```
@derive(Cloneable)
public struct SyntaxError {
    /// What the parser expected or rejected.
    public var message: String

    /// 1-based line of the problem.
    public var line: Int64

    /// 1-based column of the problem, counted in characters.
    public var column: Int64

    /// Returns `line L, column C: message`.
    public func description() -> String {
        "line \(self.line), column \(self.column): \(self.message)"
    }
}

// ============================================================================
// SERIALIZE ERROR
// ============================================================================

/// Discriminant for `SerializeError`, describing what went wrong.
///
/// # Representation
///
/// Tagged enum. Each case carries a single `String` payload with a
/// human-readable message.
@derive(Cloneable)
public enum SerializeErrorKind {
    /// The value has no representation in the target format.
    case UnsupportedValue(String)

    /// A free-form error message.
    case Custom(String)
}

/// An error that occurred while converting a user type to a `Value`, or
/// a `Value` to a format.
///
/// Wraps a `SerializeErrorKind` discriminant. Use the static
/// convenience constructors (`unsupportedValue`, `custom`) rather than
/// building the kind by hand.
///
/// # Examples
///
/// ```
/// let e = SerializeError.unsupportedValue("functions");
/// e.description();  // "serialize error: unsupported value: functions"
/// ```
///
/// # Representation
///
/// A single `kind` field holding the `SerializeErrorKind`.
@derive(Cloneable)
public struct SerializeError {
    /// The discriminated error kind.
    public var kind: SerializeErrorKind

    /// Returns a human-readable description of the error.
    public func description() -> String {
        match self.kind {
            .UnsupportedValue(msg) => "serialize error: unsupported value: \(msg)",
            .Custom(msg) => "serialize error: \(msg)"
        }
    }

    /// Creates an `.UnsupportedValue` error.
    public static func unsupportedValue(message: String) -> SerializeError {
        SerializeError(kind: .UnsupportedValue(message))
    }

    /// Creates a `.Custom` error.
    public static func custom(message: String) -> SerializeError {
        SerializeError(kind: .Custom(message))
    }
}

// ============================================================================
// DESERIALIZE ERROR
// ============================================================================

/// Discriminant for `DeserializeError`, describing what went wrong.
///
/// # Representation
///
/// Tagged enum. `.TypeMismatch` carries two strings (expected, got);
/// `.Syntax` carries the parser's `SyntaxError`; the others carry one
/// string.
@derive(Cloneable)
public enum DeserializeErrorKind {
    /// The input is not well-formed for its format.
    case Syntax(SyntaxError)

    /// Expected one type but got another. The two payloads are the
    /// expected type name and the actual type name.
    case TypeMismatch(String, String)

    /// A required key was not found in the object.
    case MissingKey(String)

    /// The value was syntactically valid but semantically wrong for
    /// the target type (e.g. an out-of-range integer).
    case InvalidValue(String)

    /// A free-form error message.
    case Custom(String)
}

/// An error that occurred while decoding a document or constructing a
/// user type from a `Value`.
///
/// Carries a `kind` discriminant and a `path` — the key names and array
/// indices from the document root to the node where the error was
/// detected. Container conformances extend the path with `prefixed(with:)`
/// as the error propagates up.
///
/// # Examples
///
/// ```
/// let e = DeserializeError.missingKey("name").prefixed(with: "user");
/// e.description();
/// // "deserialize error at user: missing key: name"
/// ```
///
/// # Representation
///
/// Two fields: a `DeserializeErrorKind` and an `Array[String]` path.
@derive(Cloneable)
public struct DeserializeError {
    /// The discriminated error kind.
    public var kind: DeserializeErrorKind

    /// Key trail from the document root to the error site. Empty when
    /// the error is at the top level.
    public var path: Array[String]

    /// Returns a human-readable description including the dotted path
    /// (if any) and the error message.
    ///
    /// # Examples
    ///
    /// ```
    /// DeserializeError.missingKey("port").prefixed(with: "server").description();
    /// // "deserialize error at server: missing key: port"
    /// ```
    public func description() -> String {
        let message = match self.kind {
            .Syntax(e) => "syntax error at \(e.description())",
            .TypeMismatch(expected, got) => "type mismatch: expected \(expected), got \(got)",
            .MissingKey(key) => "missing key: \(key)",
            .InvalidValue(msg) => "invalid value: \(msg)",
            .Custom(msg) => msg.clone()
        };
        if self.path.isEmpty {
            return "deserialize error: \(message)"
        }
        "deserialize error at \(self.path.joined(by: ".")): \(message)"
    }

    /// Returns this error with `segment` (an object key, or an array
    /// index written as decimal) prepended to its path.
    ///
    /// Container conformances call this as an error unwinds through them,
    /// so the outermost container ends up first.
    public consuming func prefixed(with segment: String) -> DeserializeError {
        var error = self;
        error.path.insert(segment, at: 0);
        error
    }

    /// Wraps a parser's `SyntaxError`.
    public static func syntax(error: SyntaxError) -> DeserializeError {
        DeserializeError(kind: .Syntax(error), path: [])
    }

    /// Creates a `.TypeMismatch` error with an empty path.
    public static func typeMismatch(expected expected: String, got got: String) -> DeserializeError {
        DeserializeError(kind: .TypeMismatch(expected, got), path: [])
    }

    /// Creates a `.MissingKey` error with an empty path.
    public static func missingKey(key: String) -> DeserializeError {
        DeserializeError(kind: .MissingKey(key), path: [])
    }

    /// Creates an `.InvalidValue` error with an empty path.
    public static func invalidValue(message: String) -> DeserializeError {
        DeserializeError(kind: .InvalidValue(message), path: [])
    }

    /// Creates a `.Custom` error with an empty path.
    public static func custom(message: String) -> DeserializeError {
        DeserializeError(kind: .Custom(message), path: [])
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend SyntaxError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend SerializeError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend DeserializeError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
