module brotli

// The Brotli decoder (RFC 7932).
//
// Input is buffered, and whole meta-blocks are decoded at once. A meta-block
// cut off by the end of the buffered input rolls back to its start and is
// retried once enough more input has arrived (half as much again), so
// small reads don't cause quadratic re-decoding. Output goes to `history`,
// which keeps the sliding window for back-references plus whatever hasn't
// been handed to the caller yet.

/// Insert-length codes: base and extra bits (RFC 7932 section 5).
let insertBase: Array[Int64] = [0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594]
let insertExtra: Array[Int64] = [0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24]
/// Copy-length codes.
let copyBase: Array[Int64] = [2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118]
let copyExtra: Array[Int64] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24]
/// Insert-and-copy cells: the first insert and copy code of each 64-symbol cell.
let cellInsert: Array[Int64] = [0, 0, 0, 0, 8, 8, 0, 16, 8, 16, 16]
let cellCopy: Array[Int64] = [0, 8, 0, 8, 0, 8, 16, 0, 16, 8, 16]
/// Block-count codes: base and extra bits (section 6).
let blockCountBase: Array[Int64] = [1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625]
let blockCountExtra: Array[Int64] = [2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24]
/// Bits of word index per word length in the static dictionary (section 8).
let dictionaryWordBits: Array[Int64] = [0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5]

// Decoder states.
let stateStreamHeader: Int64 = 0
let stateMetaBlock: Int64 = 1
let stateDone: Int64 = 2

/// Decompresses a Brotli stream (RFC 7932), as sent with
/// `Content-Encoding: br`.
///
/// A `Transform`: read a stream through it with
/// `reader.transformed(by: BrotliDecoder())`, or decode a whole buffer
/// with `Brotli.decompress`.
///
/// # Examples
///
/// ```
/// var reader = (try File.open("page.html.br")).buffered().transformed(by: BrotliDecoder());
/// let page = try reader.readText();
/// ```
public struct BrotliDecoder: Transform {
    type Failure = BrotliError

    var reader: BitReader
    var state: Int64
    /// Largest back-reference distance: `(1 << WBITS) - 16`.
    var windowSize: Int64
    /// Output: the window for back-references, then undelivered bytes.
    var history: Array[UInt8]
    /// Total bytes output before `history(0)`.
    var historyStart: Int64
    /// `history(delivered..)` hasn't been handed out yet.
    var delivered: Int64
    /// The last four distances, newest first.
    var distances: Array[Int64]
    /// Don't retry a cut-off meta-block until this much input is buffered.
    var retryAt: Int64
    var failure: Optional[BrotliError]

    /// @name New
    /// A decoder at the start of a stream.
    public init() {
        self.reader = BitReader();
        self.state = stateStreamHeader;
        self.windowSize = 0;
        self.history = [];
        self.historyStart = 0;
        self.delivered = 0;
        self.distances = [4, 11, 15, 16];
        self.retryAt = 0;
        self.failure = .None;
    }

    /// True once the last meta-block has been decoded.
    public var isFinished: Bool { self.state == stateDone }

