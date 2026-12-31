module encoding

// TextDecoder: any WHATWG charset to UTF-8, as a Transform.
//
// Each charset's handler follows the "decoder" algorithm of its section in
// the Encoding Standard, step for step, so behavior on malformed input
// matches browsers. "Restore to queue" pushes bytes back to be stepped
// again before more input.

/// What a `TextDecoder` does with a byte order mark at the start of input.
@derive(Equatable)
public enum ByteOrderMark {
    /// A UTF-8, UTF-16BE or UTF-16LE mark picks the charset and is removed,
    /// whatever charset the decoder was made with. This is how browsers
    /// decode pages and how `Charset.decode` works.
    case Sniff
    /// A mark for the decoder's own charset is removed; anything else is
    /// decoded as text.
    case Strip
    /// Every byte is decoded as text, including a mark.
    case Keep
}

/// Decodes text in any WHATWG charset to UTF-8, a chunk at a time.
///
/// Malformed input decodes to U+FFFD, the way browsers decode it, unless
/// the decoder is `fatal`, in which case the step fails with `Malformed`.
/// Sequences split across chunks decode the same as whole ones.
///
/// # Examples
///
/// ```
/// let charset = Charset(label: response.charsetLabel) ?? .Windows1252;
/// var reader = response.body.transformed(by: TextDecoder(charset));
/// let page = try reader.readText();
/// ```
public struct TextDecoder {
    var machine: CharsetMachine
    var driver: Driver

    /// @name New
    /// A decoder for `charset`. See `ByteOrderMark` for `bom`.
    public init(charset: Charset, fatal fatal: Bool = false, bom bom: ByteOrderMark = .Sniff) {
        self.machine = CharsetMachine(charset, fatal: fatal, bom: bom);
        self.driver = Driver();
    }

    /// The charset being decoded: the one the decoder was made with, or the
    /// one a byte order mark picked.
    public var charset: Charset { self.machine.charset }
}

extend TextDecoder: Transform {
    type Failure = EncodingError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.transform(self.machine, input, into: output)
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] {
        self.driver.finish(self.machine, into: output)
    }

    public var isFinished: Bool { false }
}

/// ISO-2022-JP decoder states.
let isoASCII: Int64 = 0
let isoRoman: Int64 = 1
let isoKatakana: Int64 = 2
let isoLeadingByte: Int64 = 3
let isoTrailingByte: Int64 = 4
let isoEscapeStart: Int64 = 5
let isoEscape: Int64 = 6

/// The decoding state for every charset. Only the fields of the current
/// charset are in use.
struct CharsetMachine: ByteMachine {
    var charset: Charset
    let fatal: Bool
    let bom: ByteOrderMark
    /// Still collecting the first bytes to look for a byte order mark.
    var sniffing: Bool
    var bomBytes: Array[UInt8]
    /// Bytes restored to the queue, read back from the end.
    var restored: Array[UInt8]
    /// `charset.singleByteBlock * 128`, or -1.
    var singleBase: Int64

    // UTF-8
    var utf8CodePoint: Int64
    var utf8Seen: Int64
    var utf8Needed: Int64
    var utf8Lower: Int64
    var utf8Upper: Int64

    // UTF-16: the first byte of a code unit (-1 for none), and a lead
    // surrogate waiting for its trail (0 for none).
    var utf16Byte: Int64
    var utf16Surrogate: Int64

    // Legacy multi-byte: the leading byte (0 for none), and the bytes after
    // it for gb18030's four-byte sequences and EUC-JP's JIS X 0212 ones.
    var leading: Int64
    var gbSecond: Int64
    var gbThird: Int64
    var eucJis0212: Bool

    // ISO-2022-JP
    var isoState: Int64
    var isoOutputState: Int64
    var isoOutput: Bool

    // replacement: the one error has been reported.
    var replaced: Bool

