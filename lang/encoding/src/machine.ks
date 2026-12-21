module encoding

// The machinery every codec shares.
//
// A codec is a `ByteMachine`: it takes one input byte at a time and writes
// its output through a `Sink`. A `Driver` runs a machine as a `Transform`,
// feeding it input while the caller's buffer has room. The sink writes
// straight into that buffer, and holds back only the few bytes of the last
// unit that crossed its end, so output is never staged and copied.

/// Where a machine's output goes during one `transform` or `finish` call.
struct Sink {
    /// Bytes written into the caller's buffer so far this call.
    var position: Int64
    /// Output that didn't fit, handed out first on the next call.
    /// Unsent bytes are `held(heldStart..)`.
    var held: Array[UInt8]
    var heldStart: Int64

    init() {
        self.position = 0;
        self.held = [];
        self.heldStart = 0;
    }

    var isHolding: Bool { self.heldStart < self.held.count }

    /// Writes `byte` to `output`, or holds it once `output` is full.
    /// Bytes stay in order: after the first held byte, the rest are held too.
    mutating func put(byte: UInt8, mutating into output: Slice[UInt8]) {
        if not self.isHolding and self.position < output.count {
            output(self.position) = byte;
            self.position += 1;
            return;
        }
        self.held.append(byte);
    }

    /// Writes a code point as UTF-8.
    mutating func put(scalar value: Int64, mutating into output: Slice[UInt8]) {
        if value < 0x80 {
            self.put(UInt8(truncating: value), into: output);
        } else if value < 0x800 {
            self.put(UInt8(truncating: 0xC0 | (value >> 6)), into: output);
            self.put(UInt8(truncating: 0x80 | (value & 0x3F)), into: output);
        } else if value < 0x10000 {
            self.put(UInt8(truncating: 0xE0 | (value >> 12)), into: output);
            self.put(UInt8(truncating: 0x80 | ((value >> 6) & 0x3F)), into: output);
            self.put(UInt8(truncating: 0x80 | (value & 0x3F)), into: output);
        } else {
            self.put(UInt8(truncating: 0xF0 | (value >> 18)), into: output);
            self.put(UInt8(truncating: 0x80 | ((value >> 12) & 0x3F)), into: output);
            self.put(UInt8(truncating: 0x80 | ((value >> 6) & 0x3F)), into: output);
            self.put(UInt8(truncating: 0x80 | (value & 0x3F)), into: output);
        }
    }

    /// Starts a call: hands out held bytes first. Returns false if they
    /// filled `output`, in which case the call should take no input.
    mutating func begin(mutating into output: Slice[UInt8]) -> Bool {
        self.position = 0;
        while self.heldStart < self.held.count and self.position < output.count {
            output(self.position) = self.held(self.heldStart);
            self.position += 1;
            self.heldStart += 1;
        }
        if self.isHolding {
            return false;
        }
        self.held.clear();
        self.heldStart = 0;
        true
    }
}

/// A codec, one byte at a time.
protocol ByteMachine {
    /// Handles one input byte at `offset` from the start of the input.
    mutating func step(byte: UInt8, offset: Int64, mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[(), EncodingError]

    /// Handles the end of input. Returns true once done; false asks to be
    /// called again, after any bytes it pushed back have been stepped.
    mutating func end(mutating sink: Sink, mutating into output: Slice[UInt8]) -> Result[Bool, EncodingError]

    /// A byte the machine handed back to be read again before more input,
    /// as the WHATWG decoders' "restore to queue" does.
    mutating func pushedBack() -> UInt8?
}

extend ByteMachine {
    mutating func pushedBack() -> UInt8? { null }
}

/// Runs a `ByteMachine` as a `Transform`.
struct Driver {
    var sink: Sink
    /// Input bytes consumed so far, for error offsets.
    var offset: Int64
    /// `end` has reported done.
    var ended: Bool

    init() {
        self.sink = Sink();
        self.offset = 0;
        self.ended = false;
    }

    /// One `Transform.transform` step.
    mutating func transform[M](mutating machine: M, input: &Slice[UInt8], mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] where M: ByteMachine {
        if not self.sink.begin(into: output) {
            return .Ok(TransformProgress(consumed: 0, produced: self.sink.position));
        }
        var consumed: Int64 = 0;
        while self.sink.position < output.count and not self.sink.isHolding {
            if let some byte = machine.pushedBack() {
                try machine.step(byte, self.offset, self.sink, into: output);
                continue;
            }
            if consumed == input.count {
                break;
            }
            try machine.step(input(consumed), self.offset, self.sink, into: output);
            consumed += 1;
            self.offset += 1;
        }
        .Ok(TransformProgress(consumed: consumed, produced: self.sink.position))
    }

    /// One `Transform.finish` step.
    mutating func finish[M](mutating machine: M, mutating into output: Slice[UInt8]) -> Result[TransformProgress, EncodingError] where M: ByteMachine {
        if not self.sink.begin(into: output) {
            return .Ok(TransformProgress(consumed: 0, produced: self.sink.position));
        }
        while not self.ended and not self.sink.isHolding {
            if let some byte = machine.pushedBack() {
                try machine.step(byte, self.offset, self.sink, into: output);
                continue;
            }
            self.ended = try machine.end(self.sink, into: output);
        }
        .Ok(TransformProgress(consumed: 0, produced: self.sink.position))
    }
}

/// Runs `transform` over all of `input`, then finishes it. Writes straight
/// into the result's spare capacity, so nothing is staged or zero-filled.
func tryRunAll[T](mutating transform: T, input: &Slice[UInt8]) -> Result[Array[UInt8], EncodingError] where T: Transform, T.Failure = EncodingError {
    var output = Array[UInt8]();
    output.reserveCapacity(input.count * 2 + 16);
    var used: Int64 = 0;
    loop {
        growIfFull(output);
        let step = try transform.transform(input(used..), into: unsafe output.spareCapacity());
        unsafe output.setCount(output.count + step.produced);
        used += step.consumed;
        // Room left over means the transform ran out of input, not space.
        if used == input.count and output.count < output.capacity {
            break;
        }
    }
    loop {
        growIfFull(output);
        let step = try transform.finish(into: unsafe output.spareCapacity());
        if step.produced == 0 {
            break;
        }
        unsafe output.setCount(output.count + step.produced);
    }
    .Ok(output)
}

/// Doubles `bytes`' capacity when it has no spare room.
func growIfFull(mutating bytes: Array[UInt8]) {
    if bytes.count == bytes.capacity {
        bytes.reserveCapacity(bytes.capacity * 2 + 16);
    }
}

/// `tryRunAll` for transforms that can't fail, such as encoders.
func runAll[T](mutating transform: T, input: &Slice[UInt8]) -> Array[UInt8] where T: Transform, T.Failure = EncodingError {
    match tryRunAll(transform, input) {
        .Ok(output) => output,
        .Err(_) => fatalError("encoding: an infallible transform failed")
    }
}
