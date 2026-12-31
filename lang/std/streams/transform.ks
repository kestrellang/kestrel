// The Transform protocol and its stream adapters, TransformReader and
// TransformWriter.
//
// A transform turns one byte stream into another a chunk at a time:
// compression, decompression, base64, charset transcoding. It knows nothing
// about I/O. The adapters know nothing about any transform: they move bytes
// between a stream and a transform through a fixed staging buffer, so no
// call allocates.

module std.streams

import std.numeric.(Int64, UInt8)
import std.result.(Result, Optional)
import std.collections.(Array, Slice)
import std.core.(Bool, Error)

/// Size of the adapters' staging buffers.
let transformBufferSize: Int64 = 32768

// ============================================================================
// PROGRESS
// ============================================================================

/// How far one `Transform` step got: input bytes used, output bytes written.
public struct TransformProgress {
    /// Bytes taken from the input. The caller passes the rest again next time.
    public let consumed: Int64
    /// Bytes written to the front of the output.
    public let produced: Int64
}

// ============================================================================
// TRANSFORM
// ============================================================================

/// Turns a byte stream into another byte stream, a chunk at a time.
///
/// Each `transform` call takes what input it can and writes what output fits,
/// and reports both counts. A call must make progress whenever the output has
/// room and the input isn't empty: consume some input, produce some output,
/// or both. Input it consumes but can't act on yet, such as half a header,
/// is held inside the transform.
///
/// When the input is done, call `finish` until it reports `produced == 0`,
/// to flush held state and write any trailer.
///
/// Use one through the adapters: `reader.transformed(by:)` and
/// `writer.transformed(by:)`. Decoders and encoders are separate transforms,
/// such as `GzipDecoder` and `GzipEncoder`.
///
/// # Examples
///
/// ```
/// var reader = (try File.open("notes.txt.gz")).buffered().transformed(by: GzipDecoder());
/// let text = try reader.readText();
/// ```
public protocol Transform {
    /// What a failed step reports. It becomes the `cause()` of the `IoError`
    /// the adapters return.
    type Failure: Error

    /// Transforms as much of `input` as fits in `output`.
    mutating func transform(input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, Failure]

    /// No more input is coming: flush held state and write any trailer.
    /// Call until it reports `produced == 0`. A decoder whose input stopped
    /// before its natural end fails here.
    mutating func finish(mutating into output: Slice[UInt8]) -> Result[TransformProgress, Failure]

    /// True once the transform has seen its natural end, such as a gzip
    /// trailer. Transforms with no end marker (base64, transcoding) are
    /// always `false`.
    var isFinished: Bool { get }
}

extend Transform {
    /// Transforms all of `input` at once and returns the output, without
    /// calling `finish`. For one-shot and push-style use; streams go through
    /// `transformed(by:)` instead.
    public mutating func transformAll(input: &Slice[UInt8]) -> Result[Array[UInt8], Failure] {
        var result = Array[UInt8]();
        var scratch = Array[UInt8](repeating: 0, count: transformBufferSize);
        var used: Int64 = 0;
        loop {
            let step = try self.transform(input(used..), into: scratch.asMutableSlice());
            used = used + step.consumed;
            result.append(contentsOf: scratch(0..<step.produced));
            if step.produced < scratch.count and used >= input.count {
                break
            }
        }
        .Ok(result)
    }

    /// Calls `finish` until it's done and returns the remaining output.
    public mutating func finishAll() -> Result[Array[UInt8], Failure] {
        var result = Array[UInt8]();
        var scratch = Array[UInt8](repeating: 0, count: transformBufferSize);
        loop {
            let step = try self.finish(into: scratch.asMutableSlice());
            if step.produced == 0 {
                break
            }
            result.append(contentsOf: scratch(0..<step.produced));
        }
        .Ok(result)
    }
}

/// The `IoError` for a failed transform step: `kind`, caused by `failure`.
internal func transformError[F](kind kind: IoErrorKind, failure failure: F) -> IoError where F: Error {
    IoError(kind: kind).caused(by: failure)
}

// ============================================================================
// READER
// ============================================================================

