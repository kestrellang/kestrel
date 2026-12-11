/// JSON Lines (NDJSON): one JSON value per line.
///
/// Used for logs, streaming APIs and datasets. As a quill `Format`, a
/// document is an `.Arr` of its lines; `fromJsonLines` and `toJsonLines`
/// go straight between rows and `[T]`. Blank lines are skipped, and a
/// syntax error reports the line it is on in the whole document.
///
/// # Examples
///
/// ```
/// let rows = try fromJsonLines[Event]("{\"id\":1}\n{\"id\":2}\n");
/// let text = try toJsonLines(rows);   // "{\"id\":1}\n{\"id\":2}\n"
/// ```

module quill.json.lines

import quill.value.(Value)
import quill.error.(SerializeError, DeserializeError, SyntaxError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.json.parser.(parseJson)
import quill.json.emitter.(emitJson)

// ============================================================================
// PARSE AND EMIT
// ============================================================================

/// Parses each non-blank line as one JSON value.
///
/// # Errors
///
/// Throws the first line's `SyntaxError`, with its line number counted
/// from the start of `source`.
public func parseJsonLines(source: String) -> [Value] throws SyntaxError {
    var rows: [Value] = [];
    for (index, line) in source.lines.iter().enumerate() {
        if line.trimmed().isEmpty { continue }
        match parseJson(line.toOwned()) {
            .Ok(row) => rows.append(row),
            .Err(e) => {
                var error = e;
                error.line = index + 1;
                throw error
            }
        }
    }
    rows
}

/// Writes each value as compact JSON followed by `\n`.
public func emitJsonLines(rows: &Slice[Value]) -> String {
    var buf = String();
    for row in rows {
        buf.append(emitJson(row));
        buf.append("\n")
    }
    buf
}

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// JSON Lines as a quill `Format`: the document's rows as one `.Arr`.
public struct JsonLines: Format {
    /// JSON Lines is text.
    type Encoded = String

    /// Encodes an `.Arr` with one line per element.
    ///
    /// # Errors
    ///
    /// Throws `.UnsupportedValue` unless the value is an `.Arr`.
    public static func encode(value: Value) -> String throws SerializeError {
        guard let some rows = value.asArray() else {
            throw SerializeError.unsupportedValue("JSON Lines needs an array of rows, got \(value.typeName())")
        }
        emitJsonLines(rows)
    }

    /// Decodes every line into one `.Arr`.
    public static func decode(source: String) -> Value throws DeserializeError {
        match parseJsonLines(source) {
            .Ok(rows) => Value.Arr(rows),
            .Err(e) => throw DeserializeError.syntax(e)
        }
    }

    /// `"application/jsonl"`.
    public static func contentType() -> String { "application/jsonl" }
}

// ============================================================================
// CONVENIENCE API
// ============================================================================

/// Serializes each row and writes it as one line.
public func toJsonLines[T](rows: &Slice[T]) -> String throws SerializeError where T: Serialize {
    var buf = String();
    for row in rows {
        buf.append(emitJson(try row.toValue()));
        buf.append("\n")
    }
    buf
}

/// Parses each non-blank line and deserializes it as `T`. A type error's
/// path starts with the row's 0-based index among the non-blank lines.
public func fromJsonLines[T](source: String) -> [T] throws DeserializeError where T: Deserialize {
    Array[T].fromValue(try JsonLines.decode(source))
}
