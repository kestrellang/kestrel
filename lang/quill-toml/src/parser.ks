/// TOML 1.0 parser for the quill framework.
///
/// Reads the whole grammar: bare, quoted and dotted keys; `[tables]` and
/// `[[arrays of tables]]`; basic, literal and multiline strings; decimal,
/// hex, octal and binary integers; floats with `inf`/`nan`; multiline
/// arrays; inline tables; and dates and times. quill has no datetime
/// value, so dates and times decode as `.Str` holding their RFC 3339
/// text (`1979-05-27T07:32:00Z`).
///
/// The document is built in an arena of `TomlNode`s first, so the
/// redefinition rules (a key set twice, a table header repeated, a value
/// extended as a table) can be checked as it goes, then converted to a
/// `Value` once at the end.
///
/// # Examples
///
/// ```
/// let v = try parseToml("[server]\nhost = \"a\"\nports = [80, 443]\n");
/// // v == Value.Obj(["server": Value.Obj(["host": .Str("a"), "ports": .Arr([.Int(80), .Int(443)])])])
/// ```

module quill.toml.parser

import quill.value.(Value)
import quill.object.(Object)
import quill.cursor.(TextCursor)
import quill.error.(SyntaxError)

// ============================================================================
// PUBLIC API
// ============================================================================

/// Parses a TOML document into a `Value.Obj`, keeping key order.
///
/// # Errors
///
/// Throws `SyntaxError`, with line and column, for any grammar violation
/// and for redefinitions TOML forbids: a duplicate key, a repeated table
/// header, or a header or dotted key that reopens a value or inline table.
public func parseToml(source: String) -> Value throws SyntaxError {
    var parser = TomlParser(cursor: TextCursor(source), nodes: [TomlNode.table()]);
    try parser.parseDocument();
    parser.toValue(0)
}

// ============================================================================
// DOCUMENT TREE
// ============================================================================

/// What a node in the arena holds.
@derive(Cloneable)
enum NodeKind {
    /// A table: `[header]`, a dotted-key prefix, or an inline table.
    case Table
    /// An array of tables, from `[[header]]`; its elements are `items`.
    case TableArray
    /// A finished value: scalar, inline array, or inline table.
    case Leaf
}

/// One table, array of tables, or value in the document being built.
@derive(Cloneable)
struct TomlNode {
    var kind: NodeKind
    /// Child keys in insertion order (tables only).
    var keys: [String]
    /// Child key to node index (tables only).
    var children: [String: Int64]
    /// Element node indices (arrays of tables only).
    var items: [Int64]
    /// The value (leaves only).
    var leaf: Value
    /// Set once a `[header]` names this table, so a second one is an error.
    var hasHeader: Bool

    static func table() -> TomlNode {
        TomlNode(kind: .Table, keys: [], children: [:], items: [], leaf: .Null, hasHeader: false)
    }

    static func tableArray() -> TomlNode {
        TomlNode(kind: .TableArray, keys: [], children: [:], items: [], leaf: .Null, hasHeader: false)
    }

    static func value(leaf: Value) -> TomlNode {
        TomlNode(kind: .Leaf, keys: [], children: [:], items: [], leaf: leaf, hasHeader: false)
    }
}

// ============================================================================
// PARSER
// ============================================================================

struct TomlParser {
    var cursor: TextCursor
    var nodes: [TomlNode]

    // ------------------------------------------------------------------------
    // Document structure
    // ------------------------------------------------------------------------

    /// Parses every line: headers switch the current table, key/value
    /// pairs fill it.
    mutating func parseDocument() -> () throws SyntaxError {
        var current: Int64 = 0;
        loop {
            self.skipBlankLines();
            guard let some b = self.cursor.peek() else { break; }
            if b == '[' {
                current = try self.parseHeader();
            } else {
                try self.parseKeyValue(into: current);
            }
            try self.expectLineEnd();
        }
        .Ok(())
    }

