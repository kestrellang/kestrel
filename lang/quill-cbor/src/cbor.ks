/// CBOR (RFC 8949) for the quill framework: a compact binary encoding of
/// the JSON data model plus byte strings.
///
/// Every `Value` case has a direct CBOR spelling: integers use major
/// types 0 and 1, `.Bytes` is a byte string, `.Str` a text string, `.Arr`
/// an array and `.Obj` a map with text keys (in insertion order). A float
/// is written as single precision when that loses nothing, else double.
///
/// Decoding accepts definite and indefinite lengths and half, single and
/// double floats. Tags are dropped and their content kept (a tag-0
/// date-time decodes as its string), `undefined` decodes as `.Null`, and
/// maps must have text keys, since `Value.Obj` keys are strings.
///
/// # Examples
///
/// ```
/// let bytes = try Cbor.encode(Value.Obj(["a": Value.Int(1)]));
/// // [0xA1, 0x61, 0x61, 0x01]
/// let back = try Cbor.decode(bytes);
/// ```

module quill.cbor

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError, DeserializeError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// CBOR as a quill `Format`. Its `Encoded` form is bytes.
public struct Cbor: Format {
    /// CBOR is binary.
    type Encoded = [UInt8]

    /// Encodes a `Value` as one CBOR data item. Never fails.
    public static func encode(value: Value) -> [UInt8] throws SerializeError {
        emitCbor(value)
    }

    /// Decodes exactly one CBOR data item.
    ///
    /// # Errors
    ///
    /// Throws a `DeserializeError` naming the byte offset for truncated or
    /// malformed input, a non-text map key, a negative integer below
    /// `Int64.minValue`, nesting deeper than 512 levels, or trailing bytes.
    public static func decode(source: [UInt8]) -> Value throws DeserializeError {
        parseCbor(source).mapErr { DeserializeError.custom(it.description()) }
    }

    /// `"application/cbor"`.
    public static func contentType() -> String { "application/cbor" }
}

/// Serializes `value` to CBOR bytes.
public func toCbor[T](value: T) -> [UInt8] throws SerializeError where T: Serialize {
    emitCbor(try value.toValue())
}

/// Decodes CBOR bytes and deserializes them as `T`.
public func fromCbor[T](source: [UInt8]) -> T throws DeserializeError where T: Deserialize {
    T.fromValue(try Cbor.decode(source))
}

// ============================================================================
// ERRORS
// ============================================================================

/// Malformed CBOR, with the byte offset where decoding stopped.
@derive(Cloneable)
public struct CborError {
    /// What was wrong.
    public var message: String
    /// Byte offset into the input.
    public var offset: Int64