    /// Takes all of `input`, decodes what it can, and hands out decoded
    /// bytes as `output` has room.
    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, BrotliError] {
        if let .Some(error) = self.failure { return .Err(error) }
        var consumed: Int64 = 0;
        if self.delivered == self.history.count and input.count > 0 {
            if self.state == stateDone {
                return self.fail(.TrailingData)
            }
            self.reader.bytes.append(contentsOf: input);
            consumed = input.count;
            try self.decodeAvailable(false);
        }
        .Ok(TransformProgress(consumed: consumed, produced: self.drain(output)))
    }

    /// Decodes the rest of the buffered input and hands out what's left.
    /// Fails with `UnexpectedEnd` if the stream stopped before its last
    /// meta-block.
    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, BrotliError] {
        if let .Some(error) = self.failure { return .Err(error) }
        if self.delivered == self.history.count {
            try self.decodeAvailable(true);
        }
        .Ok(TransformProgress(consumed: 0, produced: self.drain(output)))
    }

    /// Records `error` so every later call reports it too.
    internal mutating func fail[T](error: BrotliError) -> Result[T, BrotliError] {
        self.failure = .Some(error);
        .Err(error)
    }

    /// Copies undelivered output into `output`; returns how much.
    internal mutating func drain(mutating output: Slice[UInt8]) -> Int64 {
        var n = self.history.count - self.delivered;
        if n > output.count { n = output.count; }
        if n <= 0 { return 0 }
        output(0..<n).assign(from: self.history(self.delivered..<(self.delivered + n)));
        self.delivered = self.delivered + n;
        n
    }

    /// Decodes whole meta-blocks from the buffered input. Without `final`,
    /// a meta-block cut off by the end of the input waits for more; with
    /// it, that's `UnexpectedEnd`.
    internal mutating func decodeAvailable(final: Bool) -> Result[(), BrotliError] {
        loop {
            if self.state == stateDone {
                if final and self.reader.available >= 8 {
                    return self.fail(.TrailingData)
                }
                return .Ok(())
            }
            if not final and self.reader.bytes.count < self.retryAt {
                return .Ok(())
            }
            let startPosition = self.reader.position;
            let startHistory = self.history.count;
            let startDistances = self.distances.clone();
            match self.step() {
                .Ok(_) => {
                    self.reader.compact();
                    self.trimHistory();
                },
                .Err(.NeedInput) => {
                    self.reader.position = startPosition;
                    self.history.removeSubrange(startHistory..);
                    self.distances = startDistances;
                    if final {
                        return self.fail(.UnexpectedEnd)
                    }
                    let pending = self.reader.bytes.count - (startPosition >> 3);
                    let wait = if pending / 2 > 4096 { pending / 2 } else { 4096 };
                    self.retryAt = self.reader.bytes.count + wait;
                    return .Ok(())
                },
                .Err(error) => return self.fail(error)
            }
        }
    }

    /// Drops output that's been handed out and is older than the window.
    internal mutating func trimHistory() {
        var keepFrom = self.history.count - self.windowSize;
        if keepFrom > self.delivered { keepFrom = self.delivered; }
        if keepFrom < 1048576 { return }
        var kept = Array[UInt8](capacity: self.history.count - keepFrom + 65536);
        kept.append(contentsOf: self.history(keepFrom..));
        self.history = kept;
        self.historyStart = self.historyStart + keepFrom;
        self.delivered = self.delivered - keepFrom;
    }

    /// Total bytes output so far.
    internal var totalOutput: Int64 { self.historyStart + self.history.count }

    /// Reads the stream header, or one meta-block.
    internal mutating func step() -> Result[(), BrotliError] {
        if self.state == stateStreamHeader {
            let bits = try readWindowBits(self.reader);
            self.windowSize = (1 << bits) - 16;
            self.state = stateMetaBlock;
            return .Ok(())
        }
        let isLast = try self.reader.bit() == 1;
        if isLast {
            if try self.reader.bit() == 1 {
                return self.endStream()
            }
        }
        let nibbleCode = try self.reader.read(2);
        if nibbleCode == 3 {
            try self.skipMetadata();
            if isLast { return self.endStream() }
            return .Ok(())
        }
        let nibbles = nibbleCode + 4;
        let lengthMinusOne = try self.reader.read(nibbles * 4);
        if nibbles > 4 and (lengthMinusOne >> ((nibbles - 1) * 4)) == 0 {
            return .Err(.InvalidMetaBlockHeader)
        }
        let length = lengthMinusOne + 1;
        let uncompressed = if isLast { false } else { try self.reader.bit() == 1 };
        if uncompressed {
            try self.copyUncompressed(length);
        } else {
            try self.decodeCompressed(length);
        }
        if isLast { return self.endStream() }
        .Ok(())
    }

    /// The last meta-block is done: the rest of its byte must be zero.
    internal mutating func endStream() -> Result[(), BrotliError] {
        try self.reader.alignToByte();
        self.state = stateDone;
        .Ok(())
    }

    /// A metadata block: skipped (section 9.2).
    internal mutating func skipMetadata() -> Result[(), BrotliError] {
        if try self.reader.bit() != 0 { return .Err(.InvalidMetaBlockHeader) }
        let sizeBytes = try self.reader.read(2);
        var skip: Int64 = 0;
        if sizeBytes > 0 {
            let value = try self.reader.read(sizeBytes * 8);
            if sizeBytes > 1 and (value >> ((sizeBytes - 1) * 8)) == 0 {
                return .Err(.InvalidMetaBlockHeader)
            }
            skip = value + 1;
        }
        try self.reader.alignToByte();
        if self.reader.available < skip * 8 { return .Err(.NeedInput) }
        self.reader.position = self.reader.position + skip * 8;
        .Ok(())
    }

    /// An uncompressed meta-block: `length` raw bytes after byte alignment.
    internal mutating func copyUncompressed(length: Int64) -> Result[(), BrotliError] {
        try self.reader.alignToByte();
        if self.reader.available < length * 8 { return .Err(.NeedInput) }
        let start = self.reader.position >> 3;
        self.history.append(contentsOf: self.reader.bytes(start..<(start + length)));
        self.reader.position = self.reader.position + length * 8;
        .Ok(())
    }

    /// A compressed meta-block of `length` output bytes (section 9.2-9.3).
    internal mutating func decodeCompressed(length: Int64) -> Result[(), BrotliError] {
        var literalBlocks = try BlockSwitch.read(self.reader);
        var commandBlocks = try BlockSwitch.read(self.reader);
        var distanceBlocks = try BlockSwitch.read(self.reader);

        let postfixBits = try self.reader.read(2);
        let directCodes = try self.reader.read(4) << postfixBits;
        let postfixMask = (1 << postfixBits) - 1;

        var contextModes = Array[Int64](repeating: 0, count: literalBlocks.types);
        for i in 0..<literalBlocks.types {
            contextModes(i) = try self.reader.read(2);
        }
        let literalTrees = try readCount(self.reader);
        let literalMap = try readContextMap(self.reader, literalBlocks.types * 64, literalTrees);
        let distanceTrees = try readCount(self.reader);
        let distanceMap = try readContextMap(self.reader, distanceBlocks.types * 4, distanceTrees);

        var literalCodes = Array[PrefixCode]();
        for _ in 0..<literalTrees {
            literalCodes.append(try readPrefixCode(self.reader, 256));
        }
        var commandCodes = Array[PrefixCode]();
        for _ in 0..<commandBlocks.types {
            commandCodes.append(try readPrefixCode(self.reader, 704));
        }
        let distanceAlphabet = 16 + directCodes + (48 << postfixBits);
        var distanceCodes = Array[PrefixCode]();
        for _ in 0..<distanceTrees {
            distanceCodes.append(try readPrefixCode(self.reader, distanceAlphabet));
        }

        let end = self.history.count + length;
        while self.history.count < end {
            try commandBlocks.advance(self.reader);
            let command = try commandCodes(commandBlocks.current).decode(self.reader);
            let cell = command >> 6;
            let insertCode = cellInsert(cell) + ((command >> 3) & 7);
            let copyCode = cellCopy(cell) + (command & 7);
            let insertLength = insertBase(insertCode) + try self.reader.read(insertExtra(insertCode));
            let copyLength = copyBase(copyCode) + try self.reader.read(copyExtra(copyCode));

            // An insert past the end of the meta-block stops at the end, as
            // the reference decoder does.
            for _ in 0..<insertLength {
                if self.history.count >= end { break }
                try literalBlocks.advance(self.reader);
                let mode = contextModes(literalBlocks.current);
                let count = self.history.count;
                let p1 = if count > 0 { Int64(from: unsafe self.history(unchecked: count - 1)) } else { 0 };
                let p2 = if count > 1 { Int64(from: unsafe self.history(unchecked: count - 2)) } else { 0 };
                let context = Int64(from: contextLookup(mode * 512 + p1) | contextLookup(mode * 512 + 256 + p2));
                let tree = literalMap(literalBlocks.current * 64 + context);
                let literal = try literalCodes(tree).decode(self.reader);
                self.history.append(UInt8(truncating: literal));
            }
            if self.history.count >= end {
                break
            }

            // Distance: implicit "last distance" for the first two cells.
            var distanceCode: Int64 = 0;
            if cell >= 2 {
                try distanceBlocks.advance(self.reader);
                let context = if copyLength > 4 { 3 } else { copyLength - 2 };
                let tree = distanceMap(distanceBlocks.current * 4 + context);
                distanceCode = try distanceCodes(tree).decode(self.reader);
            }
            let distance = try self.resolveDistance(distanceCode, directCodes, postfixBits, postfixMask);

            let total = self.totalOutput;
            let maxDistance = if total < self.windowSize { total } else { self.windowSize };
            if distance > maxDistance {
                try self.copyDictionaryWord(distance - maxDistance - 1, copyLength);
            } else {
                if self.history.count + copyLength > end {
                    return .Err(.MetaBlockOverflow)
                }
                if distanceCode != 0 {
                    self.distances = [distance, self.distances(0), self.distances(1), self.distances(2)];
                }
                var from = self.history.count - distance;
                for _ in 0..<copyLength {
                    self.history.append(unsafe self.history(unchecked: from));
                    from = from + 1;
                }
            }
            if self.history.count > end {
                return .Err(.MetaBlockOverflow)
            }
        }
        .Ok(())
    }

    /// The distance a distance code stands for (section 4).
    internal mutating func resolveDistance(code: Int64, directCodes: Int64, postfixBits: Int64, postfixMask: Int64) -> Result[Int64, BrotliError] {
        if code < 16 {
            let last = self.distances(0);
            let second = self.distances(1);
            let distance = match code {
                0 => last, 1 => second, 2 => self.distances(2), 3 => self.distances(3),
                4 => last - 1, 5 => last + 1, 6 => last - 2, 7 => last + 2, 8 => last - 3, 9 => last + 3,
                10 => second - 1, 11 => second + 1, 12 => second - 2, 13 => second + 2, 14 => second - 3,
                _ => second + 3
            };
            if distance <= 0 { return .Err(.InvalidDistance) }
            return .Ok(distance)
        }
        if code < 16 + directCodes {
            return .Ok(code - 15)
        }
        let rest = code - directCodes - 16;
        let extraBits = 1 + (rest >> (postfixBits + 1));
        let extra = try self.reader.read(extraBits);
        let high = rest >> postfixBits;
        let low = rest & postfixMask;
        let offset = ((2 + (high & 1)) << extraBits) - 4;
        .Ok(((offset + extra) << postfixBits) + low + directCodes + 1)
    }

    /// Appends static dictionary word `wordId` of `length` bytes, through
    /// its transform (section 8).
    internal mutating func copyDictionaryWord(wordId: Int64, length: Int64) -> Result[(), BrotliError] {
        if length < 4 or length > 24 { return .Err(.InvalidDictionaryReference) }
        let bits = dictionaryWordBits(length);
        let index = wordId & ((1 << bits) - 1);
        let transformId = wordId >> bits;
        if transformId >= 121 { return .Err(.InvalidDictionaryReference) }
        var offset: Int64 = 0;
        for len in 4..<length {
            offset = offset + len * (1 << dictionaryWordBits(len));
        }
        var word = Array[UInt8](capacity: length);
        for i in 0..<length {
            word.append(dictionaryByte(offset + index * length + i));
        }
        appendTransformed(self.history, word, transformId);
        .Ok(())
    }
}