    /// Parses `[a.b]` or `[[a.b]]` and returns the table it opens.
    mutating func parseHeader() -> Int64 throws SyntaxError {
        let start = self.cursor.pos;
        self.cursor.advance();
        let isArray = self.cursor.eat('[');
        self.skipSpaces();
        let path = try self.parseKeyPath();
        self.skipSpaces();
        try self.cursor.expect(']', "']' to close table header");
        if isArray {
            try self.cursor.expect(']', "']]' to close array-of-tables header");
        }

        // Every segment but the last is walked (or created) as a table.
        var parent: Int64 = 0;
        for index in 0..<(path.count - 1) {
            parent = try self.descend(parent, path(index), at: start);
        }
        let last = path(path.count - 1);

        if isArray {
            let array = match self.child(parent, last) {
                some existing => {
                    guard let .TableArray = self.kind(existing) else {
                        throw self.cursor.error("'\(last)' is already defined and is not an array of tables", at: start)
                    }
                    existing
                },
                null => self.addChild(parent, last, TomlNode.tableArray())
            };
            let element = self.addNode(TomlNode.table());
            self.nodes(array).items.append(element);
            return .Ok(element)
        }

        let table = match self.child(parent, last) {
            some existing => {
                guard let .Table = self.kind(existing) else {
                    throw self.cursor.error("'\(last)' is already defined and is not a table", at: start)
                }
                if self.nodes(existing).hasHeader {
                    throw self.cursor.error("table '\(last)' is defined twice", at: start)
                }
                existing
            },
            null => self.addChild(parent, last, TomlNode.table())
        };
        self.nodes(table).hasHeader = true;
        table
    }

    /// Parses `key.path = value` into the table at `table`.
    mutating func parseKeyValue(into table: Int64) -> () throws SyntaxError {
        let start = self.cursor.pos;
        let path = try self.parseKeyPath();
        self.skipSpaces();
        try self.cursor.expect('=', "'=' after key");
        self.skipSpaces();
        let value = try self.parseValue();

        var parent = table;
        for index in 0..<(path.count - 1) {
            parent = try self.descend(parent, path(index), at: start);
        }
        let last = path(path.count - 1);
        if self.nodes(parent).children.contains(last) {
            throw self.cursor.error("duplicate key '\(last)'", at: start)
        }
        let _ = self.addChild(parent, last, TomlNode.value(value));
        .Ok(())
    }

    /// The table under `key` in `parent`, created if missing. An array of
    /// tables resolves to its last element, as TOML specifies.
    mutating func descend(parent: Int64, key: String, at offset: Int64) -> Int64 throws SyntaxError {
        guard let some existing = self.child(parent, key) else {
            return .Ok(self.addChild(parent, key, TomlNode.table()))
        }
        match self.kind(existing) {
            .Table => .Ok(existing),
            .TableArray => .Ok(self.nodes(existing).items.last.unwrap()),
            .Leaf => throw self.cursor.error("'\(key)' is already a value and cannot hold keys", at: offset)
        }
    }

    /// The node index under `key` in table `parent`, if any.
    func child(parent: Int64, key: String) -> Int64? {
        self.nodes(parent).children(key)
    }

    /// The kind of node `index`.
    func kind(index: Int64) -> NodeKind {
        self.nodes(index).kind.clone()
    }

    mutating func addNode(node: TomlNode) -> Int64 {
        self.nodes.append(node);
        self.nodes.count - 1
    }

    mutating func addChild(parent: Int64, key: String, node: TomlNode) -> Int64 {
        let index = self.addNode(node);
        self.nodes(parent).keys.append(key.clone());
        let _ = self.nodes(parent).children.insert(key, index);
        index
    }

    /// Converts the subtree at `index` into a `Value`.
    func toValue(index: Int64) -> Value {
        let node = &self.nodes(index);
        match node.kind {
            .Leaf => node.leaf.clone(),
            .TableArray => {
                var items: [Value] = [];
                for item in node.items.iter() {
                    items.append(self.toValue(item))
                }
                Value.Arr(items)
            },
            .Table => {
                var obj = Object();
                for key in node.keys.iter() {
                    let _ = obj.insert(key.clone(), self.toValue(node.children(unwrap: key)));
                }
                Value.Obj(obj)
            }
        }
    }

