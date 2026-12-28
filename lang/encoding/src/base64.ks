module encoding

// Base64 (RFC 4648), as one-shot helpers and as stream transforms.

/// Which characters base64 uses for the values 62 and 63.
@derive(Equatable)
public enum Base64Alphabet {
    /// `+` and `/`: MIME, PEM, data URLs, most APIs (RFC 4648 §4).
    case Standard
    /// `-` and `_`, safe in URLs and file names: JWT, tokens (RFC 4648 §5).
    case URLSafe
}

/// One-shot base64 encoding and decoding.
///
/// # Examples
///
/// ```
/// let text = Base64.encode("hi!".toBytes());                       // "aGkh"
/// let token = Base64.encode(key, alphabet: .URLSafe, padded: false);
/// let bytes = try Base64.decode(text);
/// ```
public struct Base64 {
    /// Encodes `bytes` as base64 text.
    public static func encode(bytes: &Slice[UInt8], alphabet alphabet: Base64Alphabet = .Standard, padded padded: Bool = true) -> String {
        var encoder = Base64Encoder(alphabet: alphabet, padded: padded);
        String(fromUtf8Unchecked: runAll(encoder, bytes))
    }

    /// Decodes base64 text. Padding is optional and ASCII whitespace is
    /// skipped, as in data URLs and PEM.
    ///
    /// # Errors
    ///
    /// `InvalidByte` for a character outside `alphabet` or misplaced `=`,
    /// and `UnexpectedEnd` if the text stops one character into a group.
    public static func decode(text: &StringSlice, alphabet alphabet: Base64Alphabet = .Standard) -> Result[Array[UInt8], EncodingError] {
        var decoder = Base64Decoder(alphabet: alphabet);
        tryRunAll(decoder, text.bytes)
    }
}

/// The base64 character for a 6-bit value.
func base64Character(value: Int64, alphabet: Base64Alphabet) -> UInt8 {
    if value < 26 { return UInt8(truncating: 0x41 + value); }        // A-Z
    if value < 52 { return UInt8(truncating: 0x61 + value - 26); }   // a-z
    if value < 62 { return UInt8(truncating: 0x30 + value - 52); }   // 0-9
    let urlSafe = alphabet == .URLSafe;
    if value == 62 { return if urlSafe { 0x2D } else { 0x2B }; }     // - or +
    if urlSafe { 0x5F } else { 0x2F }                                // _ or /
}

/// The 6-bit value of a base64 character, or null if `alphabet` lacks it.
func base64Value(byte: UInt8, alphabet: Base64Alphabet) -> Int64? {
    let c = Int64(from: byte);
    if c >= 0x41 and c <= 0x5A { return c - 0x41; }
    if c >= 0x61 and c <= 0x7A { return c - 0x61 + 26; }
    if c >= 0x30 and c <= 0x39 { return c - 0x30 + 52; }
    let urlSafe = alphabet == .URLSafe;
    if c == (if urlSafe { 0x2D } else { 0x2B }) { return 62; }
    if c == (if urlSafe { 0x5F } else { 0x2F }) { return 63; }
    null
}

/// True for the ASCII whitespace that decoders skip: tab, LF, FF, CR, space.
func isAsciiWhitespace(byte: UInt8) -> Bool {
    byte == 0x09 or byte == 0x0A or byte == 0x0C or byte == 0x0D or byte == 0x20
}

// ============================================================================
// ENCODER
// ============================================================================

/// Encodes bytes as base64 text, a chunk at a time.
///
/// # Examples
///
/// ```
/// var out = Buffer().transformed(by: Base64Encoder());
/// try out.writeAll(from: data);
/// let text = try out.finish();
/// ```
public struct Base64Encoder {
    var machine: Base64EncodeMachine
    var driver: Driver

    /// @name New
    /// An encoder using `alphabet`, with `=` padding unless `padded` is false.
    public init(alphabet alphabet: Base64Alphabet = .Standard, padded padded: Bool = true) {
        self.machine = Base64EncodeMachine(alphabet: alphabet, padded: padded, group: 0, count: 0);
        self.driver = Driver();
    }
}

