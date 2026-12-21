/// Converts a quill `Value` tree into TOML text.
///
/// The root must be `.Obj`. Each table writes its plain keys first, then
/// its sub-tables as `[a.b]` sections and its arrays of tables as
/// `[[a.b]]` sections, so the output re-reads to the same tree with the
/// same key order (within each group).
///
/// TOML has no null, so a `.Null` under a key is left out; a `.Null`
/// inside an array, and an integer above `Int64.maxValue`, can't be
/// written and are errors. `.Bytes` becomes an integer array.

module quill.toml.emitter

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError)
import quill.toml.parser.(containsFloatMarker, isBareKeyByte)

// ============================================================================
// PUBLIC API
// ============================================================================

/// Converts a `Value.Obj` to a TOML document.
///
/// # Errors
///
/// Throws `SerializeError` if the root is not `.Obj`, or for a value TOML
/// can't express (see the module docs).
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["name": Value.Str("hello"), "dep": Value.Obj(["path": Value.Str("..")])]);
/// emitToml(v);   // Ok("name = \"hello\"\n\n[dep]\npath = \"..\"\n")
/// ```
public func emitToml(value: Value) -> String throws SerializeError {
    guard let some root = value.asObject() else {
        throw SerializeError.unsupportedValue("a TOML document must be a table, got \(value.typeName())")
    }
    var buf = String();
    try emitTable(root, buf, []);
    buf
}

// ============================================================================
// TABLES
// ============================================================================

/// How a value under a key is written.
enum Placement {
    /// Omitted: `.Null` has no TOML spelling.
    case Skip
    /// `key = value` on the table's own lines.
    case Inline
    /// A `[path.key]` section.
    case Table
    /// One `[[path.key]]` section per element.
    case TableArray
}

func placement(value: Value) -> Placement {
    match value {
        .Null => .Skip,
        .Obj(_) => .Table,
        .Arr(items) => if isTableArray(items) { .TableArray } else { .Inline },
        _ => .Inline
    }
}

/// A non-empty array whose elements are all objects is written as
/// `[[...]]` sections; anything else is an inline array.
func isTableArray(items: [Value]) -> Bool {
    if items.isEmpty { return false; }
    items.all(where: { it.asObject().isSome })
}

/// Writes `table`'s plain keys, then its sections. `path` is the table's
/// own key path (empty for the root).
func emitTable(table: Object, mutating buf: String, path: [String]) -> () throws SerializeError {
    for (key, item) in table.iter() {
        guard let .Inline = placement(item) else { continue }
        emitKey(key, buf);
        buf.append(" = ");
        try emitInline(item, buf);
        buf.append("\n")
    }

    for (key, item) in table.iter() {
        var childPath = path.clone();
        childPath.append(key.clone());
        match placement(item) {
            .Table => {
                let child = item.asObject().unwrap();
                // A table holding only sections needs no header of its own.
                if hasInlineKeys(child) or child.isEmpty {
                    emitHeader(childPath, buf, false);
                }
                try emitTable(child, buf, childPath)
            },
            .TableArray => {
                for element in item.asArray().unwrap().iter() {
                    emitHeader(childPath, buf, true);
                    try emitTable(element.asObject().unwrap(), buf, childPath)
                }
            },
            _ => {}
        }
    }
    .Ok(())
}

func hasInlineKeys(table: Object) -> Bool {
    for (_, item) in table.iter() {
        if let .Inline = placement(item) { return true; }
    }
    false
}

/// Writes a blank line, then `[a.b]` or `[[a.b]]`, quoting keys that
/// aren't bare.
func emitHeader(path: [String], mutating buf: String, isArray: Bool) {
    if not buf.isEmpty { buf.append("\n") }
    buf.append(if isArray { "[[" } else { "[" });
    for (index, key) in path.iter().enumerate() {
        if index > 0 { buf.append(".") }
        emitKey(key, buf)
    }
    buf.append(if isArray { "]]\n" } else { "]\n" })
}

// ============================================================================
// VALUES
// ============================================================================

/// Writes a value in inline form: the right-hand side of `key = ...`, an
/// array element, or an inline-table entry.
func emitInline(value: Value, mutating buf: String) -> () throws SerializeError {
    match value {
        .Null => throw SerializeError.unsupportedValue("TOML has no null"),
        .Boolean(b) => buf.append(if b { "true" } else { "false" }),
        .Int(n) => buf.append("\(n)"),
        .UInt(n) => throw SerializeError.unsupportedValue("\(n) is out of range for a TOML integer"),
        .Float(f) => emitFloat(f, buf),
        .Str(s) or .Text(s) => emitString(s, buf),
        .Bytes(bytes) => {
            buf.append("[");
            for (index, byte) in bytes.iter().enumerate() {
                if index > 0 { buf.append(", ") }
                buf.append("\(byte)")
            }
            buf.append("]")
        },
        .Arr(items) => {
            buf.append("[");
            for (index, item) in items.iter().enumerate() {
                if index > 0 { buf.append(", ") }
                try emitInline(item, buf)
            }
            buf.append("]")
        },
        .Obj(table) => {
            buf.append("{");
            var first = true;
            for (key, item) in table.iter() {
                if item.isNull() { continue }
                buf.append(if first { " " } else { ", " });
                first = false;
                emitKey(key, buf);
                buf.append(" = ");
                try emitInline(item, buf)
            }
            buf.append(if first { "}" } else { " }" })
        }
    };
    .Ok(())
}

/// Writes a float in TOML spelling: `nan`, `inf`, `-inf`, or a number
/// that always carries a `.` or exponent so it doesn't re-read as an
/// integer.
func emitFloat(f: Float64, mutating buf: String) {
    if f.isNaN {
        buf.append("nan");
        return;
    }
    if f.isInfinite {
        buf.append(if f < 0.0 { "-inf" } else { "inf" });
        return;
    }
    let rendered = "\(f)";
    buf.append(rendered);
    if not containsFloatMarker(rendered) {
        buf.append(".0")
    }
}

/// Writes a key bare if it is `[A-Za-z0-9_-]+`, quoted otherwise.
func emitKey(key: String, mutating buf: String) {
    if not key.isEmpty and key.bytes.all(where: { isBareKeyByte(it) }) {
        buf.append(key)
    } else {
        emitString(key, buf)
    }
}

/// Writes a basic string, escaping `"`, `\` and every control character.
func emitString(s: String, mutating buf: String) {
    buf.append("\"");
    for c in s {
        match c {
            '"' => buf.append("\\\""),
            '\\' => buf.append("\\\\"),
            '\n' => buf.append("\\n"),
            '\r' => buf.append("\\r"),
            '\t' => buf.append("\\t"),
            '\u{08}' => buf.append("\\b"),
            '\u{0C}' => buf.append("\\f"),
            _ => {
                if c.value() < 0x20 or c.value() == 0x7F {
                    buf.append("\\u\(c.value():04X)")
                } else {
                    buf.append(char: c)
                }
            }
        }
    }
    buf.append("\"")
}
