/// MessagePack for the quill framework: a compact binary encoding of the
/// JSON data model plus byte strings.
///
/// Every `Value` case has a direct MessagePack spelling: integers use the
/// smallest fixint, `uint` or `int` form that holds them, `.Bytes` is
/// `bin`, `.Str` is `str`, `.Arr` an array and `.Obj` a map with string
/// keys (in insertion order). A float is written as `float32` when that
/// loses nothing, else `float64`.
///
/// Decoding accepts every format in the spec. An extension value (`ext`
/// and `fixext`) decodes as `.Bytes` of its data, its type byte dropped,
/// and maps must have string keys, since `Value.Obj` keys are strings.
///
/// # Examples
///
/// ```
/// let bytes = try MsgPack.encode(Value.Obj(["a": Value.Int(1)]));
/// // [0x81, 0xA1, 0x61, 0x01]
/// let back = try MsgPack.decode(bytes);
/// ```

module quill.msgpack

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError, DeserializeError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// MessagePack as a quill `Format`. Its `Encoded` form is bytes.
public struct MsgPack: Format {
    /// MessagePack is binary.
    type Encoded = [UInt8]

    /// Encodes a `Value` as one MessagePack object.
    ///
    /// # Errors
    ///
    /// Throws `.UnsupportedValue` for a string, byte string, array or map
    /// longer than 2^32 - 1, which MessagePack can't express.
    public static func encode(value: Value) -> [UInt8] throws SerializeError {
        emitMsgPack(value)
    }

    /// Decodes exactly one MessagePack object.
    ///
    /// # Errors
    ///
    /// Throws a `DeserializeError` naming the byte offset for truncated or
    /// malformed input, a non-string map key, nesting deeper than 512
    /// levels, or trailing bytes.
    public static func decode(source: [UInt8]) -> Value throws DeserializeError {
        parseMsgPack(source).mapErr { DeserializeError.custom(it.description()) }
    }

    /// `"application/msgpack"`.
    public static func contentType() -> String { "application/msgpack" }
}

/// Serializes `value` to MessagePack bytes.
public func toMsgPack[T](value: T) -> [UInt8] throws SerializeError where T: Serialize {
    emitMsgPack(try value.toValue())
}

/// Decodes MessagePack bytes and deserializes them as `T`.
public func fromMsgPack[T](source: [UInt8]) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try MsgPack.decode(source))
}

// ============================================================================
// ERRORS
// ============================================================================

/// Malformed MessagePack, with the byte offset where decoding stopped.
@derive(Cloneable)
public struct MsgPackError {
    /// What was wrong.
    public var message: String
    /// Byte offset into the input.
    public var offset: Int64

