/// Recursive-descent JSON parser (RFC 8259).
///
/// Produces a quill `Value` tree. Scans bytes with the shared
/// `TextCursor`: every JSON syntax character is ASCII, so string
/// contents are copied through as raw UTF-8 runs. Nesting is capped at
/// `JsonParser.maxDepth` so hostile input can't exhaust the stack.
///
/// # Examples
///
/// ```
/// let v = try parseJson("{\"a\": [1, true, null]}");
/// // v == Value.Obj(["a": Value.Arr([Value.Int(1), Value.Boolean(true), Value.Null])])
/// ```

module quill.json.parser

import quill.value.(Value)
import quill.object.(Object)
import quill.cursor.(TextCursor)
import quill.error.(SyntaxError)

// ============================================================================
// PUBLIC API
// ============================================================================

/// Parses a complete JSON document into a `Value`.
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
    var parser = JsonParser(cursor: TextCursor(source), depth: 0);
    parser.skipWhitespace();
    let value = try parser.parseValue();
    parser.skipWhitespace();
    if not parser.cursor.atEnd {
        throw parser.cursor.error("unexpected trailing content")
    }
    value
}

// ============================================================================
// PARSER
// ============================================================================

/// Parser state: the cursor and the current array/object nesting depth.
struct JsonParser {
    var cursor: TextCursor
    var depth: Int64

    /// Deepest array/object nesting accepted. Each level is a native
    /// stack frame, so unbounded input could otherwise crash the process.
    static var maxDepth: Int64 { 512 }

    mutating func skipWhitespace() {
        let _ = self.cursor.skip(while: { it == ' ' or it == '\t' or it == '\n' or it == '\r' });
    }

    /// Dispatches on the first byte of a value.
    mutating func parseValue() -> Value throws SyntaxError {
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unexpected end of input")
        }
        if b == '-' or isDigit(b) {
            return self.parseNumber()
        }
        match b {
            'n' => self.parseKeyword("null", Value.Null),
            't' => self.parseKeyword("true", Value.Boolean(true)),
            'f' => self.parseKeyword("false", Value.Boolean(false)),
            '"' => .Ok(Value.Str(try self.parseString())),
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

    /// Parses a number per RFC 8259 §6, validating the grammar while
    /// scanning and handing the matched text to the std parsers.
    mutating func parseNumber() -> Value throws SyntaxError {
        let start = self.cursor.pos;
        let _ = self.cursor.eat('-');

        // Integer part: a lone `0`, or a digit run with no leading zero.
        guard let some first = self.cursor.peek() else {
            throw self.cursor.error("unexpected end of input in number")
        }
        if not isDigit(first) {
            throw self.cursor.error("invalid number", at: start)
        }
        self.cursor.advance();
        if first != '0' {
            let _ = self.skipDigits();
        }

        var isFloat = false;
        if self.cursor.eat('.') {
            isFloat = true;
            if self.skipDigits() == 0 {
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

        let text = self.cursor.text(from: start);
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

    mutating func skipDigits() -> Int64 {
        self.cursor.skip(while: { isDigit(it) })
    }

    // ------------------------------------------------------------------------
    // Strings
    // ------------------------------------------------------------------------

    /// Parses a quoted string, decoding escapes. Unescaped runs are
    /// copied as raw bytes; control characters must be escaped.
    mutating func parseString() -> String throws SyntaxError {
        let open = self.cursor.pos;
        try self.cursor.expect('"', "'\"'");
        var result = String();
        loop {
            let runStart = self.cursor.pos;
            let _ = self.cursor.skip(while: { it != '"' and it != '\\' and it >= 0x20 });
            result.append(self.cursor.text(from: runStart));

            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated string", at: open)
            }
            if b == '"' {
                self.cursor.advance();
                return .Ok(result)
            }
            if b != '\\' {
                throw self.cursor.error("unescaped control character in string")
            }
            self.cursor.advance();
            result.append(char: try self.parseEscape())
        }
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
            _ => throw self.cursor.error("invalid escape sequence", at: start)
        }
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
            guard let some digit = self.cursor.peek().andThen { hexValue(it) } else {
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

    /// Parses `[value, ...]`.
    mutating func parseArray() -> Value throws SyntaxError {
        try self.enter();
        self.cursor.advance();
        var items: [Value] = [];
        self.skipWhitespace();
        if not self.cursor.eat(']') {
            loop {
                self.skipWhitespace();
                items.append(try self.parseValue());
                self.skipWhitespace();
                if self.cursor.eat(']') { break; }
                if not self.cursor.eat(',') {
                    throw self.cursor.error("expected ',' or ']' in array")
                }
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
        self.skipWhitespace();
        if not self.cursor.eat('}') {
            loop {
                self.skipWhitespace();
                match self.cursor.peek() {
                    some '"' => {},
                    null => throw self.cursor.error("unexpected end of input in object"),
                    _ => throw self.cursor.error("expected string key in object")
                };
                let key = try self.parseString();
                self.skipWhitespace();
                try self.cursor.expect(':', "':' after object key");
                self.skipWhitespace();
                let _ = obj.insert(key, try self.parseValue());
                self.skipWhitespace();
                if self.cursor.eat('}') { break; }
                if not self.cursor.eat(',') {
                    throw self.cursor.error("expected ',' or '}' in object")
                }
            }
        }
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }
}

// ============================================================================
// BYTE CLASSES
// ============================================================================

func isDigit(b: UInt8) -> Bool {
    b >= '0' and b <= '9'
}

/// The value of an ASCII hex digit, or `null`.
func hexValue(b: UInt8) -> Int64? {
    if isDigit(b) { return .Some(Int64(from: b - '0')) }
    if b >= 'a' and b <= 'f' { return .Some(Int64(from: b - 'a') + 10) }
    if b >= 'A' and b <= 'F' { return .Some(Int64(from: b - 'A') + 10) }
    null
}