/// Reads WBITS from the stream header (section 9.1).
func readWindowBits(mutating reader: BitReader) -> Result[Int64, BrotliError] {
    if try reader.bit() == 0 { return .Ok(16) }
    let n = try reader.read(3);
    if n != 0 { return .Ok(17 + n) }
    let m = try reader.read(3);
    if m == 1 { return .Err(.InvalidWindowSize) }   // large-window Brotli, not RFC 7932
    if m != 0 { return .Ok(8 + m) }
    .Ok(17)
}

/// A count from 1 to 256 (NBLTYPES, NTREES; section 9.2).
func readCount(mutating reader: BitReader) -> Result[Int64, BrotliError] {
    if try reader.bit() == 0 { return .Ok(1) }
    let n = try reader.read(3);
    if n == 0 { return .Ok(2) }
    .Ok((1 << n) + try reader.read(n) + 1)
}

/// Reads a block count with `code` (section 6).
func readBlockCount(mutating reader: BitReader, code: &PrefixCode) -> Result[Int64, BrotliError] {
    let symbol = try code.decode(reader);
    .Ok(blockCountBase(symbol) + try reader.read(blockCountExtra(symbol)))
}

/// A context map of `size` entries over `trees` trees (section 7.3).
func readContextMap(mutating reader: BitReader, size: Int64, trees: Int64) -> Result[Array[Int64], BrotliError] {
    var map = Array[Int64](repeating: 0, count: size);
    if trees < 2 { return .Ok(map) }
    let runLengthMax = if try reader.bit() == 1 { try reader.read(4) + 1 } else { 0 };
    let code = try readPrefixCode(reader, trees + runLengthMax);
    var i: Int64 = 0;
    while i < size {
        let symbol = try code.decode(reader);
        if symbol == 0 {
            i = i + 1;
        } else if symbol <= runLengthMax {
            let run = (1 << symbol) + try reader.read(symbol);
            if i + run > size { return .Err(.InvalidContextMap) }
            i = i + run;
        } else {
            map(i) = symbol - runLengthMax;
            i = i + 1;
        }
    }
    if try reader.bit() == 1 {
        inverseMoveToFront(map);
    }
    for tree in map {
        if tree >= trees { return .Err(.InvalidContextMap) }
    }
    .Ok(map)
}