    /// Returns `CBOR error at byte N: message`.
    public func description() -> String {
        "CBOR error at byte \(self.offset): \(self.message)"
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend CborError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

// ============================================================================
// MAJOR TYPES
// ============================================================================

/// The 3-bit major type in the top of each initial byte (RFC 8949 §3.1).
enum Major {
    case Unsigned
    case Negative
    case ByteString
    case TextString
    case Array
    case Map
    case Tag
    case Simple

    /// The major type's value, already shifted into the top 3 bits.
    var bits: UInt8 {
        match self {
            .Unsigned => 0x00,
            .Negative => 0x20,
            .ByteString => 0x40,
            .TextString => 0x60,
            .Array => 0x80,
            .Map => 0xA0,
            .Tag => 0xC0,
            .Simple => 0xE0
        }
    }
}

// ============================================================================
// ENCODE
// ============================================================================

/// Encodes `value` as one CBOR data item.
public func emitCbor(value: Value) -> [UInt8] {
    var out: [UInt8] = [];
    emitItem(value, out);
    out
}

func emitItem(value: Value, mutating out: [UInt8]) {
    match value {
        .Null => out.append(0xF6),
        .Boolean(b) => out.append(if b { 0xF5 } else { 0xF4 }),
        .Int(n) => {
            if n >= 0 {
                emitHead(.Unsigned, UInt64(bitPattern: n), out)
            } else {
                // Major type 1 stores -1 - n, which is non-negative.
                emitHead(.Negative, UInt64(bitPattern: -1 - n), out)
            }
        },
        .UInt(n) => emitHead(.Unsigned, n, out),
        .Float(f) => emitFloat(f, out),
        .Str(s) or .Text(s) => {
            emitHead(.TextString, UInt64(bitPattern: s.bytes.count), out);
            for b in s.bytes { out.append(b) }
        },
        .Bytes(bytes) => {
            emitHead(.ByteString, UInt64(bitPattern: bytes.count), out);
            out.append(contentsOf: bytes.asSlice())
        },
        .Arr(items) => {
            emitHead(.Array, UInt64(bitPattern: items.count), out);
            for item in items.iter() { emitItem(item, out) }
        },
        .Obj(obj) => {
            emitHead(.Map, UInt64(bitPattern: obj.count), out);
            for (key, item) in obj.iter() {
                emitItem(Value.Str(key), out);
                emitItem(item, out)
            }
        }
    }
}

/// Writes an initial byte and its argument in the shortest form:
/// inline below 24, then 1, 2, 4 or 8 big-endian bytes.
func emitHead(major: Major, argument: UInt64, mutating out: [UInt8]) {
    let bits = major.bits;
    if argument < 24 {
        out.append(bits | UInt8(truncating: argument));
        return;
    }
    let width: Int64 = if argument <= 0xFF { 1 } else if argument <= 0xFFFF { 2 } else if argument <= 0xFFFF_FFFF { 4 } else { 8 };
    let marker: UInt8 = match width { 1 => 24, 2 => 25, 4 => 26, _ => 27 };
    out.append(bits | marker);
    emitBigEndian(argument, width, out)
}

func emitBigEndian(value: UInt64, width: Int64, mutating out: [UInt8]) {
    var shift = (width - 1) * 8;
    while shift >= 0 {
        out.append(UInt8(truncating: value >> shift));
        shift = shift - 8;
    }
}

/// Writes single precision when it round-trips exactly (NaN included),
/// else double.
func emitFloat(f: Float64, mutating out: [UInt8]) {
    let single = Float32(rounding: f);
    if f.isNaN or Float64(from: single) == f {
        out.append(0xFA);
        emitBigEndian(UInt64(from: single.bitPattern), 4, out);
        return;
    }
    out.append(0xFB);
    emitBigEndian(f.bitPattern, 8, out)
}

// ============================================================================
// DECODE
// ============================================================================

/// Decodes exactly one CBOR data item from `source`.
public func parseCbor(source: [UInt8]) -> Value throws CborError {
    var reader = CborReader(bytes: source, pos: 0, depth: 0);
    let value = try reader.readItem();
    if reader.pos != source.count {
        throw reader.error("trailing bytes after the data item")
    }
    value
}

struct CborReader {
    var bytes: [UInt8]
    var pos: Int64
    var depth: Int64

    /// Deepest array/map/tag nesting accepted, so hostile input can't
    /// exhaust the stack.
    static var maxDepth: Int64 { 512 }

    func error(message: String) -> CborError {
        CborError(message: message, offset: self.pos)
    }

    mutating func readByte() -> UInt8 throws CborError {
        guard let some b = self.bytes(checked: self.pos) else {
            throw self.error("unexpected end of input")
        }
        self.pos = self.pos + 1;
        b
    }

    /// Reads a `width`-byte big-endian unsigned integer.
    mutating func readBigEndian(width: Int64) -> UInt64 throws CborError {
        var value: UInt64 = 0;
        for _ in 0..<width {
            value = (value << 8) | UInt64(from: try self.readByte());
        }
        value
    }

    /// Reads the argument for `info` (the low 5 bits of an initial
    /// byte). `null` means an indefinite length (info 31).
    mutating func readArgument(info: UInt8) -> UInt64? throws CborError {
        if info < 24 { return .Ok(.Some(UInt64(from: info))) }
        match info {
            24 => .Ok(.Some(try self.readBigEndian(1))),
            25 => .Ok(.Some(try self.readBigEndian(2))),
            26 => .Ok(.Some(try self.readBigEndian(4))),
            27 => .Ok(.Some(try self.readBigEndian(8))),
            31 => .Ok(null),
            _ => throw self.error("reserved additional information \(info)")
        }
    }

    /// Reads an argument that may not be indefinite (integers, tags).
    mutating func readDefiniteArgument(info: UInt8) -> UInt64 throws CborError {
        guard let some argument = try self.readArgument(info) else {
            throw self.error("indefinite length is only allowed on strings, arrays and maps")
        }
        argument
    }

    /// Reads a definite length that must fit in the remaining input.
    mutating func readLength(info: UInt8) -> Int64? throws CborError {
        guard let some length = try self.readArgument(info) else { return .Ok(null) }
        guard let some count = Int64(exactly: length) else {
            throw self.error("length \(length) is too large")
        }
        .Some(count)
    }

    mutating func enter() -> () throws CborError {
        self.depth = self.depth + 1;
        if self.depth > CborReader.maxDepth {
            throw self.error("nesting deeper than \(CborReader.maxDepth) levels")
        }
        .Ok(())
    }

    /// `true` (and consumes it) if the next byte is the 0xFF break.
    mutating func eatBreak() -> Bool {
        if self.bytes(checked: self.pos) != .Some(0xFF) { return false; }
        self.pos = self.pos + 1;
        true
    }

    mutating func readItem() -> Value throws CborError {
        let start = self.pos;
        let initial = try self.readByte();
        let info = initial & 0x1F;
        match initial >> 5 {
            0 => .Ok(Value.integer(try self.readDefiniteArgument(info))),
            1 => self.readNegative(info, start),
            2 => .Ok(Value.Bytes(try self.readByteString(info, 2))),
            3 => {
                let raw = try self.readByteString(info, 3);
                guard let some text = String(fromUtf8: raw.asSlice()) else {
                    throw CborError(message: "text string is not valid UTF-8", offset: start)
                }
                .Ok(Value.Str(text))
            },
            4 => self.readArray(info),
            5 => self.readMap(info),
            6 => {
                // Tags add meaning we don't model; keep the content.
                let _ = try self.readDefiniteArgument(info);
                try self.enter();
                let content = try self.readItem();
                self.depth = self.depth - 1;
                .Ok(content)
            },
            _ => self.readSimple(info, start)
        }
    }

    /// Major type 1: the value -1 - argument.
    mutating func readNegative(info: UInt8, start: Int64) -> Value throws CborError {
        let argument = try self.readDefiniteArgument(info);
        guard let some magnitude = Int64(exactly: argument) else {
            throw CborError(message: "negative integer is below Int64.minValue", offset: start)
        }
        Value.Int(-1 - magnitude)
    }

    /// Major types 2 and 3: a definite string, or an indefinite one made
    /// of definite chunks of the same major type.
    mutating func readByteString(info: UInt8, major: UInt8) -> [UInt8] throws CborError {
        guard let some length = try self.readLength(info) else {
            var joined: [UInt8] = [];
            while not self.eatBreak() {
                let chunkStart = self.pos;
                let chunk = try self.readByte();
                if chunk >> 5 != major or chunk & 0x1F == 31 {
                    throw CborError(message: "indefinite string chunk has the wrong type", offset: chunkStart)
                }
                joined.append(contentsOf: (try self.readByteString(chunk & 0x1F, major)).asSlice());
            }
            return .Ok(joined)
        };
        if length > self.bytes.count - self.pos {
            throw self.error("string of \(length) bytes runs past the end of input")
        }
        let chunk = self.bytes(self.pos..<(self.pos + length)).toOwned();
        self.pos = self.pos + length;
        chunk
    }

    mutating func readArray(info: UInt8) -> Value throws CborError {
        try self.enter();
        var items: [Value] = [];
        match try self.readLength(info) {
            some count => {
                for _ in 0..<count { items.append(try self.readItem()) }
            },
            null => {
                while not self.eatBreak() { items.append(try self.readItem()) }
            }
        };
        self.depth = self.depth - 1;
        Value.Arr(items)
    }

    mutating func readMap(info: UInt8) -> Value throws CborError {
        try self.enter();
        var obj = Object();
        match try self.readLength(info) {
            some count => {
                for _ in 0..<count { try self.readEntry(obj) }
            },
            null => {
                while not self.eatBreak() { try self.readEntry(obj) }
            }
        };
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }

    /// Reads one key/value pair; the key must be a text string.
    mutating func readEntry(mutating obj: Object) -> () throws CborError {
        let keyStart = self.pos;
        guard let .Str(key) = try self.readItem() else {
            throw CborError(message: "map keys must be text strings", offset: keyStart)
        }
        let value = try self.readItem();
        let _ = obj.insert(key, value);
        .Ok(())
    }

    /// Major type 7: booleans, null, undefined and floats.
    mutating func readSimple(info: UInt8, start: Int64) -> Value throws CborError {
        match info {
            20 => .Ok(Value.Boolean(false)),
            21 => .Ok(Value.Boolean(true)),
            22 => .Ok(Value.Null),
            23 => .Ok(Value.Null),
            25 => .Ok(Value.Float(halfToFloat(try self.readBigEndian(2)))),
            26 => .Ok(Value.Float(Float64(from: Float32(bitPattern: UInt32(truncating: try self.readBigEndian(4)))))),
            27 => .Ok(Value.Float(Float64(bitPattern: try self.readBigEndian(8)))),
            31 => throw CborError(message: "unexpected break", offset: start),
            _ => throw CborError(message: "unsupported simple value \(info)", offset: start)
        }
    }
}

/// Decodes an IEEE 754 half-precision float (RFC 8949 Appendix D).
func halfToFloat(half: UInt64) -> Float64 {
    let exponent = Int64(truncating: (half >> 10) & 0x1F);
    let mantissa = Float64(rounding: Int64(truncating: half & 0x3FF));
    let magnitude = if exponent == 0 {
        mantissa * powerOfTwo(-24)
    } else if exponent != 31 {
        (mantissa + 1024.0) * powerOfTwo(exponent - 25)
    } else if mantissa == 0.0 {
        1.0 / 0.0
    } else {
        0.0 / 0.0
    };
    if half & 0x8000 != 0 { -magnitude } else { magnitude }
}

/// 2^`exponent` for exponents in the normal double range.
func powerOfTwo(exponent: Int64) -> Float64 {
    Float64(bitPattern: UInt64(bitPattern: exponent + 1023) << 52)
}
