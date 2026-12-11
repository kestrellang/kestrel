module zstd

/// The `ZSTD_inBuffer` and `ZSTD_outBuffer` for one streaming call, laid
/// out as six words: input pointer, size, position, then output pointer,
/// size, position.
struct Buffers {
    var words: Array[Int64]

    init(input: &Slice[UInt8], output: &mutating Slice[UInt8]) {
        self.words = [
            Int64(bitPattern: input.pointer.address), input.count, 0,
            Int64(bitPattern: output.pointer.address), output.count, 0
        ];
    }

    /// Where `ZSTD_inBuffer` starts.
    var input: RawPointer { self.words.asUnsafeSlice().pointer.asRaw() }
    /// Where `ZSTD_outBuffer` starts.
    var output: RawPointer { self.words.asUnsafeSlice().pointer.asRaw().offset(by: 24) }

    /// The progress libzstd recorded.
    var progress: TransformProgress {
        TransformProgress(consumed: self.words(2), produced: self.words(5))
    }
}
