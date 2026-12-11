/// YAML emitter: block style with 2-space indentation.
///
/// Objects become `key: value` lines and arrays `- item` lines; a nested
/// object or array starts on the line after its key, and an object in an
/// array starts on the `-` line. Empty collections are written `{}` and
/// `[]`, and `.Bytes` as a flow sequence of numbers. A string is plain
/// when it reads back as the same string, else double-quoted.

module quill.yaml.emitter

import quill.value.(Value)
import quill.object.(Object)
import quill.yaml.parser.(resolveScalar)

/// Encodes `value` as one YAML document, ending in a line break.
public func emitYaml(value: Value) -> String {
    var buf = String();
    match value {
        .Obj(obj) if not obj.isEmpty => emitMapping(obj, 0, false, buf),
        .Arr(items) if not items.isEmpty => emitSequence(items, 0, false, buf),
        _ => {
            emitScalar(value, buf);
            buf.append("\n")
        }
    };
    buf
}

/// One `key: value` line (or block) per entry. With `inlineFirst`, the
/// first key goes where the cursor is, after a `- `.
func emitMapping(obj: Object, indent: Int64, inlineFirst: Bool, mutating buf: String) {
    for (index, entry) in obj.iter().enumerate() {
        if index > 0 or not inlineFirst { appendIndent(indent, buf) }
        emitString(entry.0, buf);
        buf.append(":");
        match entry.1 {
            .Obj(child) if not child.isEmpty => {
                buf.append("\n");
                emitMapping(child, indent + 2, false, buf)
            },
            .Arr(items) if not items.isEmpty => {
                buf.append("\n");
                emitSequence(items, indent + 2, false, buf)
            },
            _ => {
                buf.append(" ");
                emitScalar(entry.1, buf);
                buf.append("\n")
            }
        }
    }
}

/// One `- item` line (or block) per element.
func emitSequence(items: &Slice[Value], indent: Int64, inlineFirst: Bool, mutating buf: String) {
    for (index, item) in items.iter().enumerate() {
        if index > 0 or not inlineFirst { appendIndent(indent, buf) }
        buf.append("- ");
        match item {
            .Obj(child) if not child.isEmpty => emitMapping(child, indent + 2, true, buf),
            .Arr(nested) if not nested.isEmpty => emitSequence(nested, indent + 2, true, buf),
            _ => {
                emitScalar(item, buf);
                buf.append("\n")
            }
        }
    }
}

func appendIndent(indent: Int64, mutating buf: String) {
    for _ in 0..<indent { buf.append(" ") }
}

/// A value that fits on one line: a scalar or an empty collection.
func emitScalar(value: Value, mutating buf: String) {
    match value {
        .Null => buf.append("null"),
        .Boolean(b) => buf.append(if b { "true" } else { "false" }),
        .Int(n) => buf.append("\(n)"),
        .UInt(n) => buf.append("\(n)"),
        .Float(f) => buf.append(floatText(f)),
        .Str(s) or .Text(s) => emitString(s, buf),
        .Bytes(bytes) => {
            buf.append("[");
            for (index, byte) in bytes.iter().enumerate() {
                if index > 0 { buf.append(", ") }
                buf.append("\(byte)")
            }
            buf.append("]")
        },
        .Arr(_) => buf.append("[]"),
        .Obj(_) => buf.append("{}")
    }
}

/// `.inf`, `-.inf` and `.nan` for non-finite values; otherwise a decimal
/// that reads back as a float, not an integer.
func floatText(f: Float64) -> String {
    if f.isNaN { return ".nan" }
    if f == 1.0 / 0.0 { return ".inf" }
    if f == -1.0 / 0.0 { return "-.inf" }
    let text = "\(f)";
    match resolveScalar(text.clone()) {
        .Float(_) => text,
        _ => text + ".0"
    }
}

/// Writes `text` plain when that reads back as the same string, else
/// double-quoted.
func emitString(text: String, mutating buf: String) {
    if isPlainSafe(text) {
        buf.append(text);
        return;
    }
    buf.append("\"");
    for c in text {
        let code = c.value();
        match c {
            '"' => buf.append("\\\""),
            '\\' => buf.append("\\\\"),
            '\n' => buf.append("\\n"),
            '\t' => buf.append("\\t"),
            '\r' => buf.append("\\r"),
            _ => if needsEscape(code) {
                buf.append(if code <= 0xFF { "\\x" } else { "\\u" });
                buf.append(hex(code, if code <= 0xFF { 2 } else { 4 }))
            } else {
                buf.append(char: c)
            }
        }
    }
    buf.append("\"")
}

/// Control characters, DEL, C1 controls, the line and paragraph
/// separators, and the byte-order mark.
func needsEscape(code: UInt32) -> Bool {
    code < 0x20 or (code >= 0x7F and code <= 0x9F) or code == 0x2028 or code == 0x2029 or code == 0xFEFF
}

func hex(code: UInt32, digits: Int64) -> String {
    let alphabet = "0123456789ABCDEF";
    var out = String();
    var shift = (digits - 1) * 4;
    while shift >= 0 {
        let digit = Int64(from: (code >> shift) & 0xF);
        out.append(alphabet.bytes.substring(digit..<(digit + 1)));
        shift = shift - 4;
    }
    out
}

/// A string can be written plain when it resolves to itself, starts with
/// no indicator, has no surrounding spaces, and holds no `: `, ` #` or
/// character that needs escaping.
func isPlainSafe(text: String) -> Bool {
    guard let some first = text.bytes(checked: 0) else { return false; }
    let last = text.bytes(text.bytes.count - 1);
    if first == ' ' or last == ' ' or last == ':' { return false; }
    if isIndicator(first) or text.starts(with: "...") { return false; }
    if text.contains(": ") or text.contains(" #") { return false; }
    for c in text {
        if c == '\t' or needsEscape(c.value()) { return false; }
    }
    match resolveScalar(text.clone()) {
        .Str(_) => true,
        _ => false
    }
}

func isIndicator(b: UInt8) -> Bool {
    b == '-' or b == '?' or b == ':' or b == ',' or b == '[' or b == ']' or b == '{' or b == '}' or b == '#' or b == '&' or b == '*' or b == '!' or b == '|' or b == '>' or b == '\'' or b == '"' or b == '%' or b == '@' or b == '`'
}
