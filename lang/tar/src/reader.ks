module tar

/// Reads a tar archive from any stream, one entry at a time.
///
/// `next()` returns the next entry's header. The reader itself is then a
/// `Readable` over that entry's data, ending where the data ends; whatever
/// isn't read is skipped by the following `next()`. GNU long names (`L`,
/// `K`) and PAX extended headers (`x`) are folded into the header they
/// describe; PAX global headers (`g`) are skipped.
///
/// # Examples
///
/// ```
/// var archive = TarReader((try File.open("logs.tar")).buffered());
/// while let some header = try archive.next() {
///     if header.path.ends(with: ".log") {
///         println(try archive.readText());
///     }
/// }
/// ```
public struct TarReader[R]: Readable, not Copyable where R: Readable, R: not Copyable, R: not Static {
    var inner: R
    /// Data bytes of the current entry not yet read.
    var remaining: Int64
    /// Padding after the current entry's data, up to the next block.
    var padding: Int64
    var done: Bool

    /// @name From Reader
    /// Reads the archive in `inner`.
    public init(consuming inner: R) {
        self.inner = inner;
        self.remaining = 0;
        self.padding = 0;
        self.done = false;
    }

    /// The next entry's header, or `None` at the end of the archive.
    ///
    /// # Errors
    ///
    /// `InvalidData` for a header that fails its checksum or a malformed
    /// PAX record, `UnexpectedEnd` when the stream stops inside an entry.
    /// The cause is a `TarError`.
    public mutating func next() -> Result[Optional[TarHeader], IoError] {
        if self.done {
            return .Ok(.None)
        }
        try self.skipRest();
        var longPath: Optional[String] = .None;
        var longLink: Optional[String] = .None;
        var pax = Array[(String, String)]();
        var block = Array[UInt8](repeating: 0, count: blockSize);
        loop {
            // A stream that ends cleanly between entries is accepted as the
            // end, as GNU tar does, though a proper archive has two zero blocks.
            let gotBlock = try self.readBlock(block);
            if not gotBlock {
                self.done = true;
                return .Ok(.None)
            }
            if isZeroBlock(block.asSlice()) {
                self.done = true;
                return .Ok(.None)
            }
            var (header, flag) = try parseHeader(block.asSlice());
            self.startEntry(header.size);
            if flag == 76 {
                longPath = .Some(try self.readMetaText());
                continue
            }
            if flag == 75 {
                longLink = .Some(try self.readMetaText());
                continue
            }
            if flag == 120 {
                let data = try self.readMeta();
                pax.append(contentsOf: try parsePax(data.asSlice()));
                continue
            }
            if flag == 103 {
                try self.skipRest();
                continue
            }
            if let .Some(p) = longPath { header.path = p; }
            if let .Some(l) = longLink { header.linkTarget = l; }
            try applyPax(pax, header);
            // A PAX size overrides the header's, so the data length follows it.
            self.startEntry(header.size);
            // Directories, symbolic links and devices carry no data, whatever
            // their size field says. Hard links may (PAX allows it), so
            // their size is trusted like a file's.
            if carriesNoData(header.kind) {
                self.remaining = 0;
                self.padding = 0;
                header.size = 0;
            }
            return .Ok(.Some(header))
        }
    }

    /// Reads the current entry's data, up to its end.
    public mutating func read(mutating into buf: Slice[UInt8]) -> Result[Int64, IoError] {
        if self.remaining == 0 or buf.count == 0 {
            return .Ok(0)
        }
        let want = if buf.count < self.remaining { buf.count } else { self.remaining };
        let n = try self.inner.read(into: buf(0..<want));
        if n == 0 {
            return .Err(tarError(.UnexpectedEnd, .Truncated))
        }
        self.remaining = self.remaining - n;
        .Ok(n)
    }

    /// The current entry's data, all of it.
    public mutating func readData() -> Result[Array[UInt8], IoError] {
        var data = Array[UInt8](capacity: self.remaining);
        try self.readAll(into: data);
        .Ok(data)
    }

    /// The inner stream, positioned after what was read.
    public consuming func intoInner() -> R {
        self.inner
    }

    /// Sets up the data and padding counts for an entry of `size` bytes.
    internal mutating func startEntry(size: Int64) {
        self.remaining = size;
        self.padding = (blockSize - size % blockSize) % blockSize;
    }

    /// Fills `block`; `false` at a clean end of stream before any byte.
    internal mutating func readBlock(mutating block: Array[UInt8]) -> Result[Bool, IoError] {
        var filled: Int64 = 0;
        while filled < blockSize {
            let n = try self.inner.read(into: block(filled..));
            if n == 0 {
                if filled == 0 { return .Ok(false) }
                return .Err(tarError(.UnexpectedEnd, .Truncated))
            }
            filled = filled + n;
        }
        .Ok(true)
    }

    /// Skips the rest of the current entry's data and its padding.
    internal mutating func skipRest() -> Result[(), IoError] {
        var scratch = Array[UInt8](repeating: 0, count: 4096);
        var left = self.remaining + self.padding;
        while left > 0 {
            let want = if left < scratch.count { left } else { scratch.count };
            let n = try self.inner.read(into: scratch(0..<want));
            if n == 0 {
                return .Err(tarError(.UnexpectedEnd, .Truncated))
            }
            left = left - n;
        }
        self.remaining = 0;
        self.padding = 0;
        .Ok(())
    }

    /// The data of a GNU long-name or PAX record, then skips its padding.
    internal mutating func readMeta() -> Result[Array[UInt8], IoError] {
        // Long names and PAX records are small; a huge one is an attack.
        if self.remaining > 1048576 {
            return .Err(invalid(.InvalidPax("extended header over 1 MiB")))
        }
        let data = try self.readData();
        try self.skipRest();
        .Ok(data)
    }

    /// A GNU long name: the record's data up to its NUL.
    internal mutating func readMetaText() -> Result[String, IoError] {
        let data = try self.readMeta();
        .Ok(readText(data.asSlice(), 0, data.count))
    }
}

/// Kinds whose size field never counts data.
func carriesNoData(kind: EntryKind) -> Bool {
    match kind {
        .Directory => true, .SymbolicLink => true, .CharacterDevice => true,
        .BlockDevice => true, .Fifo => true,
        _ => false
    }
}