    // ------------------------------------------------------------------------
    // Whitespace, comments, line ends
    // ------------------------------------------------------------------------

    mutating func skipSpaces() {
        let _ = self.cursor.skip(while: { it == ' ' or it == '\t' });
    }

    /// Skips a `#` comment up to (not including) the line end.
    mutating func skipComment() -> () throws SyntaxError {
        if not self.cursor.eat('#') { return .Ok(()) }
        while let some b = self.cursor.peek() {
            if b == '\n' or b == '\r' { break; }
            if b < 0x20 and b != '\t' {
                throw self.cursor.error("control character in comment")
            }
            self.cursor.advance();
        }
        .Ok(())
    }

    /// Consumes `\n` or `\r\n`; `true` if there was one.
    mutating func eatNewline() -> Bool {
        if self.cursor.eat('\n') { return true; }
        if self.cursor.looks(at: "\r\n") {
            self.cursor.advance(by: 2);
            return true;
        }
        false
    }

    /// Skips spaces, comments and empty lines between statements.
    mutating func skipBlankLines() {
        loop {
            self.skipSpaces();
            if self.cursor.peek() == .Some('#') {
                // Comment errors resurface in `expectLineEnd`; stop here.
                if self.skipComment().isErr { return; }
            }
            if not self.eatNewline() { return; }
        }
    }

    /// After a statement: optional spaces and comment, then a newline or
    /// the end of input.
    mutating func expectLineEnd() -> () throws SyntaxError {
        self.skipSpaces();
        try self.skipComment();
        if self.cursor.atEnd or self.eatNewline() { return .Ok(()) }
        throw self.cursor.error("expected a newline after the value")
    }

    /// Skips whitespace, newlines and comments inside an array.
    mutating func skipArrayFiller() -> () throws SyntaxError {
        loop {
            self.skipSpaces();
            try self.skipComment();
            if not self.eatNewline() { return .Ok(()) }
        }
    }

    // ------------------------------------------------------------------------
    // Keys
    // ------------------------------------------------------------------------

    /// Parses `a`, `"a b"`, `'a'`, or a dotted path of them.
    mutating func parseKeyPath() -> [String] throws SyntaxError {
        var path: [String] = [try self.parseSimpleKey()];
        loop {
            let save = self.cursor.pos;
            self.skipSpaces();
            if not self.cursor.eat('.') {
                self.cursor.pos = save;
                return .Ok(path)
            }
            self.skipSpaces();
            path.append(try self.parseSimpleKey())
        }
    }

    mutating func parseSimpleKey() -> String throws SyntaxError {
        match self.cursor.peek() {
            some '"' => self.parseBasicString(),
            some '\'' => self.parseLiteralString(),
            _ => {
                let start = self.cursor.pos;
                if self.cursor.skip(while: { isBareKeyByte(it) }) == 0 {
                    throw self.cursor.error("expected a key")
                }
                .Ok(self.cursor.text(from: start))
            }
        }
    }

    // ------------------------------------------------------------------------
    // Values
    // ------------------------------------------------------------------------

