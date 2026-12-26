module deflate

/// CRC-32 (IEEE 802.3, the polynomial gzip and PNG use).
///
/// # Examples
///
/// ```
/// var crc = Crc32();
/// crc.update(header);
/// crc.update(body);
/// let value = crc.value;
///
/// let once = Crc32.checksum(data);
/// ```
public struct Crc32 {
    var state: UInt32;

    public init() {
        self.state = 0xFFFFFFFF;
    }

    /// The CRC of every byte passed to `update` so far.
    public var value: UInt32 { !self.state }

    /// Feeds more bytes into the checksum, four at a time ("slicing by 4").
    public mutating func update(bytes: &Slice[UInt8]) {
        let data = bytes.asUnsafeSlice();
        let p = data.pointer;
        let t = crcTables.asUnsafeSlice().pointer;
        let n = data.count;
        var crc = self.state;
        var i: Int64 = 0;
        while i + 4 <= n {
            let word = crc ^ unsafe (UInt32(from: p.offset(by: i).read()) | (UInt32(from: p.offset(by: i + 1).read()) << 8) | (UInt32(from: p.offset(by: i + 2).read()) << 16) | (UInt32(from: p.offset(by: i + 3).read()) << 24));
            crc = unsafe (t.offset(by: 768 + Int64(from: word & 0xFF)).read() ^ t.offset(by: 512 + Int64(from: (word >> 8) & 0xFF)).read() ^ t.offset(by: 256 + Int64(from: (word >> 16) & 0xFF)).read() ^ t.offset(by: Int64(from: word >> 24)).read());
            i = i + 4;
        }
        while i < n {
            let index = Int64(from: (crc ^ UInt32(from: unsafe p.offset(by: i).read())) & 0xFF);
            crc = unsafe t.offset(by: index).read() ^ (crc >> 8);
            i = i + 1;
        }
        self.state = crc;
    }

    /// The CRC-32 of `bytes` in one call.
    public static func checksum(bytes: &Slice[UInt8]) -> UInt32 {
        var crc = Crc32();
        crc.update(bytes);
        crc.value
    }
}

/// Four 256-entry tables for the reflected polynomial 0xEDB88320: the
/// byte-at-a-time table, then each shifted one more byte. Built once.
let crcTables: Array[UInt32] = makeCrcTables();

func makeCrcTables() -> Array[UInt32] {
    var table = Array[UInt32](repeating: 0, count: 1024);
    for n in 0..<256 {
        var c = UInt32(truncating: n);
        for _ in 0..<8 {
            if (c & 1) == 1 {
                c = 0xEDB88320 ^ (c >> 1);
            } else {
                c = c >> 1;
            }
        }
        table(n) = c;
    }
    for k in 1..<4 {
        for n in 0..<256 {
            let previous = table((k - 1) * 256 + n);
            table(k * 256 + n) = table(Int64(from: previous & 0xFF)) ^ (previous >> 8);
        }
    }
    table
}

/// Adler-32, the checksum zlib streams end with.
///
/// # Examples
///
/// ```
/// let value = Adler32.checksum(data);
/// ```
public struct Adler32 {
    var a: UInt32;
    var b: UInt32;

    public init() {
        self.a = 1;
        self.b = 0;
    }

    /// The checksum of every byte passed to `update` so far.
    public var value: UInt32 { (self.b << 16) | self.a }

    /// Feeds more bytes into the checksum.
    public mutating func update(bytes: &Slice[UInt8]) {
        let data = bytes.asUnsafeSlice();
        var a = self.a;
        var b = self.b;
        var i: Int64 = 0;
        // 5552 is the most bytes that can be summed before b overflows 32 bits,
        // so the modulo only runs once per chunk.
        while i < data.count {
            var end = i + 5552;
            if end > data.count { end = data.count; }
            while i < end {
                a = a + UInt32(from: data(i));
                b = b + a;
                i = i + 1;
            }
            a = a % 65521;
            b = b % 65521;
        }
        self.a = a;
        self.b = b;
    }

    /// The Adler-32 of `bytes` in one call.
    public static func checksum(bytes: &Slice[UInt8]) -> UInt32 {
        var adler = Adler32();
        adler.update(bytes);
        adler.value
    }
}
