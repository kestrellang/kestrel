/// Recursive-descent JSON parser (RFC 8259), with a lenient JSON5 mode.
///
/// Produces a quill `Value` tree. Scans bytes with the shared
/// `TextCursor`: every JSON syntax character is ASCII, so string
/// contents are copied through as raw UTF-8 runs. Nesting is capped at
/// `JsonParser.maxDepth` so hostile input can't exhaust the stack.
///
/// `parseJson5` accepts JSON5 (and so JSONC, its comments-and-trailing-
/// commas subset): comments, trailing commas, unquoted and single-quoted
/// keys, single-quoted strings, extra escapes and line continuations,
/// hex integers, `+`, leading or trailing decimal points, `Infinity` and
/// `NaN`.
///
/// # Examples
///
/// ```
/// let v = try parseJson("{\"a\": [1, true, null]}");
/// let c = try parseJson5("{a: [1, 2,], // tidy\n}");
/// ```

module quill.json.parser

import quill.value.(Value)
import quill.object.(Object)
import quill.cursor.(TextCursor, isDigit, hexDigitValue)
import quill.error.(SyntaxError)

// ============================================================================
// PUBLIC API
// ============================================================================

/// Parses a complete, strict JSON document into a `Value`.
///
/// Leading and trailing whitespace is allowed; anything else after the
/// top-level value is an error. Integers that fit in `Int64` become
/// `.Int`, larger whole numbers `.UInt`, and anything with a fraction or
/// exponent `.Float`. Duplicate object keys keep the last value, at the
/// first key's position.
///
/// # Errors
///
/// Throws `SyntaxError`, with line and column, for any grammar
/// violation, for nesting deeper than `JsonParser.maxDepth`, and for
/// integers above `UInt64.maxValue`.
///
/// # Examples
///
/// ```
/// parseJson("[1, 2, 3]");   // Ok(.Arr([.Int(1), .Int(2), .Int(3)]))
/// parseJson("[1, 2,]");     // Err(line 1, column 7: unexpected character ']')
/// ```
public func parseJson(source: String) -> Value throws SyntaxError {
    parseDocument(source, false)
}

/// Parses a JSON5 document: JSON plus the conveniences listed in the
/// module docs. Every strict JSON document parses the same way.
///
/// # Examples
///
/// ```
/// parseJson5("{name: 'quill', tags: ['a', 'b',], /* note */ size: .5}");
/// ```
public func parseJson5(source: String) -> Value throws SyntaxError {
    parseDocument(source, true)
}

func parseDocument(source: String, lenient: Bool) -> Value throws SyntaxError {
    var parser = JsonParser(cursor: TextCursor(source), depth: 0, lenient: lenient);
    try parser.skipWhitespace();
    let value = try parser.parseValue();
    try parser.skipWhitespace();
    if not parser.cursor.atEnd {
        throw parser.cursor.error("unexpected trailing content")
    }
    value
}

// ============================================================================
// PARSER
// ============================================================================

/// Parser state: the cursor, the current array/object nesting depth, and
/// whether JSON5 syntax is allowed.
struct JsonParser {
    var cursor: TextCursor
    var depth: Int64
    var lenient: Bool

    /// Deepest array/object nesting accepted. Each level is a native
    /// stack frame, so unbounded input could otherwise crash the process.
    static var maxDepth: Int64 { 512 }

    /// Skips whitespace, and in lenient mode `//` and `/* */` comments
    /// and vertical tab / form feed.
    mutating func skipWhitespace() -> () throws SyntaxError {
        loop {
            let _ = self.cursor.skip(while: { it == ' ' or it == '\t' or it == '\n' or it == '\r' });
            if not self.lenient { return .Ok(()) }
            if self.cursor.eat(0x0B) or self.cursor.eat(0x0C) { continue }
            if self.cursor.eat(literal: "//") {
                let _ = self.cursor.skip(while: { it != '\n' });
                continue
            }
            if not self.cursor.looks(at: "/*") { return .Ok(()) }
            let start = self.cursor.pos;
            self.cursor.advance(by: 2);
            while not self.cursor.eat(literal: "*/") {
                if self.cursor.atEnd {
                    throw self.cursor.error("unterminated comment", at: start)
                }
                self.cursor.advance();
            }
        }
    }

