/// Converts a quill `Value` tree into JSON text.
///
/// `emitJson` writes compact output with no whitespace; `emitJsonPretty`
/// indents by 2 spaces per level and ends with a newline. Both share one
/// walker, so the two layouts can't drift apart.

module quill.json.emitter

import quill.value.(Value)

// ============================================================================
// PUBLIC API
// ============================================================================

/// Converts a `Value` to compact JSON with no extra whitespace.
///
/// Every `Value` has a JSON spelling, so this never fails. `.Bytes`
/// becomes an array of integers, and a non-finite float (NaN or ±∞,
/// which JSON can't express) becomes `null`, as in JavaScript's
/// `JSON.stringify`.
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["x": Value.Int(1), "y": Value.Arr([Value.Null])]);
/// emitJson(v);  // "{\"x\":1,\"y\":[null]}"
/// ```
public func emitJson(value: Value) -> String {
    var buf = String();
    emitValue(value, buf, false, 0);
    buf
}

/// Converts a `Value` to JSON with 2-space indentation and a trailing
/// newline. Empty arrays and objects stay on one line (`[]`, `{}`).
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["name": Value.Str("Alice")]);
/// emitJsonPretty(v);  // "{\n  \"name\": \"Alice\"\n}\n"
/// ```
public func emitJsonPretty(value: Value) -> String {
    var buf = String();
    emitValue(value, buf, true, 0);
    buf.append("\n");
    buf
}

// ============================================================================
// WALKER
// ============================================================================

/// Emits one value. `pretty` turns on newlines and indentation; `depth`
/// is the current nesting level for indenting.
func emitValue(value: Value, mutating buf: String, pretty: Bool, depth: Int64) {
    match value {
        .Null => buf.append("null"),
        .Boolean(b) => buf.append(if b { "true" } else { "false" }),
        .Int(n) => buf.append("\(n)"),
        .UInt(n) => buf.append("\(n)"),
        .Float(f) => emitFloat(f, buf),
        .Str(s) or .Text(s) => emitString(s, buf),
        .Bytes(bytes) => {
            buf.append("[");
            for (index, byte) in bytes.iter().enumerate() {
                if index > 0 { buf.append(",") }
                buf.append("\(byte)")
            }
            buf.append("]")
        },
        .Arr(items) => {
            if items.isEmpty {
                buf.append("[]");
                return;
            }
            buf.append("[");
            for (index, item) in items.iter().enumerate() {
                if index > 0 { buf.append(",") }
                breakLine(buf, pretty, depth + 1);
                emitValue(item, buf, pretty, depth + 1)
            }
            breakLine(buf, pretty, depth);
            buf.append("]")
        },
        .Obj(obj) => {
            if obj.isEmpty {
                buf.append("{}");
                return;
            }
            buf.append("{");
            for (index, (key, item)) in obj.iter().enumerate() {
                if index > 0 { buf.append(",") }
                breakLine(buf, pretty, depth + 1);
                emitString(key, buf);
                buf.append(if pretty { ": " } else { ":" });
                emitValue(item, buf, pretty, depth + 1)
            }
            breakLine(buf, pretty, depth);
            buf.append("}")
        }
    }
}

/// In pretty mode, starts a new line indented for `depth`.
func breakLine(mutating buf: String, pretty: Bool, depth: Int64) {
    if not pretty { return; }
    buf.append("\n");
    for _ in 0..<(depth * 2) {
        buf.append(" ")
    }
}

// ============================================================================
// SCALARS
// ============================================================================

/// Emits a quoted JSON string with all required escapes.
///
/// Escapes `"`, `\`, and control characters (U+0000–U+001F); controls
/// without a short escape use `\u00XX`. Everything else, including
/// non-ASCII, passes through as UTF-8.
func emitString(s: String, mutating buf: String) {
    buf.append("\"");
    // Iterate code points, not bytes: appending each byte of a multi-byte
    // sequence as its own `Char` would re-encode it and mangle the text.
    for c in s {
        match c {
            '"' => buf.append("\\\""),
            '\\' => buf.append("\\\\"),
            '\u{08}' => buf.append("\\b"),
            '\u{0C}' => buf.append("\\f"),
            '\n' => buf.append("\\n"),
            '\r' => buf.append("\\r"),
            '\t' => buf.append("\\t"),
            _ => {
                if c.value() < 0x20 {
                    buf.append("\\u00\(c.value():02x)")
                } else {
                    buf.append(char: c)
                }
            }
        }
    }
    buf.append("\"")
}

/// Emits a float that re-reads as a float: `.0` is appended when the
/// rendering has no `.` or exponent. NaN and ±∞ become `null`.
func emitFloat(f: Float64, mutating buf: String) {
    if f.isNaN or f.isInfinite {
        buf.append("null");
        return;
    }
    let rendered = "\(f)";
    buf.append(rendered);
    if not rendered.contains(where: { it == '.' or it == 'e' or it == 'E' }) {
        buf.append(".0")
    }
}