/// Reads another reader through a `Transform`, such as a decompressor.
/// Built by `reader.transformed(by:)`.
///
/// It reads the inner stream in 32 KiB chunks and transforms straight into
/// the caller's buffer. A failed step is an `IoError` of kind `InvalidData`
/// whose `cause()` is the transform's error. If the inner stream ends before
/// the transform can finish, such as a truncated gzip file, the kind is
/// `UnexpectedEnd`.
///
/// # Examples
///
/// ```
/// let file = try File.open("notes.txt.gz");
/// var reader = file.buffered().transformed(by: GzipDecoder());
/// let notes = try reader.readText();
/// ```
public struct TransformReader[T, R]: Readable, not Copyable
    where T: Transform, T: not Copyable, T: not Static, R: Readable, R: not Copyable, R: not Static {
    var transformer: T
    var inner: R
    /// Unread input is `input(start..<end)`.
    var input: Array[UInt8]
    var start: Int64
    var end: Int64
    /// The inner reader has reported end of stream.
    var innerDone: Bool
    /// `finish` has reported it's done; every later read is end of stream.
    var done: Bool

    /// @name From Reader
    /// Reads `inner` through `transform`. Prefer `inner.transformed(by:)`.
    public init(consuming inner: R, consuming transform transform: T) {
        self.transformer = transform;
        self.inner = inner;
        self.input = Array[UInt8](repeating: 0, count: transformBufferSize);
        self.start = 0;
        self.end = 0;
        self.innerDone = false;
        self.done = false;
    }

    /// Transforms input into `buf`, reading more from the inner stream when
    /// the staged input runs out. `0` once the transform has finished.
    public mutating func read(mutating into buf: Slice[UInt8]) -> Result[Int64, IoError] {
        if buf.count == 0 or self.done {
            return .Ok(0)
        }
        loop {
            if self.start == self.end and not self.innerDone {
                let n = try self.inner.read(into: self.input.asMutableSlice());
                self.start = 0;
                self.end = n;
                self.innerDone = n == 0;
            }
            if self.start == self.end {
                return self.finishInto(buf)
            }
            let step = match self.transformer.transform(self.input(self.start..<self.end), into: buf) {
                .Ok(step) => step,
                .Err(failure) => return .Err(transformError(kind: .InvalidData, failure: failure))
            };
            self.start = self.start + step.consumed;
            if step.produced > 0 {
                return .Ok(step.produced)
            }
        }
    }

    /// The inner stream is done: runs `finish` into `buf`.
    internal mutating func finishInto(mutating buf: Slice[UInt8]) -> Result[Int64, IoError] {
        let wasFinished = self.transformer.isFinished;
        let step = match self.transformer.finish(into: buf) {
            .Ok(step) => step,
            .Err(failure) => {
                let kind = if wasFinished { IoErrorKind.InvalidData } else { IoErrorKind.UnexpectedEnd };
                return .Err(transformError(kind: kind, failure: failure))
            }
        };
        self.done = step.produced == 0;
        .Ok(step.produced)
    }

    /// The inner reader. Input read ahead and not yet transformed is lost.
    public consuming func intoInner() -> R {
        self.inner
    }
}

// ============================================================================
// WRITER
// ============================================================================