/// Undoes the move-to-front transform on a context map (section 7.3).
func inverseMoveToFront(mutating values: Array[Int64]) {
    var order = Array[Int64]();
    for i in 0..<256 { order.append(i); }
    for i in 0..<values.count {
        let index = values(i);
        let value = order(index);
        values(i) = value;
        var j = index;
        while j > 0 {
            order(j) = order(j - 1);
            j = j - 1;
        }
        order(0) = value;
    }
}

/// One category's block types and counts (section 6).
struct BlockSwitch {
    var types: Int64
    var typeCode: Optional[PrefixCode]
    var countCode: Optional[PrefixCode]
    var current: Int64
    var previous: Int64
    var remaining: Int64

    /// Reads NBLTYPES and, when there are several, the codes and the first
    /// block count.
    static func read(mutating reader: BitReader) -> Result[BlockSwitch, BrotliError] {
        let types = try readCount(reader);
        if types < 2 {
            return .Ok(BlockSwitch(types: 1, typeCode: .None, countCode: .None, current: 0, previous: 1, remaining: 1 << 40))
        }
        let typeCode = try readPrefixCode(reader, types + 2);
        let countCode = try readPrefixCode(reader, 26);
        let first = try readBlockCount(reader, countCode);
        .Ok(BlockSwitch(types: types, typeCode: .Some(typeCode), countCode: .Some(countCode), current: 0, previous: 1, remaining: first))
    }

    /// Counts one symbol, switching block type first when the block is used up.
    mutating func advance(mutating reader: BitReader) -> Result[(), BrotliError] {
        if self.remaining == 0 {
            guard let .Some(typeCode) = self.typeCode else { return .Err(.InvalidBlockSwitch) }
            guard let .Some(countCode) = self.countCode else { return .Err(.InvalidBlockSwitch) }
            let code = try typeCode.decode(reader);
            let next = match code {
                0 => self.previous,
                1 => (self.current + 1) % self.types,
                _ => code - 2
            };
            if next >= self.types { return .Err(.InvalidBlockSwitch) }
            self.previous = self.current;
            self.current = next;
            self.remaining = try readBlockCount(reader, countCode);
        }
        self.remaining = self.remaining - 1;
        .Ok(())
    }
}