    init(charset: Charset, fatal fatal: Bool, bom bom: ByteOrderMark) {
        self.charset = charset;
        self.fatal = fatal;
        self.bom = bom;
        self.sniffing = bom != .Keep;
        self.bomBytes = [];
        self.restored = [];
        self.singleBase = -1;
        self.utf8CodePoint = 0;
        self.utf8Seen = 0;
        self.utf8Needed = 0;
        self.utf8Lower = 0x80;
        self.utf8Upper = 0xBF;
        self.utf16Byte = -1;
        self.utf16Surrogate = 0;
        self.leading = 0;
        self.gbSecond = 0;
        self.gbThird = 0;
        self.eucJis0212 = false;
        self.isoState = isoASCII;
        self.isoOutputState = isoASCII;
        self.isoOutput = false;
        self.replaced = false;
        self.use(charset);
    }

    /// Switches to `charset`, before any byte has been decoded.
    mutating func use(charset: Charset) {
        self.charset = charset;
        self.singleBase = match charset.singleByteBlock {
            some block => block * 128,
            null => -1
        };
    }

    mutating func pushedBack() -> UInt8? {
        if self.restored.isEmpty { return null; }
        self.restored.popLast()
    }

    /// Restores `byte` so it's read next.
    mutating func restore(byte: Int64) {
        self.restored.append(UInt8(truncating: byte));
    }

    /// Restores `first` then `second`, so `first` is read next.
    mutating func restore(first: Int64, second: Int64) {
        self.restore(second);
        self.restore(first);
    }

