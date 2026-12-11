/// A byte cursor over UTF-8 text, shared by quill's text-format parsers.
///
/// Every syntax character in JSON, TOML, .env and form bodies is ASCII,
/// and no byte of a multi-byte UTF-8 sequence is below 0x80, so parsers
/// can compare raw bytes against ASCII char literals (`b == '"'`) and
/// copy the bytes between delimiters untouched. The cursor tracks only
/// a byte offset; `error(_:)` turns it into a line and column when a
/// parse fails.
///
/// # Examples
///
/// ```
/// var cursor = TextCursor("key = 1");
/// let start = cursor.pos;
/// cursor.skip(while: { it != ' ' });
/// cursor.text(from: start);   // "key"
/// ```

module quill.cursor

import quill.error.(SyntaxError)
import std.text.(decodeUtf8)

// ============================================================================
// TEXT CURSOR
// ============================================================================

/// A position in a UTF-8 source string, read one byte at a time.
public struct TextCursor {
    /// The text being parsed.
    public var source: String

    /// Byte offset of the next unread byte.
    public var pos: Int64

    /// Byte length of `source`.
    public var len: Int64

    /// Starts at the beginning of `source`.
    public init(source: String) {
        self.len = source.bytes.count;
        self.source = source;
        self.pos = 0;
    }

    /// `true` once every byte has been consumed.
    public var atEnd: Bool { self.pos >= self.len }

    /// The next byte, or `null` at the end.
    public func peek() -> UInt8? {
        self.peek(at: 0)
    }

    /// The byte `offset` bytes past the next one, or `null` past the end.
    public func peek(at offset: Int64) -> UInt8? {
        let index = self.pos + offset;
        if index >= self.len { return null; }
        .Some(unsafe self.source.bytes(unchecked: index))
    }

    /// Consumes `count` bytes.
    public mutating func advance(by count: Int64 = 1) {
        self.pos = self.pos + count;
    }

    /// Consumes the next byte if it is `byte`.
    public mutating func eat(byte: UInt8) -> Bool {
        guard self.peek() == .Some(byte) else { return false; }
        self.pos = self.pos + 1;
        true
    }

    /// `true` if the unread text starts with `literal`.
    public func looks(at literal: String) -> Bool {
        let count = literal.bytes.count;
        if self.len - self.pos < count { return false; }
        for (offset, expected) in literal.bytes.iter().enumerate() {
            if unsafe self.source.bytes(unchecked: self.pos + offset) != expected {
                return false;
            }
        }
        true
    }

    /// Consumes `literal` if the unread text starts with it.
    public mutating func eat(literal literal: String) -> Bool {
        guard self.looks(at: literal) else { return false; }
        self.pos = self.pos + literal.bytes.count;
        true
    }

    /// Consumes `byte`, or throws `expected '<what>'`.
    public mutating func expect(byte: UInt8, what: String) -> () throws SyntaxError {
        if self.eat(byte) { return .Ok(()) }
        throw self.error("expected \(what)")
    }

    /// Consumes bytes while `predicate` holds; returns how many.
    public mutating func skip(while predicate: (UInt8) -> Bool) -> Int64 {
        let start = self.pos;
        while let some b = self.peek() {
            if not predicate(b) { break; }
            self.pos = self.pos + 1;
        }
        self.pos - start
    }

    /// Decodes and consumes the next character, or `null` at the end or
    /// on invalid UTF-8.
    public mutating func nextChar() -> Char? {
        guard let some decoded = decodeUtf8(self.source.bytes.asRaw(), self.len, at: self.pos) else {
            return null;
        }
        self.pos = self.pos + decoded.bytesConsumed;
        .Some(decoded.char)
    }

    /// The text from byte `start` up to the cursor.
    public func text(from start: Int64) -> String {
        self.source.bytes.substring(start..<self.pos)
    }

    /// A `SyntaxError` at the cursor.
    public func error(message: String) -> SyntaxError {
        self.error(message, at: self.pos)
    }

    /// A `SyntaxError` at byte `offset`, with its line and column worked
    /// out by rescanning the source (only paid when a parse fails).
    public func error(message: String, at offset: Int64) -> SyntaxError {
        var line: Int64 = 1;
        var column: Int64 = 1;
        let end = if offset < self.len { offset } else { self.len };
        for index in 0..<end {
            let b = unsafe self.source.bytes(unchecked: index);
            if b == '\n' {
                line = line + 1;
                column = 1;
            } else if b & 0xC0 != 0x80 {
                // Count characters, not bytes: skip UTF-8 continuation bytes.
                column = column + 1;
            }
        }
        SyntaxError(message: message, line: line, column: column)
    }
}

// ============================================================================
// BYTE CLASSES
// ============================================================================

/// `true` for an ASCII decimal digit.
public func isDigit(b: UInt8) -> Bool {
    b >= '0' and b <= '9'
}

/// The value of an ASCII hex digit (`0-9 a-f A-F`), or `null`.
public func hexDigitValue(b: UInt8) -> Int64? {
    if isDigit(b) { return .Some(Int64(from: b - '0')) }
    if b >= 'a' and b <= 'f' { return .Some(Int64(from: b - 'a') + 10) }
    if b >= 'A' and b <= 'F' { return .Some(Int64(from: b - 'A') + 10) }
    null
}