    /// Returns `MessagePack error at byte N: message`.
    public func description() -> String {
        "MessagePack error at byte \(self.offset): \(self.message)"
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend MsgPackError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

// ============================================================================
// ENCODE
// ============================================================================

/// Encodes `value` as one MessagePack object.
public func emitMsgPack(value: Value) -> [UInt8] throws SerializeError {
    var out: [UInt8] = [];
    try emitItem(value, out);
    out
}

func emitItem(value: Value, mutating out: [UInt8]) -> () throws SerializeError {
    match value {
        .Null => out.append(0xC0),
        .Boolean(b) => out.append(if b { 0xC3 } else { 0xC2 }),
        .Int(n) => emitInt(n, out),
        .UInt(n) => emitUInt(n, out),
        .Float(f) => emitFloat(f, out),
        .Str(s) or .Text(s) => {
            try emitLength(s.bytes.count, 0xA0, 32, 0xD9, 1, "string", out);
            for b in s.bytes { out.append(b) }
        },
        .Bytes(bytes) => {
            try emitLength(bytes.count, 0x00, 0, 0xC4, 1, "byte string", out);
            out.append(contentsOf: bytes.asSlice())
        },
        .Arr(items) => {
            try emitLength(items.count, 0x90, 16, 0xDC, 2, "array", out);
            for item in items.iter() { try emitItem(item, out) }
        },
        .Obj(obj) => {
            try emitLength(obj.count, 0x80, 16, 0xDE, 2, "map", out);
            for (key, item) in obj.iter() {
                try emitItem(Value.Str(key), out);
                try emitItem(item, out)
            }
        }
    };
    .Ok(())
}

/// Non-negative values use positive fixint or `uint 8/16/32/64`.
func emitUInt(n: UInt64, mutating out: [UInt8]) {
    if n < 0x80 {
        out.append(UInt8(truncating: n));
        return;
    }
    let width = byteWidth(n);
    out.append(0xCC + widthCode(width));
    emitBigEndian(n, width, out)
}

/// Negative values use negative fixint or `int 8/16/32/64`.
func emitInt(n: Int64, mutating out: [UInt8]) {
    if n >= 0 {
        emitUInt(UInt64(bitPattern: n), out);
        return;
    }
    if n >= -32 {
        out.append(UInt8(truncating: n));
        return;
    }
    let width: Int64 = if n >= -0x80 { 1 } else if n >= -0x8000 { 2 } else if n >= -0x8000_0000 { 4 } else { 8 };
    out.append(0xD0 + widthCode(width));
    emitBigEndian(UInt64(bitPattern: n), width, out)
}

/// Writes `float32` when it round-trips exactly (NaN included), else
/// `float64`.
func emitFloat(f: Float64, mutating out: [UInt8]) {
    let single = Float32(rounding: f);
    if f.isNaN or Float64(from: single) == f {
        out.append(0xCA);
        emitBigEndian(UInt64(from: single.bitPattern), 4, out);
        return;
    }
    out.append(0xCB);
    emitBigEndian(f.bitPattern, 8, out)
}

/// Writes a length header: the fix form (`fixBase | count`) below
/// `fixLimit`, else the smallest wide form that holds it. Wide forms are
/// consecutive codes for widths 1, 2 and 4 starting at `firstCode`, whose
/// width is `firstWidth` (arrays and maps have no 1-byte form).
func emitLength(count: Int64, fixBase: UInt8, fixLimit: Int64, firstCode: UInt8, firstWidth: Int64, what: String, mutating out: [UInt8]) -> () throws SerializeError {
    if count < fixLimit {
        out.append(fixBase | UInt8(truncating: count));
        return .Ok(())
    }
    if count > 0xFFFF_FFFF {
        throw SerializeError.unsupportedValue("MessagePack can't hold a \(what) of \(count) entries")
    }
    let fits = byteWidth(UInt64(bitPattern: count));
    let width = if fits < firstWidth { firstWidth } else { fits };
    out.append(firstCode + widthCode(width) - widthCode(firstWidth));
    emitBigEndian(UInt64(bitPattern: count), width, out);
    .Ok(())
}

/// 0, 1, 2, 3 for widths 1, 2, 4, 8: the offset between sibling formats.
func widthCode(width: Int64) -> UInt8 {
    match width { 1 => 0, 2 => 1, 4 => 2, _ => 3 }
}

/// The fewest of 1, 2, 4 or 8 bytes that hold `n`.
func byteWidth(n: UInt64) -> Int64 {
    if n <= 0xFF { 1 } else if n <= 0xFFFF { 2 } else if n <= 0xFFFF_FFFF { 4 } else { 8 }
}

func emitBigEndian(value: UInt64, width: Int64, mutating out: [UInt8]) {
    var shift = (width - 1) * 8;
    while shift >= 0 {
        out.append(UInt8(truncating: value >> shift));
        shift = shift - 8;
    }
}

// ============================================================================
// DECODE
// ============================================================================

/// Decodes exactly one MessagePack object from `source`.
public func parseMsgPack(source: [UInt8]) -> Value throws MsgPackError {
    var reader = MsgPackReader(bytes: source, pos: 0, depth: 0);
    let value = try reader.readItem();
    if reader.pos != source.count {
        throw reader.error("trailing bytes after the object")
    }
    value
}

struct MsgPackReader {
    var bytes: [UInt8]
    var pos: Int64
    var depth: Int64

    /// Deepest array/map nesting accepted, so hostile input can't exhaust
    /// the stack.
    static var maxDepth: Int64 { 512 }

    func error(message: String) -> MsgPackError {
        MsgPackError(message: message, offset: self.pos)
    }

    mutating func readByte() -> UInt8 throws MsgPackError {
        guard let some b = self.bytes(checked: self.pos) else {
            throw self.error("unexpected end of input")
        }
        self.pos = self.pos + 1;
        b
    }

    /// Reads a `width`-byte big-endian unsigned integer.
    mutating func readBigEndian(width: Int64) -> UInt64 throws MsgPackError {
        var value: UInt64 = 0;
        for _ in 0..<width {
            value = (value << 8) | UInt64(from: try self.readByte());
        }
        value
    }

    /// Reads a `width`-byte big-endian two's-complement integer.
    mutating func readSigned(width: Int64) -> Int64 throws MsgPackError {
        let shift = 64 - width * 8;
        let raw = try self.readBigEndian(width);
        // Move the sign bit to bit 63, then shift back arithmetically.
        Int64(bitPattern: raw << shift) >> shift
    }

    /// Reads a `width`-byte length.
    mutating func readLength(width: Int64) -> Int64 throws MsgPackError {
        Int64(truncating: try self.readBigEndian(width))
    }

    /// Takes the next `count` bytes.
    mutating func readBytes(count: Int64) -> [UInt8] throws MsgPackError {
        if count > self.bytes.count - self.pos {
            throw self.error("\(count) bytes run past the end of input")
        }
        let chunk = self.bytes(self.pos..<(self.pos + count)).toOwned();
        self.pos = self.pos + count;
        chunk
    }

    mutating func readString(count: Int64, start: Int64) -> Value throws MsgPackError {
        let raw = try self.readBytes(count);
        guard let some text = String(fromUtf8: raw.asSlice()) else {
            throw MsgPackError(message: "string is not valid UTF-8", offset: start)
        }
        Value.Str(text)
    }

    /// An extension: a type byte, then `count` bytes of data.
    mutating func readExtension(count: Int64) -> Value throws MsgPackError {
        let _ = try self.readByte();
        Value.Bytes(try self.readBytes(count))
    }

    mutating func readItem() -> Value throws MsgPackError {
        let start = self.pos;
        let b = try self.readByte();
        if b < 0x80 { return .Ok(Value.Int(Int64(from: b))) }
        if b >= 0xE0 { return .Ok(Value.Int(Int64(from: b) - 256)) }
        if b < 0x90 { return self.readMap(Int64(from: b & 0x0F)) }
        if b < 0xA0 { return self.readArray(Int64(from: b & 0x0F)) }
        if b < 0xC0 { return self.readString(Int64(from: b & 0x1F), start) }
        match b {
            0xC0 => .Ok(Value.Null),
            0xC2 => .Ok(Value.Boolean(false)),
            0xC3 => .Ok(Value.Boolean(true)),
            0xC4 => .Ok(Value.Bytes(try self.readBytes(try self.readLength(1)))),
            0xC5 => .Ok(Value.Bytes(try self.readBytes(try self.readLength(2)))),
            0xC6 => .Ok(Value.Bytes(try self.readBytes(try self.readLength(4)))),
            0xC7 => self.readExtension(try self.readLength(1)),
            0xC8 => self.readExtension(try self.readLength(2)),
            0xC9 => self.readExtension(try self.readLength(4)),
            0xCA => .Ok(Value.Float(Float64(from: Float32(bitPattern: UInt32(truncating: try self.readBigEndian(4)))))),
            0xCB => .Ok(Value.Float(Float64(bitPattern: try self.readBigEndian(8)))),
            0xCC => .Ok(Value.integer(try self.readBigEndian(1))),
            0xCD => .Ok(Value.integer(try self.readBigEndian(2))),
            0xCE => .Ok(Value.integer(try self.readBigEndian(4))),
            0xCF => .Ok(Value.integer(try self.readBigEndian(8))),
            0xD0 => .Ok(Value.Int(try self.readSigned(1))),
            0xD1 => .Ok(Value.Int(try self.readSigned(2))),
            0xD2 => .Ok(Value.Int(try self.readSigned(4))),
            0xD3 => .Ok(Value.Int(try self.readSigned(8))),
            0xD4 => self.readExtension(1),
            0xD5 => self.readExtension(2),
            0xD6 => self.readExtension(4),
            0xD7 => self.readExtension(8),
            0xD8 => self.readExtension(16),
            0xD9 => self.readString(try self.readLength(1), start),
            0xDA => self.readString(try self.readLength(2), start),
            0xDB => self.readString(try self.readLength(4), start),
            0xDC => self.readArray(try self.readLength(2)),
            0xDD => self.readArray(try self.readLength(4)),
            0xDE => self.readMap(try self.readLength(2)),
            0xDF => self.readMap(try self.readLength(4)),
            _ => throw MsgPackError(message: "0xC1 is never used", offset: start)
        }
    }

    mutating func enter() -> () throws MsgPackError {
        self.depth = self.depth + 1;
        if self.depth > MsgPackReader.maxDepth {
            throw self.error("nesting deeper than \(MsgPackReader.maxDepth) levels")
        }
        .Ok(())
    }

    mutating func readArray(count: Int64) -> Value throws MsgPackError {
        try self.enter();
        var items: [Value] = [];
        for _ in 0..<count { items.append(try self.readItem()) }
        self.depth = self.depth - 1;
        Value.Arr(items)
    }

    mutating func readMap(count: Int64) -> Value throws MsgPackError {
        try self.enter();
        var obj = Object();
        for _ in 0..<count {
            let keyStart = self.pos;
            guard let .Str(key) = try self.readItem() else {
                throw MsgPackError(message: "map keys must be strings", offset: keyStart)
            }
            let _ = obj.insert(key, try self.readItem());
        }
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }
}
