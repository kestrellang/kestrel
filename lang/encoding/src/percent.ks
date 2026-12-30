module encoding

// Percent-encoding, as the WHATWG URL Standard defines it: which bytes to
// escape depends on the part of the URL being written.

/// The set of bytes a `PercentEncoder` escapes.
///
/// Bytes from 0x7F up are always escaped. The named sets are the WHATWG
/// URL Standard's, each a superset of the one before it in this list:
/// `controls`, `fragment`, `query`, `specialQuery`, `path`, `userinfo`,
/// `component`, `form`. Extend one with `adding(_:)`.
///
/// # Examples
///
/// ```
/// let segment = Percent.encode("a b/c", set: .path);        // "a%20b/c"
/// let value = Percent.encode("a b/c", set: .component);     // "a%20b%2Fc"
/// let field = Percent.encode("a b&c", set: .form);          // "a+b%26c"
/// ```
@derive(Equatable)
public struct PercentEncodeSet {
    /// Bit `n` set: escape byte `n` (bytes 0 to 63).
    let low: UInt64
    /// Bit `n` set: escape byte `64 + n` (bytes 64 to 127).
    let high: UInt64
    /// Write space as `+` instead of `%20`, for form bodies.
    public let spaceAsPlus: Bool

    /// True if `byte` is escaped.
    public func contains(byte: UInt8) -> Bool {
        let n = Int64(from: byte);
        if n >= 0x7F { return true; }
        let bits = if n < 64 { self.low } else { self.high };
        (bits >> (n & 63)) & 1 == 1
    }

    /// This set plus every ASCII character in `characters`.
    public func adding(characters: &StringSlice) -> PercentEncodeSet {
        var low = self.low;
        var high = self.high;
        for byte in characters.bytes {
            let n = Int64(from: byte);
            if n < 64 {
                low = low | (1 << n);
            } else if n < 128 {
                high = high | (1 << (n - 64));
            }
        }
        PercentEncodeSet(low: low, high: high, spaceAsPlus: self.spaceAsPlus)
    }

    /// C0 controls (0x00 to 0x1F) and every byte from 0x7F up.
    public static var controls: PercentEncodeSet {
        PercentEncodeSet(low: 0xFFFFFFFF, high: 0, spaceAsPlus: false)
    }
    /// `controls` plus space `"` `<` `>` and backtick.
    public static var fragment: PercentEncodeSet { PercentEncodeSet.controls.adding(" \"<>`") }
    /// `controls` plus space `"` `#` `<` `>`.
    public static var query: PercentEncodeSet { PercentEncodeSet.controls.adding(" \"#<>") }
    /// `query` plus `'`, for URLs with special schemes such as http.
    public static var specialQuery: PercentEncodeSet { PercentEncodeSet.query.adding("'") }
    /// `query` plus `?` `^` backtick `{` `}`.
    public static var path: PercentEncodeSet { PercentEncodeSet.query.adding("?^`{}") }
    /// `path` plus `/` `:` `;` `=` `@` `[` `\` `]` `|`.
    public static var userinfo: PercentEncodeSet { PercentEncodeSet.path.adding("/:;=@[\\]|") }
    /// `userinfo` plus `$` `%` `&` `+` `,`: everything but `-._~!'()*`,
    /// letters and digits. Use it for one query value or path segment.
    public static var component: PercentEncodeSet { PercentEncodeSet.userinfo.adding("$%&+,") }
    /// `application/x-www-form-urlencoded`: `component` plus `!` `'` `(`
    /// `)` `~`, with space written as `+`.
    public static var form: PercentEncodeSet {
        let base = PercentEncodeSet.component.adding("!'()~");
        PercentEncodeSet(low: base.low, high: base.high, spaceAsPlus: true)
    }
}

/// One-shot percent-encoding and decoding.
public struct Percent {
    /// Escapes every byte of `text` in `set` as `%XX`, with uppercase hex.
    public static func encode(text: &StringSlice, set escaped: PercentEncodeSet) -> String {
        Percent.encode(bytes: text.bytes, set: escaped)
    }