    /// Dispatches on the first byte of a value.
    mutating func parseValue() -> Value throws SyntaxError {
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unexpected end of input")
        }
        if b == '-' or isDigit(b) {
            return self.parseNumber()
        }
        if self.lenient and (b == '+' or b == '.' or b == 'I' or b == 'N') {
            return self.parseNumber()
        }
        match b {
            'n' => self.parseKeyword("null", Value.Null),
            't' => self.parseKeyword("true", Value.Boolean(true)),
            'f' => self.parseKeyword("false", Value.Boolean(false)),
            '"' => .Ok(Value.Str(try self.parseString())),
            '\'' => {
                if not self.lenient { throw self.unexpectedCharacter() }
                .Ok(Value.Str(try self.parseString()))
            },
            '[' => self.parseArray(),
            '{' => self.parseObject(),
            _ => throw self.unexpectedCharacter()
        }
    }

    /// Consumes `word` and returns `value`, or reports what was expected.
    mutating func parseKeyword(word: String, value: Value) -> Value throws SyntaxError {
        if not self.cursor.eat(literal: word) {
            throw self.cursor.error("expected '\(word)'")
        }
        value
    }

    /// `unexpected character 'x'` for the character at the cursor.
    func unexpectedCharacter() -> SyntaxError {
        var probe = self.cursor;
        guard let some c = probe.nextChar() else {
            return self.cursor.error("invalid UTF-8")
        }
        self.cursor.error("unexpected character '\(c)'")
    }

    /// Counts one level of nesting, failing past `maxDepth`.
    mutating func enter() -> () throws SyntaxError {
        self.depth = self.depth + 1;
        if self.depth > JsonParser.maxDepth {
            throw self.cursor.error("nesting deeper than \(JsonParser.maxDepth) levels")
        }
        .Ok(())
    }

    // ------------------------------------------------------------------------
    // Numbers
    // ------------------------------------------------------------------------

    /// Parses a number per RFC 8259 §6 (or JSON5 §6 when lenient),
    /// validating the grammar while scanning and handing the matched text
    /// to the std parsers.
    mutating func parseNumber() -> Value throws SyntaxError {
        let start = self.cursor.pos;
        let negative = self.cursor.eat('-');
        if not negative and self.lenient {
            let _ = self.cursor.eat('+');
        }
        if self.lenient {
            if let some special = try self.parseSpecialNumber(negative, start) {
                return .Ok(special)
            }
        }

        // Integer part: a lone `0`, or a digit run with no leading zero.
        // JSON5 also allows it to be empty before a `.`.
        guard let some first = self.cursor.peek() else {
            throw self.cursor.error("unexpected end of input in number")
        }
        let leadingPoint = self.lenient and first == '.';
        if not isDigit(first) and not leadingPoint {
            throw self.cursor.error("invalid number", at: start)
        }
        if not leadingPoint {
            self.cursor.advance();
            if first != '0' {
                let _ = self.skipDigits();
            }
        }

        var isFloat = false;
        if self.cursor.eat('.') {
            isFloat = true;
            let fraction = self.skipDigits();
            // Strict JSON needs a digit after `.`; JSON5 needs one on at
            // least one side of it.
            if fraction == 0 and (not self.lenient or leadingPoint) {
                throw self.cursor.error("expected digit after '.'")
            }
        }
        if self.cursor.eat('e') or self.cursor.eat('E') {
            isFloat = true;
            if not self.cursor.eat('+') {
                let _ = self.cursor.eat('-');
            }
            if self.skipDigits() == 0 {
                throw self.cursor.error("expected digit in exponent")
            }
        }

        let text = self.normalizedNumber(start);
        if isFloat {
            guard let some f = Float64(parsing: text) else {
                throw self.cursor.error("invalid float: \(text)", at: start)
            }
            return .Ok(Value.Float(f))
        }
        if let some n = Int64(parsing: text) {
            return .Ok(Value.Int(n))
        }
        // Above `Int64.maxValue` but still a whole number: keep it exact.
        guard let some n = UInt64(parsing: text) else {
            throw self.cursor.error("integer out of range: \(text)", at: start)
        }
        Value.UInt(n)
    }

    /// JSON5's `Infinity`, `NaN` and `0x` hex integers, after any sign.
    /// Returns `null` for an ordinary decimal number.
    mutating func parseSpecialNumber(negative: Bool, start: Int64) -> Value? throws SyntaxError {
        if self.cursor.eat(literal: "Infinity") {
            return .Ok(.Some(Value.Float(if negative { -1.0 / 0.0 } else { 1.0 / 0.0 })))
        }
        if self.cursor.eat(literal: "NaN") {
            return .Ok(.Some(Value.Float(0.0 / 0.0)))
        }
        if not (self.cursor.eat(literal: "0x") or self.cursor.eat(literal: "0X")) {
            return .Ok(null)
        }
        let digitsStart = self.cursor.pos;
        if self.cursor.skip(while: { hexDigitValue(it).isSome }) == 0 {
            throw self.cursor.error("expected hex digits after '0x'")
        }
        guard let some magnitude = Int64(parsing: self.cursor.text(from: digitsStart), radix: 16) else {
            throw self.cursor.error("hex integer out of range", at: start)
        }
        .Some(Value.Int(if negative { -magnitude } else { magnitude }))
    }

    /// The scanned number text, with a JSON5 `+`, leading `.` or trailing
    /// `.` rewritten into a form the std parsers accept.
    func normalizedNumber(start: Int64) -> String {
        let raw = self.cursor.text(from: start);
        if not self.lenient { return raw }
        let unsigned = if raw.starts(with: "+") { raw.asSlice().subslice(from: 1, to: raw.bytes.count).toOwned() } else { raw };
        unsigned.replaced("-.", with: "-0.").replaced(".e", with: ".0e").replaced(".E", with: ".0E").withLeadingZero().withTrailingZero()
    }

    mutating func skipDigits() -> Int64 {
        self.cursor.skip(while: { isDigit(it) })
    }

    // ------------------------------------------------------------------------
    // Strings
    // ------------------------------------------------------------------------

    /// Parses a string quoted with the byte at the cursor (`"`, or `'` in
    /// lenient mode), decoding escapes. Unescaped runs are copied as raw
    /// bytes; control characters must be escaped.
    mutating func parseString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        let quote = self.cursor.peek().unwrap(or: '"');
        self.cursor.advance();
        var result = String();
        loop {
            let runStart = self.cursor.pos;
            let _ = self.cursor.skip(while: { it != quote and it != '\\' and it >= 0x20 });
            result.append(self.cursor.text(from: runStart));

            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated string", at: open)
            }
            if b == quote {
                self.cursor.advance();
                return .Ok(result)
            }
            if b != '\\' {
                throw self.cursor.error("unescaped control character in string")
            }
            self.cursor.advance();
            if self.lenient and self.eatLineContinuation() { continue }
            result.append(char: try self.parseEscape())
        }
    }

    /// JSON5: a backslash before a line break joins the lines.
    mutating func eatLineContinuation() -> Bool {
        self.cursor.eat(literal: "\r\n") or self.cursor.eat('\n') or self.cursor.eat('\r')
    }

    /// Decodes the escape after a backslash.
    mutating func parseEscape() -> Char throws SyntaxError {
        let start = self.cursor.pos - 1;
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unterminated escape")
        }
        self.cursor.advance();
        match b {
            '"' => .Ok('"'),
            '\\' => .Ok('\\'),
            '/' => .Ok('/'),
            'b' => .Ok('\u{08}'),
            'f' => .Ok('\u{0C}'),
            'n' => .Ok('\n'),
            'r' => .Ok('\r'),
            't' => .Ok('\t'),
            'u' => self.parseUnicodeEscape(start),
            _ => {
                if not self.lenient {
                    throw self.cursor.error("invalid escape sequence", at: start)
                }
                self.parseJson5Escape(b, start)
            }
        }
    }

    /// JSON5's extra escapes: `\v`, `\0`, `\xHH`, and any other non-digit
    /// character standing for itself (so `\'` is `'`). `b` is already
    /// consumed.
    mutating func parseJson5Escape(b: UInt8, start: Int64) -> Char throws SyntaxError {
        if b == 'v' { return .Ok('\u{0B}') }
        if b == '0' {
            if self.cursor.peek().map { isDigit(it) } ?? false {
                throw self.cursor.error("'\\0' may not be followed by a digit", at: start)
            }
            return .Ok('\u{00}')
        }
        if b == 'x' {
            let high = self.cursor.peek().andThen { hexDigitValue(it) };
            let low = self.cursor.peek(at: 1).andThen { hexDigitValue(it) };
            guard let some h = high, let some l = low else {
                throw self.cursor.error("expected 2 hex digits in '\\x' escape", at: start)
            }
            self.cursor.advance(by: 2);
            return .Ok(Char(UInt32(truncating: h * 16 + l)).unwrap())
        }
        if isDigit(b) {
            throw self.cursor.error("invalid escape sequence", at: start)
        }
        // Any other character escapes to itself; re-decode it as UTF-8
        // from where it started.
        self.cursor.pos = self.cursor.pos - 1;
        guard let some c = self.cursor.nextChar() else {
            throw self.cursor.error("invalid UTF-8", at: start)
        }
        c
    }

    /// Decodes `\uXXXX`, joining a UTF-16 surrogate pair
    /// (`😀`) into one character. `start` is the backslash.
    mutating func parseUnicodeEscape(start: Int64) -> Char throws SyntaxError {
        let high = try self.parseHex4();
        var scalar = high;
        if high >= 0xD800 and high <= 0xDBFF {
            if not self.cursor.eat(literal: "\\u") {
                throw self.cursor.error("unpaired surrogate in unicode escape", at: start)
            }
            let low = try self.parseHex4();
            if low < 0xDC00 or low > 0xDFFF {
                throw self.cursor.error("unpaired surrogate in unicode escape", at: start)
            }
            scalar = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
        }
        // A lone low surrogate has no scalar value.
        guard let some decoded = Char(UInt32(truncating: scalar)) else {
            throw self.cursor.error("invalid unicode escape", at: start)
        }
        decoded
    }

    /// Reads exactly four hex digits.
    mutating func parseHex4() -> Int64 throws SyntaxError {
        var value: Int64 = 0;
        for _ in 0..<4 {
            guard let some digit = self.cursor.peek().andThen { hexDigitValue(it) } else {
                throw self.cursor.error("expected 4 hex digits in unicode escape")
            }
            self.cursor.advance();
            value = value * 16 + digit
        }
        value
    }

    // ------------------------------------------------------------------------
    // Containers
    // ------------------------------------------------------------------------

    /// After a `,`: in lenient mode, consumes `close` if it follows (a
    /// trailing comma) and returns `true`.
    mutating func eatTrailingClose(close: UInt8) -> Bool throws SyntaxError {
        if not self.lenient { return .Ok(false) }
        try self.skipWhitespace();
        self.cursor.eat(close)
    }

    /// Parses `[value, ...]`.
    mutating func parseArray() -> Value throws SyntaxError {
        try self.enter();
        self.cursor.advance();
        var items: [Value] = [];
        try self.skipWhitespace();
        if not self.cursor.eat(']') {
            loop {
                try self.skipWhitespace();
                items.append(try self.parseValue());
                try self.skipWhitespace();
                if self.cursor.eat(']') { break; }
                if not self.cursor.eat(',') {
                    throw self.cursor.error("expected ',' or ']' in array")
                }
                if try self.eatTrailingClose(']') { break; }
            }
        }
        self.depth = self.depth - 1;
        Value.Arr(items)
    }

    /// Parses `{"key": value, ...}`.
    mutating func parseObject() -> Value throws SyntaxError {
        try self.enter();
        self.cursor.advance();
        var obj = Object();
        try self.skipWhitespace();
        if not self.cursor.eat('}') {
            loop {
                try self.skipWhitespace();
                let key = try self.parseKey();
                try self.skipWhitespace();
                try self.cursor.expect(':', "':' after object key");
                try self.skipWhitespace();
                let _ = obj.insert(key, try self.parseValue());
                try self.skipWhitespace();
                if self.cursor.eat('}') { break; }
                if not self.cursor.eat(',') {
                    throw self.cursor.error("expected ',' or '}' in object")
                }
                if try self.eatTrailingClose('}') { break; }
            }
        }
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }

    /// An object key: a string, or in lenient mode a single-quoted string
    /// or an identifier (`[A-Za-z_$][A-Za-z0-9_$]*`).
    mutating func parseKey() -> String throws SyntaxError {
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unexpected end of input in object")
        }
        if b == '"' or (self.lenient and b == '\'') {
            return self.parseString()
        }
        if not self.lenient {
            throw self.cursor.error("expected string key in object")
        }
        if not isIdentifierStart(b) {
            throw self.cursor.error("expected a key in object")
        }
        let start = self.cursor.pos;
        let _ = self.cursor.skip(while: { isIdentifierStart(it) or isDigit(it) });
        self.cursor.text(from: start)
    }
}

/// ASCII identifier starts for JSON5 unquoted keys.
func isIdentifierStart(b: UInt8) -> Bool {
    (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b == '$'
}

extend String {
    /// `.5` → `0.5`, `-.5` handled by the caller's `-0.` rewrite.
    fileprivate func withLeadingZero() -> String {
        if self.starts(with: ".") { "0" + self } else { self.clone() }
    }

    /// `5.` → `5.0`.
    fileprivate func withTrailingZero() -> String {
        if self.ends(with: ".") { self + "0" } else { self.clone() }
    }
}
