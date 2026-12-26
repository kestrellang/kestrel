// Editing the dependency tables of flock.toml in place, for `flock add` and
// `flock remove`.
//
// The file is edited as text, one line at a time, so comments, blank lines
// and key order everywhere else survive untouched. A new entry goes where
// it keeps a sorted table sorted, or after the last entry otherwise.

module flock.edit

import flock.error.(FlockError)
import flock.manifest.(parseManifest)

/// `text` with `key = value` set in `[<table>]`: an existing entry for the
/// key is replaced, otherwise one is added (and the table too, if missing).
///
/// # Examples
///
/// ```
/// setEntry(text, table: "dependencies", key: "kestrel/swoop", value: "\"^1.2.0\"");
/// // [dependencies]
/// // "kestrel/swoop" = "^1.2.0"
/// ```
public func setEntry(text: String, table table: String, key key: String, value value: String) -> String throws FlockError {
    var lines = splitLines(text);
    try refuseSubTable(lines, table, key);
    let newLine = "\(renderKey(key)) = \(value)";
    guard let some (start, end) = findTable(lines, table) else {
        // No such table yet: add it at the end.
        var out = text.clone();
        if not out.isEmpty and not out.ends(with: "\n") { out.append("\n"); }
        if not out.isEmpty { out.append("\n"); }
        out.append("[\(table)]\n\(newLine)\n");
        return validated(out)
    }
    // Replace an existing entry, keeping its indentation.
    for i in start..<end {
        if entryKey(lines(i)) == .Some(key.clone()) {
            lines(i) = "\(indentOf(lines(i)))\(newLine)";
            return validated(joinLines(lines, text))
        }
    }
    let at = insertionPoint(lines, start, end, key);
    lines.insert(newLine, at: at);
    validated(joinLines(lines, text))
}

/// `text` without `key` in `[<table>]`, or null when it isn't there.
public func removeEntry(text: String, table table: String, key key: String) -> String? throws FlockError {
    var lines = splitLines(text);
    try refuseSubTable(lines, table, key);
    guard let some (start, end) = findTable(lines, table) else { return .Ok(null) }
    for i in start..<end {
        if entryKey(lines(i)) == .Some(key.clone()) {
            let _ = lines.remove(at: i);
            return .Ok(.Some(try validated(joinLines(lines, text))))
        }
    }
    .Ok(null)
}

/// The keys in `[<table>]`, in file order.
public func tableKeys(text: String, table table: String) -> Array[String] {
    let lines = splitLines(text);
    var keys = Array[String]();
    guard let some (start, end) = findTable(lines, table) else { return keys }
    for i in start..<end {
        if let some k = entryKey(lines(i)) { keys.append(k); }
    }
    keys
}

/// A TOML string for `text`.
public func tomlString(text: String) -> String {
    "\"\(text.replaced("\\", with: "\\\\").replaced("\"", with: "\\\""))\""
}

// ============================================================================
// HELPERS
// ============================================================================

/// The edited text, if it still parses as a manifest.
func validated(text: String) -> String throws FlockError {
    match parseManifest(source: text) {
        .Ok(_) => .Ok(text),
        .Err(e) => .Err(FlockError.ManifestParse("the edit would leave flock.toml invalid (\(e.description())); edit it by hand"))
    }
}

/// A dependency written as its own `[dependencies.<key>]` table can't be
/// edited line by line.
func refuseSubTable(lines: Array[String], table: String, key: String) -> () throws FlockError {
    for line in lines {
        let t = line.trimmed().toOwned();
        if t == "[\(table).\(key)]" or t == "[\(table).\(tomlString(key))]" {
            throw FlockError.ManifestParse("\(key) is written as its own [\(table).\(key)] table; edit flock.toml by hand")
        }
    }
    .Ok(())
}

/// The line range of `[<table>]`'s entries: from the line after its header
/// to the next header (or the end).
func findTable(lines: Array[String], table: String) -> (Int64, Int64)? {
    var start: Int64 = -1;
    for i in 0..<lines.count {
        let t = lines(i).trimmed().toOwned();
        if start < 0 {
            if t == "[\(table)]" { start = i + 1; }
            continue
        }
        if t.starts(with: "[") { return .Some((start, i)) }
    }
    if start < 0 { null } else { .Some((start, lines.count)) }
}

/// Where a new `key` goes in lines `start..<end`: at its sorted place when
/// the entries are sorted, else after the last entry. Never after the
/// blank lines and comments that lead into the next table.
func insertionPoint(lines: Array[String], start: Int64, end: Int64, key: String) -> Int64 {
    var keys = Array[(String, Int64)]();
    for i in start..<end {
        if let some k = entryKey(lines(i)) { keys.append((k, i)); }
    }
    if keys.isEmpty { return start }
    var sorted = true;
    for i in 1..<keys.count {
        if keys(i - 1).0 > keys(i).0 { sorted = false; break }
    }
    if sorted {
        for (k, line) in keys {
            if key < k { return line }
        }
    }
    keys.last.unwrap().1 + 1
}

/// The key of an entry line (`name = ...` or `"org/pkg" = ...`); null for
/// blank lines, comments and headers.
func entryKey(line: String) -> String? {
    let t = line.trimmed().toOwned();
    if t.isEmpty or t.starts(with: "#") or t.starts(with: "[") { return null }
    if t.starts(with: "\"") {
        let rest = t.asSlice().subslice(from: 1, to: t.bytes.count);
        guard let some close = rest.firstIndex(of: "\"") else { return null }
        return .Some(rest.subslice(from: 0, to: close.value).toOwned())
    }
    guard let some eq = t.asSlice().firstIndex(of: "=") else { return null }
    .Some(t.asSlice().subslice(from: 0, to: eq.value).trimmed().toOwned())
}

/// A key as TOML writes it: bare when it can be, quoted otherwise.
func renderKey(key: String) -> String {
    for b in key.bytes {
        let bare = (b >= 97 and b <= 122) or (b >= 65 and b <= 90) or (b >= 48 and b <= 57) or b == 45 or b == 95;
        if not bare { return tomlString(key) }
    }
    key.clone()
}

/// The leading spaces and tabs of `line`.
func indentOf(line: String) -> String {
    var n: Int64 = 0;
    while n < line.bytes.count and (line.bytes(n) == 32 or line.bytes(n) == 9) { n = n + 1; }
    line.asSlice().subslice(from: 0, to: n).toOwned()
}

/// The lines of `text`, without their line breaks.
func splitLines(text: String) -> Array[String] {
    var lines = Array[String]();
    for line in text.split(by: "\n") { lines.append(line.toOwned()); }
    // A trailing newline leaves one empty piece; joinLines puts it back.
    if text.ends(with: "\n") { lines.popLast(); }
    lines
}

/// `lines` joined back, ending with a newline when `original` did.
func joinLines(lines: Array[String], original: String) -> String {
    var out = lines.joined(by: "\n");
    if original.ends(with: "\n") or original.isEmpty { out.append("\n"); }
    out
}
