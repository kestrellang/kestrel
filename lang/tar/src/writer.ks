module tar

/// Writes a tar archive to any stream.
///
/// Entries are POSIX ustar. A path or link target too long for ustar's
/// fields goes in a PAX extended header (`x`) before the entry, which GNU
/// tar, bsdtar and every modern reader understand. A number too large for
/// its octal field is written in GNU base-256.
///
/// `finish()` writes the two zero blocks that end the archive and returns
/// the inner writer. Dropping the writer does that too, but an error is
/// lost then.
///
/// # Examples
///
/// ```
/// var writer = TarWriter(Buffer());
/// try writer.append(TarHeader.file(path: "hello.txt", size: 5), data: "hello".bytes);
/// try writer.appendTree(from: Path("assets"), as: "assets");
/// let buffer = try writer.finish();
/// ```
public struct TarWriter[W]: not Copyable where W: Writable, W: not Copyable, W: not Static {
    var inner: Optional[W]

    /// @name From Writer
    /// Writes an archive into `inner`.
    public init(consuming inner: W) {
        self.inner = .Some(inner);
    }

    /// Appends an entry whose data is `data`. For anything but a file or
    /// hard link, `data` must be empty.
    ///
    /// # Errors
    ///
    /// `InvalidInput` (cause `SizeMismatch`) when `data.count` isn't
    /// `header.size`.
    public mutating func append(header: TarHeader, data data: &Slice[UInt8]) -> Result[(), IoError] {
        if data.count != dataSize(header) {
            return .Err(tarError(.InvalidInput, .SizeMismatch(header.path.clone())))
        }
        try self.writeHeader(header);
        try self.writeRaw(data);
        self.writePadding(data.count)
    }

    /// Appends an entry whose `header.size` bytes of data come from
    /// `reader`.
    ///
    /// # Errors
    ///
    /// `UnexpectedEnd` (cause `SizeMismatch`) when `reader` ends early.
    /// The archive is unusable after that.
    public mutating func append[R](header: TarHeader, mutating from reader: R) -> Result[(), IoError] where R: Readable, R: not Copyable, R: not Static {
        try self.writeHeader(header);
        let size = dataSize(header);
        var buffer = Array[UInt8](repeating: 0, count: 32768);
        var left = size;
        while left > 0 {
            let want = if left < buffer.count { left } else { buffer.count };
            let n = try reader.read(into: buffer(0..<want));
            if n == 0 {
                return .Err(tarError(.UnexpectedEnd, .SizeMismatch(header.path.clone())))
            }
            try self.writeRaw(buffer(0..<n));
            left = left - n;
        }
        self.writePadding(size)
    }

    /// Appends the file, directory or symbolic link at `source` as `name`,
    /// with its mode, size and modification time. A directory's contents
    /// aren't included; see `appendTree`.
    public mutating func appendPath(from source: Path, as name: String) -> Result[(), IoError] {
        let meta = try Metadata.ofSymbolicLink(source);
        var header = TarHeader.file(path: name, size: 0);
        header.mode = meta.permissions.mode & 4095;
        // Metadata times are nanoseconds; tar's are seconds.
        header.modified = meta.modified / 1000000000;
        if meta.isSymbolicLink {
            header.kind = .SymbolicLink;
            header.linkTarget = (try SymbolicLink.read(source)).string;
            return self.append(header, data: Array[UInt8]().asSlice())
        }
        if meta.isDirectory {
            header.kind = .Directory;
            return self.append(header, data: Array[UInt8]().asSlice())
        }
        if not meta.isFile {
            return .Err(IoError(kind: .Unsupported).at(path: source.string))
        }
        header.size = meta.size;
        var file = try File.open(source);
        self.append(header, from: file)
    }

    /// Appends `source` as `name`, then everything under it, recursively,
    /// in name order so the same tree always packs the same way. Symbolic
    /// links are stored as links, not followed.
    ///
    /// # Examples
    ///
    /// ```
    /// try writer.appendTree(from: Path("build/out"), as: "pkg");
    /// ```
    public mutating func appendTree(from source: Path, as name: String) -> Result[(), IoError] {
        try self.appendPath(from: source, as: name);
        if not (try Metadata.ofSymbolicLink(source)).isDirectory {
            return .Ok(())
        }
        var names = Array[String]();
        for entry in try Directory.entries(source) {
            names.append((try entry).name);
        }
        names.sort();
        let base = if name.isEmpty or name.ends(with: "/") { name.clone() } else { name + "/" };
        for child in names {
            try self.appendTree(from: source.joined(with: Path(child)), as: base + child);
        }
        .Ok(())
    }