    /// Escapes every byte in `set` as `%XX`, with uppercase hex.
    public static func encode(bytes bytes: &Slice[UInt8], set escaped: PercentEncodeSet) -> String {
        var encoder = PercentEncoder(set: escaped);
        String(fromUtf8Unchecked: runAll(encoder, bytes))
    }

    /// Turns each `%XX` back into its byte. A `%` not followed by two hex
    /// digits stays as it is; decoding never fails. With `plusAsSpace`,
    /// as in form bodies, `+` becomes a space.
    public static func decode(text: &StringSlice, plusAsSpace plusAsSpace: Bool = false) -> Array[UInt8] {
        var decoder = PercentDecoder(plusAsSpace: plusAsSpace);
        runAll(decoder, text.bytes)
    }

    /// `decode`, then UTF-8 with U+FFFD for invalid sequences, as URL
    /// parsers do.
    public static func decodeText(text: &StringSlice, plusAsSpace plusAsSpace: Bool = false) -> String {
        String(fromUtf8Lossy: Percent.decode(text, plusAsSpace: plusAsSpace))
    }
}

/// Percent-encodes bytes, a chunk at a time.
public struct PercentEncoder {
    var machine: PercentEncodeMachine
    var driver: Driver

    /// @name New
    /// An encoder escaping the bytes in `set`.
    public init(set escaped: PercentEncodeSet) {
        self.machine = PercentEncodeMachine(escaped: escaped);
        self.driver = Driver();
    }
}

struct PercentEncodeMachine: ByteMachine {
    let escaped: PercentEncodeSet

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if byte == 0x20 and self.escaped.spaceAsPlus {
            sink.put(0x2B, into: output);
        } else if self.escaped.contains(byte) {
            sink.put(0x25, into: output);
            sink.put(hexDigit(byte >> 4, uppercase: true), into: output);
            sink.put(hexDigit(byte & 0x0F, uppercase: true), into: output);
        } else {
            sink.put(byte, into: output);
        }
        .Ok(())
    }

    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] { .Ok(true) }
}

extend PercentEncoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}

/// Percent-decodes bytes, a chunk at a time. Never fails: a `%` not
/// followed by two hex digits passes through unchanged.
public struct PercentDecoder {
    var machine: PercentDecodeMachine
    var driver: Driver

    /// @name New
    /// A decoder that also turns `+` into space if `plusAsSpace`.
    public init(plusAsSpace plusAsSpace: Bool = false) {
        self.machine = PercentDecodeMachine(plusAsSpace: plusAsSpace, seen: 0, high: 0);
        self.driver = Driver();
    }
}

struct PercentDecodeMachine: ByteMachine {
    let plusAsSpace: Bool
    /// 0 between escapes, 1 after `%`, 2 after `%` and one hex digit.
    var seen: Int64
    /// The first hex digit's byte, when `seen` is 2.
    var high: UInt8

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.seen > 0 {
            if let some value = hexValue(byte) {
                if self.seen == 1 {
                    self.seen = 2;
                    self.high = byte;
                    return .Ok(());
                }
                let first = hexValue(self.high) ?? 0;
                sink.put(UInt8(truncating: (first << 4) | value), into: output);
                self.seen = 0;
                return .Ok(());
            }
            // Not an escape after all: the held bytes pass through, and
            // this byte starts fresh.
            self.flush(sink, into: output);
        }
        if byte == 0x25 {
            self.seen = 1;
        } else if byte == 0x2B and self.plusAsSpace {
            sink.put(0x20, into: output);
        } else {
            sink.put(byte, into: output);
        }
        .Ok(())
    }

    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        self.flush(sink, into: output);
        .Ok(true)
    }

    /// Writes a held `%` and digit unchanged.
    mutating func flush(mutating sink: Sink, mutating into output: Slice[UInt8]) {
        if self.seen > 0 { sink.put(0x25, into: output); }
        if self.seen > 1 { sink.put(self.high, into: output); }
        self.seen = 0;
    }
}

extend PercentDecoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}