    /// Reports malformed input: U+FFFD, or a failure when fatal.
    func fail(offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.fatal {
            return .Err(.Malformed(offset: offset));
        }
        sink.put(scalar: 0xFFFD, into: output);
        .Ok(())
    }

    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.sniffing {
            self.sniff(byte);
            return .Ok(());
        }
        let b = Int64(from: byte);
        if self.singleBase >= 0 {
            return self.singleByte(b, offset, sink, into: output);
        }
        match self.charset {
            .UTF8 => self.utf8(b, offset, sink, into: output),
            .UTF16BE => self.utf16(b, bigEndian: true, offset, sink, into: output),
            .UTF16LE => self.utf16(b, bigEndian: false, offset, sink, into: output),
            .GBK => self.gb18030(b, offset, sink, into: output),
            .GB18030 => self.gb18030(b, offset, sink, into: output),
            .Big5 => self.big5(b, offset, sink, into: output),
            .EUCJP => self.eucJP(b, offset, sink, into: output),
            .ISO2022JP => self.iso2022JP(b, offset, sink, into: output),
            .ShiftJIS => self.shiftJIS(b, offset, sink, into: output),
            .EUCKR => self.eucKR(b, offset, sink, into: output),
            .Replacement => self.replacement(offset, sink, into: output),
            _ => self.userDefined(b, sink, into: output)
        }
    }

    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        if self.sniffing {
            // Too short for a mark: decode what was collected.
            self.endSniffing();
            return .Ok(false);
        }
        match self.charset {
            .UTF8 => {
                if self.utf8Needed == 0 { return .Ok(true); }
                self.utf8Needed = 0;
                self.utf8Seen = 0;
                self.utf8CodePoint = 0;
            },
            .UTF16BE or .UTF16LE => {
                if self.utf16Byte < 0 and self.utf16Surrogate == 0 { return .Ok(true); }
                self.utf16Byte = -1;
                self.utf16Surrogate = 0;
            },
            .GBK or .GB18030 => {
                if self.leading == 0 and self.gbSecond == 0 and self.gbThird == 0 { return .Ok(true); }
                self.leading = 0;
                self.gbSecond = 0;
                self.gbThird = 0;
            },
            .Big5 or .EUCJP or .ShiftJIS or .EUCKR => {
                if self.leading == 0 { return .Ok(true); }
                self.leading = 0;
            },
            .ISO2022JP => return self.iso2022JPEnd(sink, into: output),
            _ => return .Ok(true)
        };
        try self.fail(-1, sink, into: output);
        .Ok(true)
    }

    // ------------------------------------------------------------------------
    // Byte order mark
    // ------------------------------------------------------------------------

    /// Collects up to three bytes, until they make a mark or can't.
    mutating func sniff(byte: UInt8) {
        self.bomBytes.append(byte);
        if let some (found, length) = Charset.sniff(self.bomBytes) {
            if self.bom == .Sniff or found == self.charset {
                self.sniffing = false;
                self.use(found);
                // A UTF-16 mark is two bytes; anything after it is text.
                if length < self.bomBytes.count {
                    self.restore(Int64(from: self.bomBytes(length)));
                }
                self.bomBytes.clear();
                return;
            }
        }
        let b = self.bomBytes;
        let prefix = (b.count == 1 and (b(0) == 0xEF or b(0) == 0xFE or b(0) == 0xFF))
            or (b.count == 2 and b(0) == 0xEF and b(1) == 0xBB);
        if not prefix {
            self.endSniffing();
        }
    }

    /// No mark: the collected bytes are decoded as text.
    mutating func endSniffing() {
        self.sniffing = false;
        var i = self.bomBytes.count;
        while i > 0 {
            i -= 1;
            self.restore(Int64(from: self.bomBytes(i)));
        }
        self.bomBytes.clear();
    }

    // ------------------------------------------------------------------------
    // Single-byte, x-user-defined and replacement
    // ------------------------------------------------------------------------

    func singleByte(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if b < 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        guard let some codePoint = indexCodePoint(SINGLE_BYTE_TABLE, self.singleBase + b - 0x80) else {
            return self.fail(offset, sink, into: output);
        }
        sink.put(scalar: codePoint, into: output);
        .Ok(())
    }

    func userDefined(b: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        sink.put(scalar: if b < 0x80 { b } else { 0xF780 + b - 0x80 }, into: output);
        .Ok(())
    }

    /// Any input at all is one error; the rest is dropped.
    mutating func replacement(offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.replaced { return .Ok(()); }
        self.replaced = true;
        self.fail(offset, sink, into: output)
    }

    // ------------------------------------------------------------------------
    // UTF-8 and UTF-16
    // ------------------------------------------------------------------------

    mutating func utf8(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.utf8Needed == 0 {
            if b < 0x80 {
                sink.put(scalar: b, into: output);
            } else if b >= 0xC2 and b <= 0xDF {
                self.utf8Needed = 1;
                self.utf8CodePoint = b & 0x1F;
            } else if b >= 0xE0 and b <= 0xEF {
                // No overlong forms, and no surrogates.
                if b == 0xE0 { self.utf8Lower = 0xA0; }
                if b == 0xED { self.utf8Upper = 0x9F; }
                self.utf8Needed = 2;
                self.utf8CodePoint = b & 0xF;
            } else if b >= 0xF0 and b <= 0xF4 {
                // No overlong forms, and nothing above U+10FFFF.
                if b == 0xF0 { self.utf8Lower = 0x90; }
                if b == 0xF4 { self.utf8Upper = 0x8F; }
                self.utf8Needed = 3;
                self.utf8CodePoint = b & 0x7;
            } else {
                return self.fail(offset, sink, into: output);
            }
            return .Ok(());
        }
        if b < self.utf8Lower or b > self.utf8Upper {
            // The sequence is cut short; this byte may start the next one.
            self.utf8CodePoint = 0;
            self.utf8Needed = 0;
            self.utf8Seen = 0;
            self.utf8Lower = 0x80;
            self.utf8Upper = 0xBF;
            self.restore(b);
            return self.fail(offset, sink, into: output);
        }
        self.utf8Lower = 0x80;
        self.utf8Upper = 0xBF;
        self.utf8CodePoint = (self.utf8CodePoint << 6) | (b & 0x3F);
        self.utf8Seen += 1;
        if self.utf8Seen == self.utf8Needed {
            sink.put(scalar: self.utf8CodePoint, into: output);
            self.utf8CodePoint = 0;
            self.utf8Needed = 0;
            self.utf8Seen = 0;
        }
        .Ok(())
    }

    mutating func utf16(b: Int64, bigEndian bigEndian: Bool, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.utf16Byte < 0 {
            self.utf16Byte = b;
            return .Ok(());
        }
        let unit = if bigEndian { (self.utf16Byte << 8) | b } else { (b << 8) | self.utf16Byte };
        self.utf16Byte = -1;
        if self.utf16Surrogate != 0 {
            let lead = self.utf16Surrogate;
            self.utf16Surrogate = 0;
            if unit >= 0xDC00 and unit <= 0xDFFF {
                sink.put(scalar: 0x10000 + ((lead - 0xD800) << 10) + (unit - 0xDC00), into: output);
                return .Ok(());
            }
            // A lead surrogate without its trail: this unit is read again.
            if bigEndian {
                self.restore(unit >> 8, unit & 0xFF);
            } else {
                self.restore(unit & 0xFF, unit >> 8);
            }
            return self.fail(offset, sink, into: output);
        }
        if unit >= 0xD800 and unit <= 0xDBFF {
            self.utf16Surrogate = unit;
            return .Ok(());
        }
        if unit >= 0xDC00 and unit <= 0xDFFF {
            return self.fail(offset, sink, into: output);
        }
        sink.put(scalar: unit, into: output);
        .Ok(())
    }

    // ------------------------------------------------------------------------
    // Chinese: GBK, gb18030 and Big5
    // ------------------------------------------------------------------------

    mutating func gb18030(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.gbThird != 0 {
            if b < 0x30 or b > 0x39 {
                let second = self.gbSecond;
                let third = self.gbThird;
                self.leading = 0;
                self.gbSecond = 0;
                self.gbThird = 0;
                self.restore(b);
                self.restore(second, third);
                return self.fail(offset, sink, into: output);
            }
            let pointer = (self.leading - 0x81) * (10 * 126 * 10)
                + (self.gbSecond - 0x30) * (10 * 126)
                + (self.gbThird - 0x81) * 10 + b - 0x30;
            self.leading = 0;
            self.gbSecond = 0;
            self.gbThird = 0;
            guard let some codePoint = gb18030RangesCodePoint(pointer) else {
                return self.fail(offset, sink, into: output);
            }
            sink.put(scalar: codePoint, into: output);
            return .Ok(());
        }
        if self.gbSecond != 0 {
            if b >= 0x81 and b <= 0xFE {
                self.gbThird = b;
                return .Ok(());
            }
            let second = self.gbSecond;
            self.leading = 0;
            self.gbSecond = 0;
            self.restore(second, b);
            return self.fail(offset, sink, into: output);
        }
        if self.leading != 0 {
            if b >= 0x30 and b <= 0x39 {
                self.gbSecond = b;
                return .Ok(());
            }
            let lead = self.leading;
            self.leading = 0;
            let byteOffset = if b < 0x7F { 0x40 } else { 0x41 };
            if (b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFE) {
                if let some codePoint = indexCodePoint(GB18030_TABLE, (lead - 0x81) * 190 + (b - byteOffset)) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            if b < 0x80 { self.restore(b); }
            return self.fail(offset, sink, into: output);
        }
        if b < 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        if b == 0x80 {
            sink.put(scalar: 0x20AC, into: output);
            return .Ok(());
        }
        if b <= 0xFE {
            self.leading = b;
            return .Ok(());
        }
        self.fail(offset, sink, into: output)
    }

    mutating func big5(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.leading != 0 {
            let lead = self.leading;
            self.leading = 0;
            let byteOffset = if b < 0x7F { 0x40 } else { 0x62 };
            if (b >= 0x40 and b <= 0x7E) or (b >= 0xA1 and b <= 0xFE) {
                let pointer = (lead - 0x81) * 157 + (b - byteOffset);
                // Four pointers decode to a letter plus a combining mark.
                let pair = match pointer {
                    1133 => (0x00CA, 0x0304),
                    1135 => (0x00CA, 0x030C),
                    1164 => (0x00EA, 0x0304),
                    1166 => (0x00EA, 0x030C),
                    _ => (0, 0)
                };
                if pair.0 != 0 {
                    sink.put(scalar: pair.0, into: output);
                    sink.put(scalar: pair.1, into: output);
                    return .Ok(());
                }
                if let some codePoint = big5CodePoint(pointer) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            if b < 0x80 { self.restore(b); }
            return self.fail(offset, sink, into: output);
        }
        if b < 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        if b >= 0x81 and b <= 0xFE {
            self.leading = b;
            return .Ok(());
        }
        self.fail(offset, sink, into: output)
    }

    // ------------------------------------------------------------------------
    // Japanese: EUC-JP, ISO-2022-JP and Shift_JIS
    // ------------------------------------------------------------------------

    mutating func eucJP(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.leading == 0x8E and b >= 0xA1 and b <= 0xDF {
            self.leading = 0;
            sink.put(scalar: 0xFF61 - 0xA1 + b, into: output);
            return .Ok(());
        }
        if self.leading == 0x8F and b >= 0xA1 and b <= 0xFE {
            self.eucJis0212 = true;
            self.leading = b;
            return .Ok(());
        }
        if self.leading != 0 {
            let lead = self.leading;
            self.leading = 0;
            let jis0212 = self.eucJis0212;
            self.eucJis0212 = false;
            if lead >= 0xA1 and lead <= 0xFE and b >= 0xA1 and b <= 0xFE {
                let pointer = (lead - 0xA1) * 94 + b - 0xA1;
                let table = if jis0212 { JIS0212_TABLE } else { JIS0208_TABLE };
                if let some codePoint = indexCodePoint(table, pointer) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            if b < 0x80 { self.restore(b); }
            return self.fail(offset, sink, into: output);
        }
        if b < 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        if b == 0x8E or b == 0x8F or (b >= 0xA1 and b <= 0xFE) {
            self.leading = b;
            return .Ok(());
        }
        self.fail(offset, sink, into: output)
    }

    mutating func shiftJIS(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.leading != 0 {
            let lead = self.leading;
            self.leading = 0;
            let byteOffset = if b < 0x7F { 0x40 } else { 0x41 };
            let leadOffset = if lead < 0xA0 { 0x81 } else { 0xC1 };
            if (b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFC) {
                let pointer = (lead - leadOffset) * 188 + b - byteOffset;
                // Windows' end-user-defined characters map to private use.
                if pointer >= 8836 and pointer <= 10715 {
                    sink.put(scalar: 0xE000 - 8836 + pointer, into: output);
                    return .Ok(());
                }
                if let some codePoint = indexCodePoint(JIS0208_TABLE, pointer) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            if b < 0x80 { self.restore(b); }
            return self.fail(offset, sink, into: output);
        }
        if b <= 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        if b >= 0xA1 and b <= 0xDF {
            sink.put(scalar: 0xFF61 - 0xA1 + b, into: output);
            return .Ok(());
        }
        if (b >= 0x81 and b <= 0x9F) or (b >= 0xE0 and b <= 0xFC) {
            self.leading = b;
            return .Ok(());
        }
        self.fail(offset, sink, into: output)
    }

    mutating func iso2022JP(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        let state = self.isoState;
        if b == 0x1B and state != isoEscapeStart and state != isoEscape {
            self.isoState = isoEscapeStart;
            // An escape cutting a two-byte character short is an error.
            if state == isoTrailingByte {
                return self.fail(offset, sink, into: output);
            }
            return .Ok(());
        }
        if state == isoASCII or state == isoRoman {
            if b <= 0x7F and b != 0x0E and b != 0x0F {
                self.isoOutput = false;
                let codePoint = if state == isoRoman and b == 0x5C { 0xA5 } else if state == isoRoman and b == 0x7E { 0x203E } else { b };
                sink.put(scalar: codePoint, into: output);
                return .Ok(());
            }
            self.isoOutput = false;
            return self.fail(offset, sink, into: output);
        }
        if state == isoKatakana {
            self.isoOutput = false;
            if b >= 0x21 and b <= 0x5F {
                sink.put(scalar: 0xFF61 - 0x21 + b, into: output);
                return .Ok(());
            }
            return self.fail(offset, sink, into: output);
        }
        if state == isoLeadingByte {
            self.isoOutput = false;
            if b >= 0x21 and b <= 0x7E {
                self.leading = b;
                self.isoState = isoTrailingByte;
                return .Ok(());
            }
            return self.fail(offset, sink, into: output);
        }
        if state == isoTrailingByte {
            self.isoState = isoLeadingByte;
            if b >= 0x21 and b <= 0x7E {
                if let some codePoint = indexCodePoint(JIS0208_TABLE, (self.leading - 0x21) * 94 + b - 0x21) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            return self.fail(offset, sink, into: output);
        }
        if state == isoEscapeStart {
            if b == 0x24 or b == 0x28 {
                self.leading = b;
                self.isoState = isoEscape;
                return .Ok(());
            }
            self.restore(b);
            self.isoOutput = false;
            self.isoState = self.isoOutputState;
            return self.fail(offset, sink, into: output);
        }
        // Escape: the byte after ESC $ or ESC ( picks the next state.
        let lead = self.leading;
        self.leading = 0;
        var next: Int64 = -1;
        if lead == 0x28 and b == 0x42 { next = isoASCII; }
        if lead == 0x28 and b == 0x4A { next = isoRoman; }
        if lead == 0x28 and b == 0x49 { next = isoKatakana; }
        if lead == 0x24 and (b == 0x40 or b == 0x42) { next = isoLeadingByte; }
        if next >= 0 {
            self.isoState = next;
            self.isoOutputState = next;
            // Two escapes in a row with no text between are an error.
            let hadOutput = self.isoOutput;
            self.isoOutput = true;
            if hadOutput {
                return self.fail(offset, sink, into: output);
            }
            return .Ok(());
        }
        self.restore(lead, b);
        self.isoOutput = false;
        self.isoState = self.isoOutputState;
        self.fail(offset, sink, into: output)
    }

    mutating func iso2022JPEnd(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError] {
        let state = self.isoState;
        if state == isoTrailingByte {
            self.isoState = isoLeadingByte;
        } else if state == isoEscapeStart {
            self.isoOutput = false;
            self.isoState = self.isoOutputState;
        } else if state == isoEscape {
            self.restore(self.leading);
            self.leading = 0;
            self.isoOutput = false;
            self.isoState = self.isoOutputState;
            try self.fail(-1, sink, into: output);
            return .Ok(false);
        } else {
            return .Ok(true);
        }
        try self.fail(-1, sink, into: output);
        .Ok(true)
    }

    // ------------------------------------------------------------------------
    // Korean: EUC-KR
    // ------------------------------------------------------------------------

    mutating func eucKR(b: Int64, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError] {
        if self.leading != 0 {
            let lead = self.leading;
            self.leading = 0;
            if b >= 0x41 and b <= 0xFE {
                if let some codePoint = indexCodePoint(EUC_KR_TABLE, (lead - 0x81) * 190 + (b - 0x41)) {
                    sink.put(scalar: codePoint, into: output);
                    return .Ok(());
                }
            }
            if b < 0x80 { self.restore(b); }
            return self.fail(offset, sink, into: output);
        }
        if b < 0x80 {
            sink.put(scalar: b, into: output);
            return .Ok(());
        }
        if b >= 0x81 and b <= 0xFE {
            self.leading = b;
            return .Ok(());
        }
        self.fail(offset, sink, into: output)
    }
}
