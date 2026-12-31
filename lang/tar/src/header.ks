module tar

// The 512-byte header block (POSIX ustar, with GNU's variations) and the
// PAX extended-header records that carry what ustar can't.
//
// Field layout (offset, length):
//   name 0,100  mode 100,8  uid 108,8  gid 116,8  size 124,12  mtime 136,12
//   chksum 148,8  typeflag 156,1  linkname 157,100  magic 257,6  version 263,2
//   uname 265,32  gname 297,32  devmajor 329,8  devminor 337,8  prefix 345,155

/// Every tar record is a multiple of this.
let blockSize: Int64 = 512

/// The largest value an 11-digit octal size or mtime field holds.
let maxOctal12: Int64 = 8589934591
/// The largest value a 7-digit octal mode, uid or gid field holds.
let maxOctal8: Int64 = 2097151

// ============================================================================
// ENTRY KIND
// ============================================================================

/// What an archive entry is, from its header's type flag.
public enum EntryKind: Equatable {
    /// A regular file (`0`, or NUL in old archives, or `7` contiguous).
    case File
    /// A hard link to an earlier entry (`1`); `linkTarget` names it.
    case HardLink
    /// A symbolic link (`2`); `linkTarget` is where it points.
    case SymbolicLink
    /// A character device (`3`).
    case CharacterDevice
    /// A block device (`4`).
    case BlockDevice
    /// A directory (`5`).
    case Directory
    /// A named pipe (`6`).
    case Fifo
    /// Any other type flag, such as GNU sparse files (`S`). Its data is
    /// skipped unless read.
    case Other(UInt8)

    /// The kind for a type flag byte.
    static func of(flag flag: UInt8) -> EntryKind {
        match flag {
            0 => .File, 48 => .File, 55 => .File,
            49 => .HardLink, 50 => .SymbolicLink, 51 => .CharacterDevice,
            52 => .BlockDevice, 53 => .Directory, 54 => .Fifo,
            other => .Other(other)
        }
    }

    /// The type flag byte written for this kind.
    var flag: UInt8 {
        match self {
            .File => 48, .HardLink => 49, .SymbolicLink => 50, .CharacterDevice => 51,
            .BlockDevice => 52, .Directory => 53, .Fifo => 54, .Other(f) => f
        }
    }

    public func isEqual(to other: EntryKind) -> Bool { self.flag == other.flag }
}

// ============================================================================
// HEADER
// ============================================================================

/// One archive entry's metadata. A PAX or GNU long-name record that
/// preceded it is already folded in: `path` and `linkTarget` are the full
/// names.
///
/// # Examples
///
/// ```
/// var header = TarHeader.file(path: "docs/readme.txt", size: text.bytes.count);
/// header.mode = 0o600;
/// try writer.append(header, data: text.bytes);
/// ```
@derive(Cloneable)
public struct TarHeader {
    /// The entry's path inside the archive, with `/` separators. A
    /// directory's path may end in `/`.
    public var path: String
    public var kind: EntryKind
    /// Bytes of data that follow the header. 0 for everything but files.
    public var size: Int64
    /// Permission bits, such as `0o644`.
    public var mode: UInt32
    /// Last modification, in seconds since the Unix epoch.
    public var modified: Int64
    public var userId: Int64
    public var groupId: Int64
    public var userName: String
    public var groupName: String
    /// Where a symbolic link points, or the earlier entry a hard link names.
    public var linkTarget: String

    /// @name File
    /// A regular file of `size` bytes, mode `0o644`.
    public static func file(path path: String, size size: Int64) -> TarHeader {
        TarHeader(path: path, kind: .File, size: size, mode: 420, modified: 0,
            userId: 0, groupId: 0, userName: String(), groupName: String(), linkTarget: String())
    }

    /// @name Directory
    /// A directory, mode `0o755`.
    public static func directory(path path: String) -> TarHeader {
        TarHeader(path: path, kind: .Directory, size: 0, mode: 493, modified: 0,
            userId: 0, groupId: 0, userName: String(), groupName: String(), linkTarget: String())
    }

    /// @name Symbolic Link
    /// A symbolic link at `path` pointing to `target`.
    public static func symbolicLink(path path: String, to target: String) -> TarHeader {
        TarHeader(path: path, kind: .SymbolicLink, size: 0, mode: 511, modified: 0,
            userId: 0, groupId: 0, userName: String(), groupName: String(), linkTarget: target)
    }
}

// ============================================================================
// READING FIELDS
// ============================================================================

/// The bytes of `block(start..<start + length)` up to the first NUL, as text.
func readText(block: &Slice[UInt8], start: Int64, length: Int64) -> String {
    var end = start;
    while end < start + length and block(end) != 0 {
        end = end + 1;
    }
    String(fromUtf8Lossy: block(start..<end))
}

