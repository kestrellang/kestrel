module zstd

import zstd.ffi.(ZSTD_createDCtx, ZSTD_freeDCtx, ZSTD_DCtx_setParameter, ZSTD_decompressStream, dWindowLogMax)

/// Decompresses Zstandard frames (RFC 8878) with libzstd's streaming API.
/// Concatenated frames decode as one stream.
///
/// A `Transform`: read a stream through it with
/// `reader.transformed(by: ZstdDecoder())`, or decode a whole buffer with
/// `Zstd.decompress`.
///
/// # Examples
///
/// ```
/// var reader = (try File.open("data.zst")).buffered().transformed(by: ZstdDecoder());
/// let text = try reader.readText();
/// ```
public struct ZstdDecoder: Transform, not Copyable {
    type Failure = ZstdError

    var context: RawPointer
    /// The last call ended a frame and flushed all its output.
    var frameEnded: Bool
    var failure: Optional[ZstdError]

    /// @name New
    /// A decoder that accepts libzstd's default largest window (128 MiB).
    public init() {
        self.context = unsafe ZSTD_createDCtx();
        self.frameEnded = false;
        self.failure = if self.context.isNull { .Some(.OutOfMemory) } else { .None };
    }

    /// @name Window Limit
    /// A decoder that refuses frames whose window is over `1 << log` bytes.
    /// RFC 9659 caps `Content-Encoding: zstd` at 8 MiB (`log` 23).
    public init(maxWindowLog log: Int64) {
        self.init();
        if self.failure.isSome { return }
        if let .Err(error) = checked(unsafe ZSTD_DCtx_setParameter(self.context, dWindowLogMax, Int32(truncating: log))) {
            self.failure = .Some(error);
        }
    }

    /// True when the input so far ends on a frame boundary.
    public var isFinished: Bool { self.frameEnded }

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, ZstdError] {
        self.step(input, output)
    }

    /// Flushes output libzstd still holds. Fails with `UnexpectedEnd` if the
    /// input stopped inside a frame.
    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, ZstdError] {
        if self.frameEnded { return .Ok(TransformProgress(consumed: 0, produced: 0)) }
        let empty = Array[UInt8]();
        let progress = try self.step(empty.asSlice(), output);
        if progress.produced == 0 and not self.frameEnded {
            return self.fail(.UnexpectedEnd)
        }
        .Ok(progress)
    }

    internal mutating func step(input: &Slice[UInt8], mutating output: Slice[UInt8]) -> Result[TransformProgress, ZstdError] {
        if let .Some(error) = self.failure { return .Err(error) }
        if input.count == 0 and output.count == 0 {
            return .Ok(TransformProgress(consumed: 0, produced: 0))
        }
        var buffers = Buffers(input, output);
        let code = unsafe ZSTD_decompressStream(self.context, buffers.output, buffers.input);
        match checked(code) {
            .Ok(hint) => {
                let progress = buffers.progress;
                // 0 means a frame just ended and everything is flushed;
                // otherwise more of the frame, or of a new one, is under way.
                if hint == 0 {
                    self.frameEnded = true;
                } else if progress.consumed > 0 or progress.produced > 0 {
                    self.frameEnded = false;
                }
                .Ok(progress)
            },
            .Err(error) => self.fail(error)
        }
    }

    internal mutating func fail[T](error: ZstdError) -> Result[T, ZstdError] {
        self.failure = .Some(error);
        .Err(error)
    }

    deinit {
        if not self.context.isNull {
            let _ = unsafe ZSTD_freeDCtx(self.context);
        }
    }
}
