// In-memory tar checks: writer/reader round trips, long names through
// ustar prefix and PAX, base-256 numbers, and malformed archives. Prints
// one PASS/FAIL line per check.

module tar.tests

import tar.(TarReader, TarWriter, TarHeader, EntryKind)
import std.streams.(Buffer, Cursor, IoErrorKind)

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func bytes(text: String) -> Array[UInt8] {
    var out = Array[UInt8]();
    out.append(contentsOf: text.bytes);
    out
}

func repeated(text: String, count: Int64) -> String {
    var out = String();
    for _ in 0..<count { out.append(text); }
    out
}

/// An archive of `entries` (path, data) as regular files.
func pack(entries: Array[(String, String)]) -> Array[UInt8] {
    var writer = TarWriter(Buffer());
    for (path, data) in entries {
        let body = bytes(data);
        match writer.append(TarHeader.file(path: path, size: body.count), data: body.asSlice()) {
            .Ok(_) => {}, .Err(e) => println("FAIL pack \(path): \(e)")
        }
    }
    match writer.finish() {
        .Ok(buffer) => buffer.toArray(),
        .Err(_) => Array[UInt8]()
    }
}

/// Every (path, data) in `archive`, or the error's kind.
func unpack(archive: Array[UInt8]) -> Result[Array[(String, String)], IoError] {
    var reader = TarReader(Cursor(bytes: archive));
    var out = Array[(String, String)]();
    while let .Some(header) = try reader.next() {
        let data = try reader.readData();
        out.append((header.path.clone(), String(fromUtf8Lossy: data.asSlice())));
    }
    .Ok(out)
}

func roundTrips(entries: Array[(String, String)]) -> Bool {
    match unpack(pack(entries)) {
        .Ok(got) => {
            if got.count != entries.count { return false; }
            for i in 0..<got.count {
                if got(i).0 != entries(i).0 or got(i).1 != entries(i).1 { return false; }
            }
            true
        },
        .Err(_) => false
    }
}

func errorKind(archive: Array[UInt8]) -> String {
    match unpack(archive) {
        .Ok(_) => "ok",
        .Err(e) => e.kind.description()
    }
}

@main
func main() {
    check("empty archive", match unpack(pack([])) { .Ok(e) => e.count == 0, .Err(_) => false });
    check("archive is whole blocks", pack([("a", "hello")]).count == 512 * 4);
    check("small files", roundTrips([("a.txt", "hello"), ("b/c.txt", ""), ("d", repeated("x", 512)), ("e", repeated("y", 513))]));

    let name100 = repeated("n", 100);
    let name101 = repeated("n", 101);
    check("100-byte name", roundTrips([(name100, "100")]));
    check("101-byte name via PAX", roundTrips([(name101, "101")]));
    let split = repeated("dir/", 30) + "file.txt";
    check("prefix/name split", roundTrips([(split, "split")]));
    let unsplittable = repeated("x", 120) + "/" + repeated("y", 150);
    check("unsplittable path via PAX", roundTrips([(unsplittable, "pax")]));
    check("unicode path", roundTrips([("café/日本語.txt", "unicode")]));

    // Links, directories, long link targets and uncommon fields.
    var writer = TarWriter(Buffer());
    var dir = TarHeader.directory(path: "dir");
    dir.mode = 448;
    let empty = Array[UInt8]();
    let _ = writer.append(dir, data: empty.asSlice());
    let _ = writer.append(TarHeader.symbolicLink(path: "dir/link", to: repeated("t", 150)), data: empty.asSlice());
    var big = TarHeader.file(path: "big-fields", size: 1);
    big.userId = 10000000000;
    big.modified = -86400;
    big.userName = repeated("u", 40);
    let _ = writer.append(big, data: bytes("!").asSlice());
    let archive = match writer.finish() { .Ok(b) => b.toArray(), .Err(_) => Array[UInt8]() };
    var reader = TarReader(Cursor(bytes: archive));
    match reader.next() {
        .Ok(.Some(h)) => check("directory entry", h.kind == .Directory and h.path == "dir/" and h.mode == 448),
        _ => check("directory entry", false)
    }
    match reader.next() {
        .Ok(.Some(h)) => check("long symlink target", h.kind == .SymbolicLink and h.linkTarget == repeated("t", 150) and h.size == 0),
        _ => check("long symlink target", false)
    }
    match reader.next() {
        .Ok(.Some(h)) => {
            check("base-256 uid", h.userId == 10000000000);
            check("negative mtime", h.modified == -86400);
            check("long user name via PAX", h.userName == repeated("u", 40));
        },
        _ => check("big fields", false)
    }
    check("end after entries", match reader.next() { .Ok(.None) => true, _ => false });

    // Unread data is skipped by next().
    var skipping = TarReader(Cursor(bytes: pack([("a", repeated("a", 1000)), ("b", "bee")])));
    let _ = skipping.next();
    match skipping.next() {
        .Ok(.Some(h)) => check("skips unread data", h.path == "b" and (skipping.readText() ?? "") == "bee"),
        _ => check("skips unread data", false)
    }

    // Malformed archives.
    let good = pack([("file.txt", repeated("z", 2000))]);
    var truncated = Array[UInt8]();
    truncated.append(contentsOf: good(0..<1000));
    check("truncated data is unexpected end", errorKind(truncated) == "unexpected end of stream");
    var halfHeader = Array[UInt8]();
    halfHeader.append(contentsOf: good(0..<300));
    check("truncated header is unexpected end", errorKind(halfHeader) == "unexpected end of stream");
    var corrupt = good.clone();
    corrupt(10) = corrupt(10) ^ 1;
    check("bad checksum is invalid data", errorKind(corrupt) == "invalid data");
    var noEnd = Array[UInt8]();
    noEnd.append(contentsOf: good(0..<(512 * 5)));
    check("missing end blocks accepted", errorKind(noEnd) == "ok");

    var sizeWriter = TarWriter(Buffer());
    match sizeWriter.append(TarHeader.file(path: "f", size: 10), data: bytes("short").asSlice()) {
        .Ok(_) => check("size mismatch refused", false),
        .Err(e) => check("size mismatch refused", e.kind == .InvalidInput)
    }
}