/// A numeric field: octal digits padded with spaces or NULs, or GNU's
/// base-256 (first byte's high bit set, big-endian two's complement).
func readNumber(block: &Slice[UInt8], start: Int64, length: Int64) -> Result[Int64, IoError] {
    let first = block(start);
    if (first & 0x80) != 0 {
        // Base-256: the remaining bits of the first byte, then whole bytes.
        // 0xFF starts a negative number.
        var value: Int64 = if (first & 0x40) != 0 { -1 } else { 0 };
        value = (value << 6) | Int64(from: first & 0x3F);
        for i in (start + 1)..<(start + length) {
            value = (value << 8) | Int64(from: block(i));
        }
        return .Ok(value)
    }
    var value: Int64 = 0;
    var seenDigit = false;
    for i in start..<(start + length) {
        let b = block(i);
        if b == 0 { break; }
        if b == 32 {
            if seenDigit { break; }
            continue
        }
        if b < 48 or b > 55 {
            return .Err(invalid(.InvalidHeader("bad octal digit in numeric field")))
        }
        value = value * 8 + Int64(from: b - 48);
        seenDigit = true;
    }
    .Ok(value)
}

/// The checksum a block should carry: its bytes summed, with the checksum
/// field counted as spaces.
func checksum(block: &Slice[UInt8]) -> Int64 {
    var sum: Int64 = 0;
    for i in 0..<blockSize {
        sum = sum + if i >= 148 and i < 156 { 32 } else { Int64(from: block(i)) };
    }
    sum
}

/// True for an all-zero block, which marks the end of the archive.
func isZeroBlock(block: &Slice[UInt8]) -> Bool {
    for i in 0..<blockSize {
        if block(i) != 0 { return false; }
    }
    true
}

/// Decodes a header block. GNU long names and PAX records are applied by
/// the reader afterwards.
func parseHeader(block: &Slice[UInt8]) -> Result[(TarHeader, UInt8), IoError] {
    let recorded = try readNumber(block, 148, 8);
    if recorded != checksum(block) {
        return .Err(invalid(.InvalidHeader("checksum mismatch")))
    }
    let flag = block(156);
    var path = readText(block, 0, 100);
    // POSIX ustar ("ustar\0" + "00") splits long paths into prefix/name.
    // GNU ("ustar  \0") uses those bytes for other fields instead.
    let isPosix = block(257) == 117 and block(262) == 0;
    if isPosix and block(345) != 0 {
        path = readText(block, 345, 155) + "/" + path;
    }
    let header = TarHeader(
        path: path,
        kind: EntryKind.of(flag: flag),
        size: try readNumber(block, 124, 12),
        mode: UInt32(truncating: try readNumber(block, 100, 8) & 4095),
        modified: try readNumber(block, 136, 12),
        userId: try readNumber(block, 108, 8),
        groupId: try readNumber(block, 116, 8),
        userName: readText(block, 265, 32),
        groupName: readText(block, 297, 32),
        linkTarget: readText(block, 157, 100)
    );
    if header.size < 0 {
        return .Err(invalid(.InvalidHeader("negative size")))
    }
    .Ok((header, flag))
}

// ============================================================================
// PAX RECORDS
// ============================================================================

/// The records of a PAX extended header: `"<length> <key>=<value>\n"`,
/// where length counts the whole record.
func parsePax(data: &Slice[UInt8]) -> Result[Array[(String, String)], IoError] {
    var records = Array[(String, String)]();
    var at: Int64 = 0;
    while at < data.count {
        // A run of NULs pads the end of some writers' records.
        if data(at) == 0 { break; }
        var space = at;
        var length: Int64 = 0;
        while space < data.count and data(space) != 32 {
            let d = data(space);
            if d < 48 or d > 57 { return .Err(invalid(.InvalidPax("bad record length"))) }
            length = length * 10 + Int64(from: d - 48);
            space = space + 1;
        }
        let end = at + length;
        if length == 0 or space >= data.count or end > data.count or data(end - 1) != 10 {
            return .Err(invalid(.InvalidPax("record overruns the header")))
        }
        var equals = space + 1;
        while equals < end and data(equals) != 61 {
            equals = equals + 1;
        }
        if equals >= end {
            return .Err(invalid(.InvalidPax("record without '='")))
        }
        let key = String(fromUtf8Lossy: data((space + 1)..<equals));
        let value = String(fromUtf8Lossy: data((equals + 1)..<(end - 1)));
        records.append((key, value));
        at = end;
    }
    .Ok(records)
}