    mutating func parseValue() -> Value throws SyntaxError {
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("expected a value")
        }
        match b {
            '"' => .Ok(Value.Str(try self.parseBasicOrMultiline())),
            '\'' => .Ok(Value.Str(try self.parseLiteralOrMultiline())),
            '[' => self.parseArray(),
            '{' => self.parseInlineTable(),
            't' => self.parseKeyword("true", Value.Boolean(true)),
            'f' => self.parseKeyword("false", Value.Boolean(false)),
            _ => self.parseNumberOrDate()
        }
    }

    mutating func parseKeyword(word: String, value: Value) -> Value throws SyntaxError {
        if not self.cursor.eat(literal: word) {
            throw self.cursor.error("expected a value")
        }
        value
    }

    /// Parses `[v, v, ...]`; newlines, comments and a trailing comma are
    /// allowed between elements.
    mutating func parseArray() -> Value throws SyntaxError {
        self.cursor.advance();
        var items: [Value] = [];
        loop {
            try self.skipArrayFiller();
            if self.cursor.eat(']') { break; }
            items.append(try self.parseValue());
            try self.skipArrayFiller();
            if self.cursor.eat(']') { break; }
            try self.cursor.expect(',', "',' or ']' in array");
        }
        Value.Arr(items)
    }

    /// Parses `{ k = v, ... }` on one line. Dotted keys nest, and
    /// duplicates are errors, exactly as in a table.
    mutating func parseInlineTable() -> Value throws SyntaxError {
        self.cursor.advance();
        let table = self.addNode(TomlNode.table());
        self.skipSpaces();
        if not self.cursor.eat('}') {
            loop {
                self.skipSpaces();
                try self.parseKeyValue(into: table);
                self.skipSpaces();
                if self.cursor.eat('}') { break; }
                try self.cursor.expect(',', "',' or '}' in inline table");
            }
        }
        // The arena node is never reachable by name, so later headers
        // can't extend it: the finished value is stored as a leaf.
        self.toValue(table)
    }

    // ------------------------------------------------------------------------
    // Strings
    // ------------------------------------------------------------------------

    mutating func parseBasicOrMultiline() -> String throws SyntaxError {
        if self.cursor.looks(at: "\"\"\"") {
            return self.parseMultilineBasicString()
        }
        self.parseBasicString()
    }

    mutating func parseLiteralOrMultiline() -> String throws SyntaxError {
        if self.cursor.looks(at: "'''") {
            return self.parseMultilineLiteralString()
        }
        self.parseLiteralString()
    }

    /// `"..."` with escapes, on one line.
    mutating func parseBasicString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance();
        var result = String();
        loop {
            let runStart = self.cursor.pos;
            let _ = self.cursor.skip(while: { it != '"' and it != '\\' and isStringByte(it) });
            result.append(self.cursor.text(from: runStart));
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated string", at: open)
            }
            if b == '"' {
                self.cursor.advance();
                return .Ok(result)
            }
            if b != '\\' {
                throw self.cursor.error("unterminated string or control character in string", at: open)
            }
            result.append(char: try self.parseEscape())
        }
    }

    /// `"""..."""`: may span lines; a newline right after the opening
    /// quotes is dropped, and `\` at a line end swallows the line break
    /// and the next line's leading whitespace.
    mutating func parseMultilineBasicString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance(by: 3);
        let _ = self.eatNewline();
        var result = String();
        loop {
            let runStart = self.cursor.pos;
            let _ = self.cursor.skip(while: { it != '"' and it != '\\' and (isStringByte(it) or it == '\n' or it == '\r') });
            result.append(self.cursor.text(from: runStart));
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated multiline string", at: open)
            }
            if b == '"' {
                if self.closeMultiline('"', result) { return .Ok(result) }
                continue
            }
            if b != '\\' {
                throw self.cursor.error("control character in string")
            }
            if self.eatLineEndingBackslash() { continue }
            result.append(char: try self.parseEscape())
        }
    }

    /// `'...'`: no escapes, one line.
    mutating func parseLiteralString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance();
        let start = self.cursor.pos;
        let _ = self.cursor.skip(while: { it != '\'' and isStringByte(it) });
        if not self.cursor.eat('\'') {
            throw self.cursor.error("unterminated literal string", at: open)
        }
        .Ok(self.cursor.source.bytes.substring(start..<(self.cursor.pos - 1)))
    }

    /// `'''...'''`: no escapes, may span lines.
    mutating func parseMultilineLiteralString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance(by: 3);
        let _ = self.eatNewline();
        var result = String();
        loop {
            let runStart = self.cursor.pos;
            let _ = self.cursor.skip(while: { it != '\'' and (isStringByte(it) or it == '\n' or it == '\r') });
            result.append(self.cursor.text(from: runStart));
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated multiline literal string", at: open)
            }
            if b != '\'' {
                throw self.cursor.error("control character in string")
            }
            if self.closeMultiline('\'', result) { return .Ok(result) }
        }
    }

    /// At a run of `quote` bytes inside a multiline string: three or more
    /// close it (up to two extra belong to the content, so `""""` ends
    /// with one `"`); fewer are content. Returns `true` once closed.
    mutating func closeMultiline(quote: UInt8, mutating result: String) -> Bool {
        let count = self.cursor.skip(while: { it == quote });
        let content = if count >= 3 { count - 3 } else { count };
        for _ in 0..<content {
            result.append(char: if quote == '"' { '"' } else { '\'' })
        }
        count >= 3
    }

    /// At `\` in a multiline basic string: if only whitespace follows on
    /// the line, consumes it, the newline, and any following whitespace
    /// and newlines.
    mutating func eatLineEndingBackslash() -> Bool {
        let save = self.cursor.pos;
        self.cursor.advance();
        self.skipSpaces();
        if not self.eatNewline() {
            self.cursor.pos = save;
            return false;
        }
        loop {
            self.skipSpaces();
            if not self.eatNewline() { return true; }
        }
    }

    /// At `\`: decodes one escape sequence.
    mutating func parseEscape() -> Char throws SyntaxError {
        let start = self.cursor.pos;
        self.cursor.advance();
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unterminated escape")
        }
        self.cursor.advance();
        match b {
            '"' => .Ok('"'),
            '\\' => .Ok('\\'),
            'b' => .Ok('\u{08}'),
            'f' => .Ok('\u{0C}'),
            'n' => .Ok('\n'),
            'r' => .Ok('\r'),
            't' => .Ok('\t'),
            'u' => self.parseUnicodeEscape(4, start),
            'U' => self.parseUnicodeEscape(8, start),
            _ => throw self.cursor.error("invalid escape sequence", at: start)
        }
    }

    /// Reads `digits` hex digits naming a Unicode scalar value.
    mutating func parseUnicodeEscape(digits: Int64, start: Int64) -> Char throws SyntaxError {
        var scalar: Int64 = 0;
        for _ in 0..<digits {
            guard let some digit = self.cursor.peek().andThen { hexValue(it) } else {
                throw self.cursor.error("expected \(digits) hex digits in unicode escape")
            }
            self.cursor.advance();
            scalar = scalar * 16 + digit
        }
        guard let some c = Char(UInt32(truncating: scalar)) else {
            throw self.cursor.error("unicode escape is not a scalar value", at: start)
        }
        c
    }

    // ------------------------------------------------------------------------
    // Numbers, dates and times
    // ------------------------------------------------------------------------

    /// Scans one number-ish token and classifies it: date/time, special
    /// float, prefixed integer, float, or decimal integer.
    mutating func parseNumberOrDate() -> Value throws SyntaxError {
        let start = self.cursor.pos;
        if looksLikeDate(self.cursor) {
            return .Ok(Value.Str(try self.parseDateTime()))
        }
        let _ = self.cursor.skip(while: { isNumberByte(it) });
        let token = self.cursor.text(from: start);
        if token.isEmpty {
            throw self.cursor.error("expected a value")
        }
        guard let some value = numberValue(token) else {
            throw self.cursor.error("invalid number '\(token)'", at: start)
        }
        value
    }

    /// Scans a date, time or date-time and returns its RFC 3339 text
    /// (a space separator becomes `T`, lowercase `t`/`z` become uppercase).
    mutating func parseDateTime() -> String throws SyntaxError {
        let start = self.cursor.pos;
        var text = String();
        // Full date `YYYY-MM-DD`, unless this is a bare time.
        let hasDate = self.cursor.peek(at: 4) == .Some('-');
        if hasDate {
            try self.copyPattern("dddd-dd-dd", text, start);
            let separator = self.cursor.peek();
            let timeFollows = self.cursor.peek(at: 1).map { isDigit(it) } ?? false;
            if (separator == .Some('T') or separator == .Some('t') or separator == .Some(' ')) and timeFollows {
                self.cursor.advance();
                text.append("T");
            } else {
                return .Ok(text)
            }
        }
        try self.copyPattern("dd:dd:dd", text, start);
        if self.cursor.peek() == .Some('.') {
            let fractionStart = self.cursor.pos;
            self.cursor.advance();
            if self.cursor.skip(while: { isDigit(it) }) == 0 {
                throw self.cursor.error("expected digits after '.' in time")
            }
            text.append(self.cursor.text(from: fractionStart));
        }
        if not hasDate { return .Ok(text) }
        // Optional offset: `Z` or `±HH:MM`.
        match self.cursor.peek() {
            some 'Z' => { self.cursor.advance(); text.append("Z"); },
            some 'z' => { self.cursor.advance(); text.append("Z"); },
            some '+' => { try self.copyPattern("+dd:dd", text, start); },
            some '-' => { try self.copyPattern("-dd:dd", text, start); },
            _ => {}
        };
        text
    }

    /// Copies bytes matching `pattern`, where `d` is any digit and every
    /// other byte must match itself.
    mutating func copyPattern(pattern: String, mutating text: String, start: Int64) -> () throws SyntaxError {
        for expected in pattern.bytes {
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("incomplete date or time", at: start)
            }
            let ok = if expected == 'd' { isDigit(b) } else { b == expected };
            if not ok {
                throw self.cursor.error("invalid date or time", at: start)
            }
            self.cursor.advance();
        }
        text.append(self.cursor.source.bytes.substring((self.cursor.pos - pattern.bytes.count)..<self.cursor.pos));
        .Ok(())
    }
}

