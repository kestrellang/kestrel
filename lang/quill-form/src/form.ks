/// `application/x-www-form-urlencoded` for the quill framework: HTML form
/// bodies and URL query strings.
///
/// A form is a flat list of `key=value` pairs, so it maps onto a
/// one-level `Value.Obj` of untyped `.Text`. A key that appears more
/// than once becomes an `.Arr` of its values, in order. A form carries
/// no types, so nothing is guessed: `.Text` becomes whatever the target
/// field asks for, so `page=2` fills an `Int64` and `zip=02139` a
/// `String` with its leading zero.
///
/// # Examples
///
/// ```
/// let v = try Form.decode("q=kestrel+lang&tag=a&tag=b");
/// // v == .Obj(["q": .Text("kestrel lang"), "tag": .Arr([.Text("a"), .Text("b")])])
///
/// try Form.encode(v);   // "q=kestrel+lang&tag=a&tag=b"
/// ```

module quill.form

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError, DeserializeError, SyntaxError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.cursor.(TextCursor, isDigit, hexDigitValue)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// Form encoding as a quill `Format`.
public struct Form: Format {
    /// Form bodies are text.
    type Encoded = String

    /// Encodes a flat `.Obj`; see `emitForm`.
    public static func encode(value: Value) -> String throws SerializeError {
        emitForm(value)
    }

    /// Decodes a form body or query string; see `parseForm`.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseForm(source).mapErr { DeserializeError.syntax(it) }
    }

    /// `"application/x-www-form-urlencoded"`.
    public static func contentType() -> String { "application/x-www-form-urlencoded" }
}

/// Serializes `value` as a form body. It must serialize to a flat object.
public func toForm[T](value: T) -> String throws SerializeError where T: Serialize {
    emitForm(try value.toValue())
}

/// Parses a form body or query string and deserializes it as `T`.
/// Numeric and `Bool` fields parse their text; an empty value is `null`
/// for an optional field.
public func fromForm[T](source: String) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Form.decode(source))
}

// ============================================================================
// PARSE
// ============================================================================

/// Parses `a=1&b=two+words&a=3` into an `.Obj` of `.Text`.
///
/// `+` decodes to a space and `%XX` to a byte. A pair without `=` has an
/// empty value; empty pairs (`a=1&&b=2`) are skipped. A leading `?` is
/// not part of the grammar: strip it first.
///
/// # Errors
///
/// Throws `SyntaxError` for a `%` not followed by two hex digits, or for
/// percent-escapes that decode to invalid UTF-8.
public func parseForm(source: String) -> Value throws SyntaxError {
    var cursor = TextCursor(source);
    var obj = Object();
    while not cursor.atEnd {
        if cursor.eat('&') { continue }
        let key = try decodeComponent(cursor, stopAtEquals: true);
        let value = if cursor.eat('=') {
            try decodeComponent(cursor, stopAtEquals: false)
        } else {
            String()
        };
        addPair(obj, key, value);
    }
    Value.Obj(obj)
}

/// Adds a pair, turning a repeated key's value into an array.
func addPair(mutating obj: Object, key: String, value: String) {
    let merged = match obj(key) {
        null => Value.Text(value),
        some .Arr(items) => {
            var more = items;
            more.append(Value.Text(value));
            Value.Arr(more)
        },
        some first => Value.Arr([first, Value.Text(value)])
    };
    let _ = obj.insert(key, merged);
}

/// Decodes one key or value up to `&` (and `=` for keys).
func decodeComponent(mutating cursor: TextCursor, stopAtEquals stopAtEquals: Bool) -> String throws SyntaxError {
    let start = cursor.pos;
    var bytes: [UInt8] = [];
    while let some b = cursor.peek() {
        if b == '&' or (stopAtEquals and b == '=') { break; }
        if b == '+' {
            bytes.append(' ');
            cursor.advance();
            continue
        }
        if b != '%' {
            bytes.append(b);
            cursor.advance();
            continue
        }
        let high = cursor.peek(at: 1).andThen { hexDigitValue(it) };
        let low = cursor.peek(at: 2).andThen { hexDigitValue(it) };
        guard let some h = high, let some l = low else {
            throw cursor.error("'%' must be followed by two hex digits")
        }
        bytes.append(UInt8(truncating: h * 16 + l));
        cursor.advance(by: 3);
    }
    guard let some text = String(fromUtf8: bytes.asSlice()) else {
        throw cursor.error("percent-escapes decode to invalid UTF-8", at: start)
    }
    text
}

// ============================================================================
// EMIT
// ============================================================================

/// Encodes a flat `.Obj` as `key=value` pairs joined by `&`.
///
/// Strings, numbers and booleans are written as text; an `.Arr` of them
/// repeats its key once per element; `.Null` is left out. Everything but
/// `A-Z a-z 0-9 * - . _` is percent-encoded, and spaces become `+`.
///
/// # Errors
///
/// Throws `SerializeError` if the root isn't `.Obj`, or for a nested
/// object, nested array, or bytes value, which forms can't express.
public func emitForm(value: Value) -> String throws SerializeError {
    guard let some obj = value.asObject() else {
        throw SerializeError.unsupportedValue("a form must be an object, got \(value.typeName())")
    }
    var buf = String();
    for (key, item) in obj.iter() {
        match item {
            .Null => {},
            .Arr(items) => {
                for element in items.iter() {
                    try appendPair(buf, key, element)
                }
            },
            _ => try appendPair(buf, key, item)
        }
    }
    buf
}

func appendPair(mutating buf: String, key: String, value: Value) -> () throws SerializeError {
    let text = match value {
        .Str(s) or .Text(s) => s.clone(),
        .Int(n) => "\(n)",
        .UInt(n) => "\(n)",
        .Float(f) => "\(f)",
        .Boolean(b) => if b { "true" } else { "false" },
        _ => throw SerializeError.unsupportedValue("form field '\(key)' can't hold a \(value.typeName())")
    };
    if not buf.isEmpty { buf.append("&") }
    encodeComponent(key, buf);
    buf.append("=");
    encodeComponent(text, buf);
    .Ok(())
}

/// Percent-encodes per the WHATWG URL spec's form serializer.
func encodeComponent(text: String, mutating buf: String) {
    for b in text.bytes {
        if isUnreserved(b) {
            buf.append(char: Char(UInt32(from: b)).unwrap())
        } else if b == ' ' {
            buf.append("+")
        } else {
            buf.append("%\(b:02X)")
        }
    }
}

func isUnreserved(b: UInt8) -> Bool {
    (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9')
        or b == '*' or b == '-' or b == '.' or b == '_'
}
