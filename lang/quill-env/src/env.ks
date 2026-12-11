/// `.env` (dotenv) files for the quill framework.
///
/// A `.env` file is a list of `KEY=value` lines, decoded into a one-level
/// `Value.Obj` of untyped `.Text` in file order. It follows the common dotenv
/// conventions:
///
/// - `#` starts a comment line; after an unquoted value, ` #` starts an
///   inline comment.
/// - An optional `export ` prefix is ignored.
/// - Unquoted values are trimmed. `'single quotes'` are literal.
///   `"double quotes"` decode `\n`, `\r`, `\t`, `\"` and `\\` and may
///   span lines.
/// - A repeated key keeps its last value.
///
/// `${VAR}` references are left as written: expanding them needs the
/// process environment, which a parser shouldn't read.
///
/// # Examples
///
/// ```
/// let v = try Env.decode("PORT=8080\nexport NAME=\"my app\" # the name\n");
/// // v == .Obj(["PORT": .Text("8080"), "NAME": .Text("my app")])
/// ```

module quill.env

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError, DeserializeError, SyntaxError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.cursor.(TextCursor, isDigit)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// `.env` as a quill `Format`.
public struct Env: Format {
    /// `.env` files are text.
    type Encoded = String

    /// Encodes a flat `.Obj`; see `emitEnv`.
    public static func encode(value: Value) -> String throws SerializeError {
        emitEnv(value)
    }

    /// Decodes a `.env` file; see `parseEnv`.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseEnv(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `.env` has no registered MIME type; it is plain text.
    public static func contentType() -> String { "text/plain" }
}

/// Serializes `value` as a `.env` file. It must serialize to a flat object.
public func toEnv[T](value: T) -> String throws SerializeError where T: Serialize {
    emitEnv(try value.toValue())
}

/// Parses a `.env` file and deserializes it as `T`. Numeric and `Bool`
/// fields parse their text, so `PORT=8080` fills a `UInt16`.
public func fromEnv[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Env.decode(source))
}

// ============================================================================
// PARSE
// ============================================================================

/// Parses a `.env` file into an `.Obj` of `.Text`.
///
/// # Errors
///
/// Throws `SyntaxError` for a line that isn't `KEY=value`, a key that
/// isn't `[A-Za-z_][A-Za-z0-9_.-]*`, an unterminated quote, or text after
/// a closing quote.
public func parseEnv(source: String) -> Value throws SyntaxError {
    var cursor = TextCursor(source);
    var obj = Object();
    loop {
        skipBlank(cursor);
        if cursor.atEnd { break; }
        if cursor.eat('#') {
            skipToLineEnd(cursor);
            continue
        }
        if cursor.eat(literal: "export ") or cursor.eat(literal: "export\t") {
            skipSpaces(cursor);
        }
        let key = try parseKey(cursor);
        skipSpaces(cursor);
        try cursor.expect('=', "'=' after '\(key)'");
        skipSpaces(cursor);
        let value = try parseValue(cursor);
        let _ = obj.insert(key, Value.Text(value));
    }
    Value.Obj(obj)
}

func parseKey(mutating cursor: TextCursor) -> String throws SyntaxError {
    let start = cursor.pos;
    guard let some first = cursor.peek() else {
        throw cursor.error("expected a key")
    }
    if not isKeyStart(first) {
        throw cursor.error("expected a key")
    }
    let _ = cursor.skip(while: { isKeyStart(it) or isDigit(it) or it == '.' or it == '-' });
    cursor.text(from: start)
}

/// Parses the value after `=` through the end of its line.
func parseValue(mutating cursor: TextCursor) -> String throws SyntaxError {
    let quote = cursor.peek();
    if quote != .Some('\'') and quote != .Some('"') {
        return .Ok(parseUnquoted(cursor))
    }
    let value = if quote == .Some('\'') {
        try parseSingleQuoted(cursor)
    } else {
        try parseDoubleQuoted(cursor)
    };
    // After a closing quote only spaces and a comment may follow.
    skipSpaces(cursor);
    if cursor.eat('#') {
        skipToLineEnd(cursor);
    }
    if not (cursor.atEnd or cursor.peek() == .Some('\n') or cursor.peek() == .Some('\r')) {
        throw cursor.error("unexpected text after closing quote")
    }
    value
}

/// An unquoted value: up to the line end or ` #`, trimmed.
func parseUnquoted(mutating cursor: TextCursor) -> String {
    let start = cursor.pos;
    var end = start;
    while let some b = cursor.peek() {
        if b == '\n' or b == '\r' { break; }
        if b == '#' and cursor.pos > start and isSpace(cursor.source.bytes(cursor.pos - 1)) {
            skipToLineEnd(cursor);
            break;
        }
        cursor.advance();
        if not isSpace(b) { end = cursor.pos; }
    }
    cursor.source.bytes.substring(start..<end)
}