// ============================================================================
// NUMBER CLASSIFICATION
// ============================================================================

/// The `Value` for a TOML number token, or `null` if it isn't valid TOML.
func numberValue(token: String) -> Value? {
    if let some special = specialFloat(token) {
        return .Some(Value.Float(special))
    }
    if token.starts(with: "0x") { return prefixedInteger(token, 16) }
    if token.starts(with: "0o") { return prefixedInteger(token, 8) }
    if token.starts(with: "0b") { return prefixedInteger(token, 2) }

    guard let some digits = withoutSeparators(token) else { return null; }
    if containsFloatMarker(token) {
        if not validFloat(digits) { return null; }
        return Float64(parsing: digits).map { Value.Float(it) }
    }
    if hasLeadingZero(digits) { return null; }
    Int64(parsing: digits).map { Value.Int(it) }
}

/// `inf`, `nan`, with an optional sign.
func specialFloat(token: String) -> Float64? {
    let unsigned = if token.starts(with: "+") or token.starts(with: "-") {
        token.asSlice().subslice(from: 1, to: token.bytes.count).toOwned()
    } else {
        token.clone()
    };
    let negative = token.starts(with: "-");
    if unsigned == "inf" {
        return .Some(if negative { -1.0 / 0.0 } else { 1.0 / 0.0 })
    }
    if unsigned == "nan" {
        return .Some(0.0 / 0.0)
    }
    null
}

