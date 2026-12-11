module encoding

// Hexadecimal (base16), as one-shot helpers and as stream transforms.

/// One-shot hex encoding and decoding.
///
/// # Examples
///
/// ```
/// let text = Hex.encode([0xCA, 0xFE]);              // "cafe"
/// let loud = Hex.encode(digest, uppercase: true);   // "CAFE..."
/// let bytes = try Hex.decode("CafE");               // either case
/// ```
public struct Hex {
    /// Two hex digits per byte, lowercase unless `uppercase`.
    public static func encode(bytes: &Slice[UInt8], uppercase uppercase: Bool = false) -> String {
        var encoder = HexEncoder(uppercase: uppercase);
        String(fromUtf8Unchecked: runAll(encoder, bytes))
    }

    /// Decodes hex digits of either case.
    ///
    /// # Errors
    ///
    /// `InvalidByte` for a non-hex character, `UnexpectedEnd` for an odd
    /// number of digits.
    public static func decode(text: &StringSlice) -> Result[Array[UInt8], EncodingError] {
        var decoder = HexDecoder();
        tryRunAll(decoder, text.bytes)
    }
}

/// The ASCII hex digit for a value 0 to 15.
func hexDigit(value: UInt8, uppercase uppercase: Bool) -> UInt8 {
    if value < 10 { return value.addWrapping(0x30); }
    value.addWrapping(if uppercase { 0x37 } else { 0x57 })
}

/// The value of an ASCII hex digit of either case, or null.
func hexValue(byte: UInt8) -> Int64? {
    let c = Int64(from: byte);
    if c >= 0x30 and c <= 0x39 { return c - 0x30; }
    if c >= 0x61 and c <= 0x66 { return c - 0x61 + 10; }
    if c >= 0x41 and c <= 0x46 { return c - 0x41 + 10; }
    null
}

/// Encodes bytes as hex digits, a chunk at a time.
public struct HexEncoder {
    var machine: HexEncodeMachine
    var driver: Driver

    /// @name New
    /// An encoder writing lowercase digits, or uppercase if `uppercase`.
    public init(uppercase uppercase: Bool = false) {
        self.machine = HexEncodeMachine(uppercase: uppercase);
        self.driver = Driver();
    }
}

struct HexEncodeMachine: ByteMachine {
    let uppercase: Bool

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        sink.put(hexDigit(byte >> 4, uppercase: self.uppercase), into: output);
        sink.put(hexDigit(byte & 0x0F, uppercase: self.uppercase), into: output);
        .Ok(())
    }

    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] { .Ok(true) }
}

extend HexEncoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}

/// Decodes hex digits of either case to bytes, a chunk at a time.
public struct HexDecoder {
    var machine: HexDecodeMachine
    var driver: Driver

    /// @name New
    public init() {
        self.machine = HexDecodeMachine(high: -1);
        self.driver = Driver();
    }
}

struct HexDecodeMachine: ByteMachine {
    /// The first digit of a pair, or -1 between pairs.
    var high: Int64

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        guard let some value = hexValue(byte) else {
            return .Err(.InvalidByte(byte: byte, offset: offset));
        }
        if self.high < 0 {
            self.high = value;
            return .Ok(());
        }
        sink.put(UInt8(truncating: (self.high << 4) | value), into: output);
        self.high = -1;
        .Ok(())
    }

    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if self.high >= 0 {
            self.high = -1;
            return .Err(.UnexpectedEnd);
        }
        .Ok(true)
    }
}

extend HexDecoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}
