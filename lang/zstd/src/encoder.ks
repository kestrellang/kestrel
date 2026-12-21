module zstd

import zstd.ffi.(ZSTD_createCCtx, ZSTD_freeCCtx, ZSTD_CCtx_setParameter, ZSTD_compressStream2, cCompressionLevel, cChecksumFlag, endContinue, endFrame)

/// Compresses into one Zstandard frame with libzstd's streaming API. The
/// frame carries a content checksum.
///
/// A `Transform`: write through it with
/// `TransformWriter(file, transform: ZstdEncoder())`, or compress a whole
/// buffer with `Zstd.compress`.
///
/// # Examples
///
/// ```
/// var writer = TransformWriter(try File.create("log.zst"), transform: ZstdEncoder(level: 19));
/// try writer.writeAll(from: data);
/// let file = try writer.finish();
/// ```
public struct ZstdEncoder: Transform, not Copyable {
    type Failure = ZstdError

    var context: RawPointer
    var finished: Bool
    var failure: Optional[ZstdError]

    /// @name Level
    /// An encoder at `level`: 1 (fastest) to 22 (smallest), negative for
    /// faster still. 3 is libzstd's default.
    public init(level level: Int64 = 3) {
        self.context = unsafe ZSTD_createCCtx();
        self.finished = false;
        self.failure = .None;
        if self.context.isNull {
            self.failure = .Some(.OutOfMemory);
            return
        }
        if let .Err(error) = checked(unsafe ZSTD_CCtx_setParameter(self.context, cCompressionLevel, Int32(truncating: level))) {
            self.failure = .Some(error);
            return
        }
        if let .Err(error) = checked(unsafe ZSTD_CCtx_setParameter(self.context, cChecksumFlag, 1)) {
            self.failure = .Some(error);
        }
    }

    /// True once the frame has been ended by `finish`.
    public var isFinished: Bool { self.finished }

    public mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, ZstdError] {
        if let .Some(error) = self.failure { return .Err(error) }
        if input.count == 0 or output.count == 0 {
            return .Ok(TransformProgress(consumed: 0, produced: 0))
        }
        var buffers = Buffers(input, output);
        match checked(unsafe ZSTD_compressStream2(self.context, buffers.output, buffers.input, endContinue)) {
            .Ok(_) => .Ok(buffers.progress),
            .Err(error) => self.fail(error)
        }
    }

    /// Ends the frame, writing what's buffered and the checksum.
    public mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, ZstdError] {
        if let .Some(error) = self.failure { return .Err(error) }
        if self.finished or output.count == 0 {
            return .Ok(TransformProgress(consumed: 0, produced: 0))
        }
        let empty = Array[UInt8]();
        var buffers = Buffers(empty.asSlice(), output);
        match checked(unsafe ZSTD_compressStream2(self.context, buffers.output, buffers.input, endFrame)) {
            .Ok(remaining) => {
                // 0: the frame is complete and fully written.
                if remaining == 0 { self.finished = true; }
                .Ok(buffers.progress)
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
            let _ = unsafe ZSTD_freeCCtx(self.context);
        }
    }
}