/// `0x`/`0o`/`0b` integers: no sign, underscores only between digits.
func prefixedInteger(token: String, radix: Int64) -> Value? {
    let body = token.asSlice().subslice(from: 2, to: token.bytes.count).toOwned();
    guard let some digits = withoutSeparators(body) else { return null; }
    if digits.isEmpty or digits.starts(with: "+") or digits.starts(with: "-") { return null; }
    Int64(parsing: digits, radix: radix).map { Value.Int(it) }
}

/// Removes `_` digit separators, or `null` if one isn't between two
/// digits (TOML forbids `_1`, `1_`, `1__2`).
func withoutSeparators(token: String) -> String? {
    let bytes = token.bytes;
    var result: [UInt8] = [];
    for index in 0..<bytes.count {
        let b = bytes(index);
        if b != '_' {
            result.append(b);
            continue
        }
        let before = bytes(checked: index - 1).map { isHexDigit(it) } ?? false;
        let after = bytes(checked: index + 1).map { isHexDigit(it) } ?? false;
        if not (before and after) { return null; }
    }
    .Some(String(fromUtf8Unchecked: result))
}

/// A decimal integer part may not start with `0` unless it is `0`.
func hasLeadingZero(digits: String) -> Bool {
    let bytes = digits.bytes;
    let start = if bytes.count > 0 and (bytes(0) == '+' or bytes(0) == '-') { 1 } else { 0 };
    bytes.count - start > 1 and bytes(start) == '0' and isDigit(bytes(start + 1))
}

