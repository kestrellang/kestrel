module deflate

// Transform conformances, so every codec plugs into std.streams:
// `file.buffered().transformed(by: GzipDecoder())`.
//
// The codecs work array to array: each `write` returns a fresh array of
// output. `transform` feeds the codec at most `transformChunk` input bytes
// at a time, parks the output in the codec's `outbox`, and hands it out as
// the caller's buffer has room. Decoding straight into the caller's buffer
// would save that copy, but needs the inflater rewritten around it.

/// Most input bytes one `transform` step feeds the codec. Bounds how much
/// output one step can park in the outbox.
let transformChunk: Int64 = 16384

/// Output a codec made but `transform` or `finish(into:)` hasn't handed out.
struct Outbox {
    var bytes: Array[UInt8];
    var position: Int64;

    init() {
        self.bytes = [];
        self.position = 0;
    }

    var isEmpty: Bool { self.position >= self.bytes.count }

    /// Parks `bytes` to hand out next. Only call when empty.
    mutating func fill(consuming bytes: Array[UInt8]) {
        self.bytes = bytes;
        self.position = 0;
    }

    /// Moves as much as fits into the front of `output`; returns how much.
    mutating func drain(mutating into output: Slice[UInt8]) -> Int64 {
        var n = self.bytes.count - self.position;
        if n > output.count { n = output.count; }
        if n <= 0 { return 0; }
        output(0..<n).assign(from: self.bytes(self.position..<(self.position + n)));
        self.position = self.position + n;
        n
    }
}

/// How many bytes of a `count`-byte input one step takes.
func chunkLength(count: Int64) -> Int64 {
    if count < transformChunk { count } else { transformChunk }
}

func progress(consumed: Int64, produced: Int64) -> TransformProgress {
    TransformProgress(consumed: consumed, produced: produced)
}

// ============================================================================
// DECODERS
// ============================================================================
// A decoder parks the next chunk's output only once the outbox is empty, so
// output always leaves in order. `finish` fails if the stream stopped early.

extend Inflater: Transform {
    type Failure = DeflateError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(try self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        let produced = self.outbox.drain(into: output);
        if produced == 0 { try self.finish(); }
        .Ok(progress(0, produced))
    }
}

extend ZlibDecoder: Transform {
    type Failure = DeflateError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(try self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        let produced = self.outbox.drain(into: output);
        if produced == 0 { try self.finish(); }
        .Ok(progress(0, produced))
    }
}

extend GzipDecoder: Transform {
    type Failure = DeflateError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(try self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        let produced = self.outbox.drain(into: output);
        if produced == 0 { try self.finish(); }
        .Ok(progress(0, produced))
    }
}

// ============================================================================
// ENCODERS
// ============================================================================
// Encoding can't fail; `Failure` is `DeflateError` only because a transform
// must name one. `finish(into:)` compresses what's held back and writes the
// trailer once, then hands it out over as many calls as it takes.

extend Deflater: Transform {
    type Failure = DeflateError

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        if self.outbox.isEmpty and not self.isFinished { self.outbox.fill(self.finish()); }
        .Ok(progress(0, self.outbox.drain(into: output)))
    }
}

extend ZlibEncoder: Transform {
    type Failure = DeflateError

    /// True once `finish` has written the trailer.
    public var isFinished: Bool { self.deflater.isFinished }

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        if self.outbox.isEmpty and not self.isFinished { self.outbox.fill(self.finish()); }
        .Ok(progress(0, self.outbox.drain(into: output)))
    }
}

extend GzipEncoder: Transform {
    type Failure = DeflateError

    /// True once `finish` has written the trailer.
    public var isFinished: Bool { self.deflater.isFinished }

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        var consumed: Int64 = 0;
        if self.outbox.isEmpty and input.count > 0 {
            consumed = chunkLength(input.count);
            self.outbox.fill(self.write(input(0..<consumed)));
        }
        .Ok(progress(consumed, self.outbox.drain(into: output)))
    }

    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, DeflateError] {
        if self.outbox.isEmpty and not self.isFinished { self.outbox.fill(self.finish()); }
        .Ok(progress(0, self.outbox.drain(into: output)))
    }
}