    /// Ends the archive with two zero blocks, flushes, and returns the
    /// inner writer.
    public consuming func finish() -> Result[W, IoError] {
        try self.writeEnd();
        match self.inner.take() {
            .Some(w) => .Ok(w),
            .None => .Err(IoError(kind: .BrokenPipe))
        }
    }

    /// Writes the end-of-archive blocks and flushes, once.
    internal mutating func writeEnd() -> Result[(), IoError] {
        let zeros = Array[UInt8](repeating: 0, count: blockSize * 2);
        try self.writeRaw(zeros.asSlice());
        self.inner?.flush() ?? .Ok(())
    }

    /// Writes the header blocks for `header`: a PAX record first when its
    /// names don't fit ustar.
    internal mutating func writeHeader(header: TarHeader) -> Result[(), IoError] {
        var path = header.path.clone();
        if header.kind == .Directory and not path.ends(with: "/") {
            path.append("/");
        }
        var pathBytes = Array[UInt8]();
        pathBytes.append(contentsOf: path.bytes);
        let split = splitUstarPath(pathBytes.asSlice());
        let linkFits = header.linkTarget.bytes.count <= 100;
        let userFits = header.userName.bytes.count <= 32 and header.groupName.bytes.count <= 32;
        var pax = String();
        if split.isNone { pax.append(paxRecord("path", path)); }
        if not linkFits { pax.append(paxRecord("linkpath", header.linkTarget)); }
        if not userFits {
            pax.append(paxRecord("uname", header.userName));
            pax.append(paxRecord("gname", header.groupName));
        }
        if not pax.isEmpty {
            var paxHeader = TarHeader.file(path: paxName(path), size: pax.bytes.count);
            paxHeader.kind = .Other(120);
            paxHeader.modified = header.modified;
            let name = paxHeader.path.bytes;
            try self.writeRaw(encodeHeader(paxHeader, name, Array[UInt8]().asSlice(), Array[UInt8]().asSlice()).asSlice());
            try self.writeRaw(pax.bytes);
            try self.writePadding(pax.bytes.count);
        }
        // When PAX carries a field, ustar gets a truncated copy for old readers.
        let (name, prefix) = match split {
            .Some(-1) => (pathBytes.asSlice(), Array[UInt8]().asSlice()),
            .Some(at) => (pathBytes((at + 1)..), pathBytes(0..<at)),
            .None => (pathBytes(0..<lengthAtMost(pathBytes.count, 100)), Array[UInt8]().asSlice())
        };
        let link = header.linkTarget.bytes;
        let block = encodeHeader(header, name, prefix, link(0..<lengthAtMost(link.count, 100)));
        self.writeRaw(block.asSlice())
    }

    internal mutating func writeRaw(bytes: &Slice[UInt8]) -> Result[(), IoError] {
        self.inner?.writeAll(from: bytes) ?? .Err(IoError(kind: .BrokenPipe))
    }

    /// Zero bytes from the end of `count` bytes of data to the next block.
    internal mutating func writePadding(count: Int64) -> Result[(), IoError] {
        let pad = (blockSize - count % blockSize) % blockSize;
        if pad == 0 { return .Ok(()) }
        let zeros = Array[UInt8](repeating: 0, count: pad);
        self.writeRaw(zeros.asSlice())
    }

    /// A best-effort end of archive; errors are lost. Call `finish()` to
    /// see them.
    deinit {
        if self.inner.isSome {
            let _ = self.writeEnd();
        }
    }
}

/// The data bytes an entry with `header` carries.
func dataSize(header: &TarHeader) -> Int64 {
    if carriesNoData(header.kind) { 0 } else { header.size }
}

func lengthAtMost(count: Int64, limit: Int64) -> Int64 {
    if count < limit { count } else { limit }
}

/// The name of the PAX header entry for `path`, as GNU tar spells it:
/// `PaxHeaders/<last component>`, cut to fit ustar's 100-byte name.
func paxName(path: String) -> String {
    let trimmed = if path.ends(with: "/") { path.asSlice().subslice(from: 0, to: path.bytes.count - 1).toOwned() } else { path.clone() };
    let base = match trimmed.lastIndex(of: "/") {
        .Some(i) => trimmed.asSlice().subslice(from: i.value + 1, to: trimmed.bytes.count).toOwned(),
        .None => trimmed
    };
    let bytes = base.bytes;
    "PaxHeaders/" + String(fromUtf8Lossy: bytes(0..<lengthAtMost(bytes.count, 80)))
}