/// Applies PAX `records` to `header`. Unknown keys (`SCHILY.*`,
/// `LIBARCHIVE.*`, `atime`, ...) are ignored.
func applyPax(records: &Array[(String, String)], mutating header: TarHeader) -> Result[(), IoError] {
    for (key, value) in records {
        if key == "path" {
            header.path = value.clone();
        } else if key == "linkpath" {
            header.linkTarget = value.clone();
        } else if key == "size" {
            header.size = try paxNumber(value);
        } else if key == "uid" {
            header.userId = try paxNumber(value);
        } else if key == "gid" {
            header.groupId = try paxNumber(value);
        } else if key == "uname" {
            header.userName = value.clone();
        } else if key == "gname" {
            header.groupName = value.clone();
        } else if key == "mtime" {
            header.modified = try paxNumber(paxWholeSeconds(value));
        }
    }
    .Ok(())
}

/// A decimal PAX value.
func paxNumber(value: String) -> Result[Int64, IoError] {
    match Int64(parsing: value) {
        .Some(n) => .Ok(n),
        .None => .Err(invalid(.InvalidPax("bad number \"\(value)\"")))
    }
}

/// A PAX time without its fraction: `"1700000000.25"` is `"1700000000"`.
func paxWholeSeconds(value: String) -> String {
    match value.firstIndex(of: ".") {
        .Some(dot) => value.asSlice().subslice(from: 0, to: dot.value).toOwned(),
        .None => value.clone()
    }
}

/// One PAX record, `"<length> <key>=<value>\n"`. The length counts its own
/// digits, so it's found by trying until it agrees with itself.
func paxRecord(key: String, value: String) -> String {
    let body = key.bytes.count + value.bytes.count + 3;
    var length = body + 1;
    while "\(length)".bytes.count + body != length {
        length = length + 1;
    }
    "\(length) \(key)=\(value)\n"
}

// ============================================================================
// WRITING FIELDS
// ============================================================================

/// Writes `text`'s bytes into `block(start..)`, at most `length` of them.
func writeText(mutating block: Array[UInt8], start: Int64, length: Int64, text: &Slice[UInt8]) {
    var n = text.count;
    if n > length { n = length; }
    for i in 0..<n {
        block(start + i) = text(i);
    }
}

/// Writes `value` as zero-padded octal filling `length - 1` digits and a
/// NUL, or as GNU base-256 when it doesn't fit (or is negative).
func writeNumber(mutating block: Array[UInt8], start: Int64, length: Int64, value: Int64) {
    var limit: Int64 = 1;
    for _ in 0..<(length - 1) { limit = limit * 8; }
    if value >= 0 and value < limit {
        var v = value;
        var i = start + length - 2;
        while i >= start {
            block(i) = UInt8(truncating: 48 + (v & 7));
            v = v >> 3;
            i = i - 1;
        }
        block(start + length - 1) = 0;
        return
    }
    var v = value;
    var i = start + length - 1;
    while i > start {
        block(i) = UInt8(truncating: v & 0xFF);
        v = v >> 8;
        i = i - 1;
    }
    block(start) = if value < 0 { 0xFF } else { 0x80 };
}

/// A ustar header block for `header` with `name` and `prefix` already
/// chosen to fit.
func encodeHeader(header: &TarHeader, name: &Slice[UInt8], prefix: &Slice[UInt8], linkName: &Slice[UInt8]) -> Array[UInt8] {
    var block = Array[UInt8](repeating: 0, count: blockSize);
    writeText(block, 0, 100, name);
    writeNumber(block, 100, 8, Int64(from: header.mode));
    writeNumber(block, 108, 8, header.userId);
    writeNumber(block, 116, 8, header.groupId);
    writeNumber(block, 124, 12, header.size);
    writeNumber(block, 136, 12, header.modified);
    block(156) = header.kind.flag;
    writeText(block, 157, 100, linkName);
    writeText(block, 257, 6, "ustar".bytes);
    let zero: UInt8 = 48;
    block(263) = zero;
    block(264) = zero;
    writeText(block, 265, 32, header.userName.bytes);
    writeText(block, 297, 32, header.groupName.bytes);
    writeText(block, 345, 155, prefix);
    // The checksum is six octal digits, a NUL and a space.
    let sum = checksum(block.asSlice());
    writeNumber(block, 148, 7, sum);
    let space: UInt8 = 32;
    block(155) = space;
    block
}

/// Where to split `path` into a ustar prefix (≤155 bytes) and name
/// (≤100), at a `/`. `None` when no split fits, so PAX must carry it.
func splitUstarPath(path: &Slice[UInt8]) -> Optional[Int64] {
    if path.count <= 100 { return .Some(-1); }
    var i = path.count - 1;
    while i > 0 {
        if path(i) == 47 and i <= 155 and path.count - i - 1 <= 100 and path.count - i - 1 > 0 {
            return .Some(i)
        }
        i = i - 1;
    }
    .None
}