struct Base64EncodeMachine: ByteMachine {
    let alphabet: Base64Alphabet
    let padded: Bool
    /// Up to two input bytes waiting for a third.
    var group: Int64
    var count: Int64

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        self.group = (self.group << 8) | Int64(from: byte);
        self.count += 1;
        if self.count == 3 {
            for shift in [18, 12, 6, 0] {
                sink.put(base64Character((self.group >> shift) & 63, self.alphabet), into: output);
            }
            self.group = 0;
            self.count = 0;
        }
        .Ok(())
    }

    /// A 1- or 2-byte tail becomes 2 or 3 characters, plus `=` up to 4.
    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if self.count == 0 {
            return .Ok(true);
        }
        let bits = self.group << (if self.count == 1 { 16 } else { 8 });
        sink.put(base64Character((bits >> 18) & 63, self.alphabet), into: output);
        sink.put(base64Character((bits >> 12) & 63, self.alphabet), into: output);
        if self.count == 2 {
            sink.put(base64Character((bits >> 6) & 63, self.alphabet), into: output);
        }
        if self.padded {
            for _ in self.count..<3 { sink.put(0x3D, into: output); }
        }
        self.count = 0;
        .Ok(true)
    }
}

extend Base64Encoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}

// ============================================================================
// DECODER
// ============================================================================

/// Decodes base64 text to bytes, a chunk at a time.
///
/// Padding is optional, ASCII whitespace is skipped, and leftover bits in
/// the last group are ignored, as browsers do for data URLs and `atob`.
///
/// # Examples
///
/// ```
/// var reader = (try File.open("key.b64")).buffered().transformed(by: Base64Decoder());
/// var key = Array[UInt8]();
/// try reader.readAll(into: key);
/// ```
public struct Base64Decoder {
    var machine: Base64DecodeMachine
    var driver: Driver

    /// @name New
    /// A decoder for `alphabet`.
    public init(alphabet alphabet: Base64Alphabet = .Standard) {
        self.machine = Base64DecodeMachine(alphabet: alphabet, group: 0, count: 0, padding: 0);
        self.driver = Driver();
    }
}

struct Base64DecodeMachine: ByteMachine {
    let alphabet: Base64Alphabet
    /// Characters of the current 4-character group seen so far, as bits.
    var group: Int64
    var count: Int64
    /// `=` signs seen. Once non-zero, only more `=` and whitespace may follow.
    var padding: Int64

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if isAsciiWhitespace(byte) {
            return .Ok(());
        }
        if byte == 0x3D {
            // `=` may only fill out a group of 2 or 3 characters to 4.
            if self.count < 2 or self.count + self.padding >= 4 {
                return .Err(.InvalidByte(byte: byte, offset: offset));
            }
            self.padding += 1;
            return .Ok(());
        }
        guard let some value = base64Value(byte, self.alphabet) else {
            return .Err(.InvalidByte(byte: byte, offset: offset));
        }
        if self.padding > 0 {
            return .Err(.InvalidByte(byte: byte, offset: offset));
        }
        self.group = (self.group << 6) | value;
        self.count += 1;
        if self.count == 4 {
            sink.put(UInt8(truncating: self.group >> 16), into: output);
            sink.put(UInt8(truncating: (self.group >> 8) & 0xFF), into: output);
            sink.put(UInt8(truncating: self.group & 0xFF), into: output);
            self.group = 0;
            self.count = 0;
        }
        .Ok(())
    }

    /// A trailing group of 2 or 3 characters holds 1 or 2 bytes.
    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if self.count == 1 {
            return .Err(.UnexpectedEnd);
        }
        if self.padding > 0 and self.count + self.padding != 4 {
            return .Err(.UnexpectedEnd);
        }
        if self.count == 2 {
            sink.put(UInt8(truncating: self.group >> 4), into: output);
        } else if self.count == 3 {
            sink.put(UInt8(truncating: self.group >> 10), into: output);
            sink.put(UInt8(truncating: (self.group >> 2) & 0xFF), into: output);
        }
        self.count = 0;
        self.padding = 0;
        .Ok(true)
    }
}

extend Base64Decoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}