/// Writes through a `Transform`, such as a compressor, to another writer.
/// Built by `writer.transformed(by:)`.
///
/// The output isn't complete until `finish()` runs the transform's `finish`
/// and writes its trailer. Dropping the writer does that too, but an error
/// is lost then: call `finish()` to see it. `flush()` flushes the inner
/// writer only; bytes the transform holds back stay held until more input
/// or `finish()`.
///
/// # Examples
///
/// ```
/// var out = TransformWriter(try File.create("app.log.gz"), transform: GzipEncoder(level: .best));
/// try out.write(line: "started");
/// let file = try out.finish();
/// ```
public struct TransformWriter[T, W]: Writable, not Copyable
    where T: Transform, T: not Copyable, T: not Static, W: Writable, W: not Copyable, W: not Static {
    var transformer: T
    var inner: Optional[W]
    var output: Array[UInt8]
    var finished: Bool

    /// @name From Writer
    /// Writes through `transform` to `inner`. Prefer `inner.transformed(by:)`.
    public init(consuming inner: W, consuming transform transform: T) {
        self.transformer = transform;
        self.inner = .Some(inner);
        self.output = Array[UInt8](repeating: 0, count: transformBufferSize);
        self.finished = false;
    }

    /// Transforms all of `buf` and writes the output to the inner writer.
    public mutating func write(from buf: Slice[UInt8]) -> Result[Int64, IoError] {
        if self.finished {
            return .Err(IoError(kind: .BrokenPipe))
        }
        var consumed: Int64 = 0;
        while consumed < buf.count {
            let step = match self.transformer.transform(buf(consumed..), into: self.output.asMutableSlice()) {
                .Ok(step) => step,
                .Err(failure) => return .Err(transformError(kind: .InvalidData, failure: failure))
            };
            consumed = consumed + step.consumed;
            try self.writeOutput(step.produced);
            if step.consumed == 0 and step.produced == 0 {
                break
            }
        }
        .Ok(consumed)
    }

    /// Flushes the inner writer. Output the transform holds back isn't
    /// forced out; only `finish()` does that.
    public mutating func flush() -> Result[(), IoError] {
        match self.inner.chainMutate() {
            .Some(w) => w.flush(),
            .None => .Ok(())
        }
    }

    /// Runs the transform's `finish`, writes the rest of the output, flushes,
    /// and returns the inner writer.
    public consuming func finish() -> Result[W, IoError] {
        try self.finishOutput();
        try self.flush();
        match self.inner.take() {
            .Some(w) => .Ok(w),
            .None => .Err(IoError(kind: .BrokenPipe))
        }
    }

    /// Writes the first `count` bytes of the staging buffer.
    internal mutating func writeOutput(count: Int64) -> Result[(), IoError] {
        if count == 0 {
            return .Ok(())
        }
        match self.inner.chainMutate() {
            .Some(w) => w.writeAll(from: self.output(0..<count)),
            .None => .Err(IoError(kind: .BrokenPipe))
        }
    }

    /// Calls the transform's `finish` until it's done, writing its output.
    internal mutating func finishOutput() -> Result[(), IoError] {
        if self.finished {
            return .Ok(())
        }
        self.finished = true;
        loop {
            let step = match self.transformer.finish(into: self.output.asMutableSlice()) {
                .Ok(step) => step,
                .Err(failure) => return .Err(transformError(kind: .InvalidData, failure: failure))
            };
            if step.produced == 0 {
                break
            }
            try self.writeOutput(step.produced);
        }
        .Ok(())
    }

    /// A best-effort finish; errors are lost. Call `finish()` to see them.
    deinit {
        if self.inner.isSome {
            let _ = self.finishOutput();
            let _ = self.flush();
        }
    }
}

// ============================================================================
// ENTRY POINTS
// ============================================================================

extend Readable {
    /// A reader that passes this one's bytes through `transform`.
    ///
    /// # Examples
    ///
    /// ```
    /// var body = socket.buffered().transformed(by: GzipDecoder());
    /// let page = try body.readText();
    /// ```
    public consuming func transformed[T](consuming by transform: T) -> TransformReader[T, Self] where T: Transform, T: not Copyable, T: not Static {
        TransformReader(self, transform: transform)
    }
}

extend Writable {
    /// A writer that passes what's written through `transform` into this
    /// one. Call `finish()` on it to end the output.
    ///
    /// For a type that is both `Readable` and `Writable`, such as `File`,
    /// `transformed(by:)` picks the reader; build the writer with
    /// `TransformWriter(file, transform:)` instead.
    ///
    /// # Examples
    ///
    /// ```
    /// var out = Buffer().transformed(by: GzipEncoder());
    /// try out.write(text: "hello");
    /// let file = try out.finish();
    /// ```
    public consuming func transformed[T](consuming by transform: T) -> TransformWriter[T, Self] where T: Transform, T: not Copyable, T: not Static {
        TransformWriter(self, transform: transform)
    }
}