/// `'...'`: taken literally.
func parseSingleQuoted(mutating cursor: TextCursor) -> String throws SyntaxError {
    let open = cursor.pos;
    cursor.advance();
    let start = cursor.pos;
    let _ = cursor.skip(while: { it != '\'' });
    if not cursor.eat('\'') {
        throw cursor.error("unterminated single-quoted value", at: open)
    }
    cursor.source.bytes.substring(start..<(cursor.pos - 1))
}

/// `"..."`: decodes `\n \r \t \" \\` (other escapes are kept as written)
/// and may span lines.
func parseDoubleQuoted(mutating cursor: TextCursor) -> String throws SyntaxError {
    let open = cursor.pos;
    cursor.advance();
    var result = String();
    loop {
        let runStart = cursor.pos;
        let _ = cursor.skip(while: { it != '"' and it != '\\' });
        result.append(cursor.text(from: runStart));
        guard let some b = cursor.peek() else {
            throw cursor.error("unterminated double-quoted value", at: open)
        }
        cursor.advance();
        if b == '"' { return .Ok(result) }
        guard let some escaped = cursor.peek() else {
            throw cursor.error("unterminated double-quoted value", at: open)
        }
        cursor.advance();
        match escaped {
            'n' => result.append("\n"),
            'r' => result.append("\r"),
            't' => result.append("\t"),
            '"' => result.append("\""),
            '\\' => result.append("\\"),
            _ => {
                result.append("\\");
                result.append(char: Char(UInt32(from: escaped)).unwrap())
            }
        }
    }
}

func skipSpaces(mutating cursor: TextCursor) {
    let _ = cursor.skip(while: { isSpace(it) });
}

/// Skips spaces and line breaks between entries.
func skipBlank(mutating cursor: TextCursor) {
    let _ = cursor.skip(while: { isSpace(it) or it == '\n' or it == '\r' });
}

func skipToLineEnd(mutating cursor: TextCursor) {
    let _ = cursor.skip(while: { it != '\n' });
}

func isSpace(b: UInt8) -> Bool {
    b == ' ' or b == '\t'
}

func isKeyStart(b: UInt8) -> Bool {
    (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or b == '_'
}

// ============================================================================
// EMIT
// ============================================================================

/// Encodes a flat `.Obj` as one `KEY=value` line per entry.
///
/// Strings, numbers and booleans are written as text; `.Null` is left
/// out. A value is double-quoted, with escapes, when it is empty or holds
/// whitespace, quotes, `#`, `\`, `$` or a line break.
///
/// # Errors
///
/// Throws `SerializeError` if the root isn't `.Obj`, a key isn't a valid
/// `.env` key, or a value is an array, object or bytes.
public func emitEnv(value: Value) -> String throws SerializeError {
    guard let some obj = value.asObject() else {
        throw SerializeError.unsupportedValue("a .env file must be an object, got \(value.typeName())")
    }
    var buf = String();
    for (key, item) in obj.iter() {
        if item.isNull() { continue }
        let text = match item {
            .Str(s) or .Text(s) => s.clone(),
            .Int(n) => "\(n)",
            .UInt(n) => "\(n)",
            .Float(f) => "\(f)",
            .Boolean(b) => if b { "true" } else { "false" },
            _ => throw SerializeError.unsupportedValue(".env value '\(key)' can't hold a \(item.typeName())")
        };
        if not validKey(key) {
            throw SerializeError.unsupportedValue("'\(key)' is not a valid .env key")
        }
        buf.append(key);
        buf.append("=");
        emitValue(text, buf);
        buf.append("\n")
    }
    buf
}

func validKey(key: String) -> Bool {
    guard let some first = key.bytes(checked: 0) else { return false; }
    isKeyStart(first) and key.bytes.all(where: { isKeyStart(it) or isDigit(it) or it == '.' or it == '-' })
}

func emitValue(text: String, mutating buf: String) {
    let plain = not text.isEmpty and text.bytes.all(where: { b in
        b > ' ' and b != '"' and b != '\'' and b != '#' and b != '\\' and b != '$' and b != 0x7F
    });
    if plain {
        buf.append(text);
        return;
    }
    buf.append("\"");
    for c in text {
        match c {
            '"' => buf.append("\\\""),
            '\\' => buf.append("\\\\"),
            '\n' => buf.append("\\n"),
            '\r' => buf.append("\\r"),
            '\t' => buf.append("\\t"),
            _ => buf.append(char: c)
        }
    }
    buf.append("\"")
}
