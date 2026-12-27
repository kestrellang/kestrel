module encoding

// Base32 (RFC 4648 §6), as one-shot helpers and as stream transforms.

/// One-shot base32 encoding and decoding: letters A–Z and digits 2–7, for
/// text that people read out or type, such as the secrets of authenticator
/// apps.
///
/// # Examples
///
/// ```
/// let text = Base32.encode("hi!".toBytes());             // "NBUSC==="
/// let shown = Base32.encode(secret, padded: false);
/// let bytes = try Base32.decode("nbus c");               // "hi!"
/// ```
public struct Base32 {
    /// Encodes `bytes` as uppercase base32 text.
    public static func encode(bytes: &Slice[UInt8], padded padded: Bool = true) -> String {
        var encoder = Base32Encoder(padded: padded);
        String(fromUtf8Unchecked: runAll(encoder, bytes))
    }

    /// Decodes base32 text of either case. Padding is optional, and
    /// ASCII whitespace and hyphens are skipped, since long keys are often
    /// written in groups.
    ///
    /// # Errors
    ///
    /// `InvalidByte` for any other character or a misplaced `=`, and
    /// `UnexpectedEnd` if a character is missing from the last group.
    public static func decode(text: &StringSlice) -> Result[Array[UInt8], EncodingError] {
        var decoder = Base32Decoder();
        tryRunAll(decoder, text.bytes)
    }
}

/// The base32 character for a 5-bit value.
func base32Character(value: Int64) -> UInt8 {
    if value < 26 { return UInt8(truncating: 0x41 + value); }   // A-Z
    UInt8(truncating: 0x32 + value - 26)                        // 2-7
}

/// The 5-bit value of a base32 character of either case, or null.
func base32Value(byte: UInt8) -> Int64? {
    let c = Int64(from: byte);
    if c >= 0x41 and c <= 0x5A { return c - 0x41; }
    if c >= 0x61 and c <= 0x7A { return c - 0x61; }
    if c >= 0x32 and c <= 0x37 { return c - 0x32 + 26; }
    null
}

/// Encodes bytes as base32 text, a chunk at a time.
public struct Base32Encoder {
    var machine: Base32EncodeMachine
    var driver: Driver

    /// @name New
    /// An encoder with `=` padding unless `padded` is false.
    public init(padded padded: Bool = true) {
        self.machine = Base32EncodeMachine(padded: padded, bits: 0, bitCount: 0, characters: 0);
        self.driver = Driver();
    }
}

struct Base32EncodeMachine: ByteMachine {
    let padded: Bool
    /// The bits not written yet, fewer than 5 between bytes.
    var bits: Int64
    var bitCount: Int64
    /// How many characters of the current group of 8 are written.
    var characters: Int64

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        self.bits = (self.bits << 8) | Int64(from: byte);
        self.bitCount += 8;
        while self.bitCount >= 5 {
            self.bitCount -= 5;
            sink.put(base32Character(self.bits >> self.bitCount), into: output);
            self.bits = self.bits & ((1 << self.bitCount) - 1);
            self.characters = (self.characters + 1) % 8;
        }
        .Ok(())
    }

    /// Leftover bits become one more character, plus `=` up to 8.
    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if self.bitCount > 0 {
            sink.put(base32Character(self.bits << (5 - self.bitCount)), into: output);
            self.characters = (self.characters + 1) % 8;
        }
        if self.padded and self.characters > 0 {
            for _ in self.characters..<8 { sink.put(0x3D, into: output); }
        }
        self.bits = 0;
        self.bitCount = 0;
        self.characters = 0;
        .Ok(true)
    }
}

extend Base32Encoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}

/// Decodes base32 text to bytes, a chunk at a time. Accepts what
/// `Base32.decode` does.
public struct Base32Decoder {
    var machine: Base32DecodeMachine
    var driver: Driver

    /// @name New
    public init() {
        self.machine = Base32DecodeMachine(bits: 0, bitCount: 0, characters: 0, padding: 0);
        self.driver = Driver();
    }
}

struct Base32DecodeMachine: ByteMachine {
    /// The bits not written yet, fewer than 8 between characters.
    var bits: Int64
    var bitCount: Int64
    /// How many characters of the current group of 8 were read.
    var characters: Int64
    /// `=` signs seen. Once non-zero, no more characters may follow.
    var padding: Int64

    /// Whether the group so far holds a whole number of bytes: 1, 3 and 6
    /// characters can't.
    var isWhole: Bool {
        self.characters != 1 and self.characters != 3 and self.characters != 6
    }

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if isAsciiWhitespace(byte) or byte == 0x2D { return .Ok(()); }
        if byte == 0x3D {
            // `=` may only fill out a started group to 8.
            if self.characters == 0 or not self.isWhole or self.characters + self.padding >= 8 {
                return .Err(.InvalidByte(byte: byte, offset: offset));
            }
            self.padding += 1;
            return .Ok(());
        }
        guard let some value = base32Value(byte) else {
            return .Err(.InvalidByte(byte: byte, offset: offset));
        }
        if self.padding > 0 { return .Err(.InvalidByte(byte: byte, offset: offset)); }
        self.bits = (self.bits << 5) | value;
        self.bitCount += 5;
        self.characters = (self.characters + 1) % 8;
        if self.bitCount >= 8 {
            self.bitCount -= 8;
            sink.put(UInt8(truncating: self.bits >> self.bitCount), into: output);
            self.bits = self.bits & ((1 << self.bitCount) - 1);
        }
        .Ok(())
    }

    /// Bits past the last byte are ignored, as in base64: some services
    /// hand out random characters as a secret, not an encoding of bytes.
    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if not self.isWhole { return .Err(.UnexpectedEnd); }
        if self.padding > 0 and self.characters + self.padding != 8 { return .Err(.UnexpectedEnd); }
        self.bits = 0;
        self.bitCount = 0;
        self.characters = 0;
        self.padding = 0;
        .Ok(true)
    }
}

extend Base32Decoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}