/// TOML floats need digits on both sides of `.` and an integer part
/// without a leading zero.
func validFloat(digits: String) -> Bool {
    let bytes = digits.bytes;
    for index in 0..<bytes.count {
        if bytes(index) != '.' { continue }
        let before = bytes(checked: index - 1).map { isDigit(it) } ?? false;
        let after = bytes(checked: index + 1).map { isDigit(it) } ?? false;
        if not (before and after) { return false; }
    }
    // The integer part ends at the first `.`, `e` or `E`.
    var end: Int64 = 0;
    while end < bytes.count and bytes(end) != '.' and bytes(end) != 'e' and bytes(end) != 'E' {
        end = end + 1;
    }
    not hasLeadingZero(bytes.substring(0..<end))
}

/// Returns `true` if the string contains `.`, `e`, or `E` (float
/// indicators). The emitter uses it to decide whether a rendered float
/// needs a `.0` so it doesn't re-read as an integer.
public func containsFloatMarker(s: String) -> Bool {
    s.contains(where: { it == '.' or it == 'e' or it == 'E' })
}

/// `true` at `YYYY-` or `HH:`, the starts of a date or a time.
func looksLikeDate(cursor: TextCursor) -> Bool {
    let twoDigits = digitAt(cursor, 0) and digitAt(cursor, 1);
    if twoDigits and cursor.peek(at: 2) == .Some(':') {
        return true;
    }
    twoDigits and digitAt(cursor, 2) and digitAt(cursor, 3) and cursor.peek(at: 4) == .Some('-')
}

/// `true` if the byte `offset` past the cursor is a digit.
func digitAt(cursor: TextCursor, offset: Int64) -> Bool {
    cursor.peek(at: offset).map { isDigit(it) } ?? false
}

// ============================================================================
// BYTE CLASSES
// ============================================================================

func isDigit(b: UInt8) -> Bool {
    b >= '0' and b <= '9'
}

func isHexDigit(b: UInt8) -> Bool {
    hexValue(b).isSome
}

/// The value of an ASCII hex digit, or `null`.
func hexValue(b: UInt8) -> Int64? {
    if isDigit(b) { return .Some(Int64(from: b - '0')) }
    if b >= 'a' and b <= 'f' { return .Some(Int64(from: b - 'a') + 10) }
    if b >= 'A' and b <= 'F' { return .Some(Int64(from: b - 'A') + 10) }
    null
}

/// `A-Z a-z 0-9 _ -`: the bytes of a bare key.
func isBareKeyByte(b: UInt8) -> Bool {
    isDigit(b) or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b == '-'
}

/// Bytes that may appear in a number token (signs, digits, prefixes,
/// separators, exponents, `inf`/`nan` letters).
func isNumberByte(b: UInt8) -> Bool {
    isBareKeyByte(b) or b == '+' or b == '.'
}

/// Bytes allowed unescaped in a single-line string: anything but
/// control characters, except tab. Bytes ≥ 0x80 are UTF-8 content.
func isStringByte(b: UInt8) -> Bool {
    (b >= 0x20 and b != 0x7F) or b == '\t'
}
