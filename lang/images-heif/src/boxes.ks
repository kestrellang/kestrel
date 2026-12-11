module images.heif

import images.(ImageError)

// ISO base media file format boxes, as HEIF (AVIF and HEIC) uses them: a
// box is a 32-bit size (1 means a 64-bit size follows, 0 means "to the
// end"), a four-character type, then its body. "Full" boxes start their
// body with a version byte and 24 bits of flags.

func heifError(format: String, message: String) -> ImageError { ImageError(kind: .corrupt, format: format, message: message) }

func byteAt(data: Array[UInt8], at: Int64) -> Int64 { Int64(from: data(at)) }
func uint16At(data: Array[UInt8], at: Int64) -> Int64 { (byteAt(data, at) << 8) | byteAt(data, at + 1) }
func uint32At(data: Array[UInt8], at: Int64) -> Int64 { (uint16At(data, at) << 16) | uint16At(data, at + 2) }

/// A big-endian integer of `size` bytes (0, 4 or 8 in `iloc`; 1, 2 too).
func uintAt(data: Array[UInt8], at: Int64, size: Int64) -> Int64 {
    var v: Int64 = 0;
    for k in 0..<size { v = (v << 8) | byteAt(data, at + k); }
    v
}

/// A four-character code as an integer, for comparing box types.
func code(text: String) -> Int64 {
    let b = text.bytes;
    (Int64(from: b(0)) << 24) | (Int64(from: b(1)) << 16) | (Int64(from: b(2)) << 8) | Int64(from: b(3))
}

/// One box: its type and where its body starts and ends.
struct Box {
    let kind: Int64;
    let start: Int64;
    let end: Int64;
}

/// The boxes laid end to end between `start` and `end`.
func boxesIn(data: Array[UInt8], start: Int64, end: Int64, format: String) -> Result[Array[Box], ImageError] {
    var boxes: [Box] = [];
    var at = start;
    while at + 8 <= end {
        var size = uint32At(data, at);
        let kind = uint32At(data, at + 4);
        var header: Int64 = 8;
        if size == 1 {
            if at + 16 > end { return .Err(heifError(format, "box size ends early")); }
            if uint32At(data, at + 8) != 0 { return .Err(heifError(format, "box over 4 GB")); }
            size = uint32At(data, at + 12);
            header = 16;
        } else if size == 0 {
            size = end - at;
        }
        if size < header or at + size > end { return .Err(heifError(format, "box runs past its parent")); }
        boxes.append(Box(kind: kind, start: at + header, end: at + size));
        at += size;
    }
    .Ok(boxes)
}

/// The first box of `kind`, if any.
func findBox(boxes: Array[Box], kind: Int64) -> Box? {
    for b in boxes {
        if b.kind == kind { return .Some(b); }
    }
    .None
}

/// Bounds-checked reads within one box, for parsing its fields in order.
struct Cursor {
    let data: Array[UInt8];
    var at: Int64;
    let end: Int64;
    let format: String;

    func need(count: Int64) -> Result[(), ImageError] {
        if count < 0 or self.at + count > self.end { return .Err(heifError(self.format, "box ends early")); }
        .Ok(())
    }

    mutating func uint(size: Int64) -> Result[Int64, ImageError] {
        try self.need(size);
        let v = uintAt(self.data, self.at, size);
        self.at += size;
        .Ok(v)
    }

    mutating func u8() -> Result[Int64, ImageError] { self.uint(1) }
    mutating func u16() -> Result[Int64, ImageError] { self.uint(2) }
    mutating func u32() -> Result[Int64, ImageError] { self.uint(4) }

    /// A 64-bit field; fails past 2^63, which no real file needs.
    mutating func u64() -> Result[Int64, ImageError] {
        let high = try self.u32();
        let low = try self.u32();
        if high >= 0x80000000 { return .Err(heifError(self.format, "offset too large")); }
        .Ok((high << 32) | low)
    }

    /// A null-terminated UTF-8 string (or the rest of the box).
    mutating func string() -> String {
        var bytes: [UInt8] = [];
        while self.at < self.end {
            let b = self.data(self.at);
            self.at += 1;
            if b == 0 { break; }
            bytes.append(b);
        }
        String(fromUtf8Lossy: bytes.asSlice())
    }
}
