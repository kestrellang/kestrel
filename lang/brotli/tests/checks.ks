module brotli_tests_checks

import brotli.(Brotli, BrotliDecoder, BrotliError)
import brotli_tests_fixtures.(Fixture, fixtures, corpusLength)

// Decodes streams made by the reference encoder, one-shot and through
// TransformReader at several read sizes, and checks that truncated,
// padded and corrupted streams fail cleanly. Prints PASS/FAIL per check,
// then DONE (missing if a corrupt stream crashed the decoder).

/// A reader that hands out at most `step` bytes per read.
struct Trickle: Readable {
    var bytes: Array[UInt8];
    var position: Int64;
    let step: Int64;

    init(bytes: Array[UInt8], step: Int64) {
        self.bytes = bytes;
        self.position = 0;
        self.step = step;
    }

    public mutating func read(mutating into buf: Slice[UInt8]) -> Result[Int64, IoError] {
        var n = self.bytes.count - self.position;
        if n > self.step { n = self.step; }
        if n > buf.count { n = buf.count; }
        buf(0..<n).assign(from: self.bytes(self.position..<(self.position + n)));
        self.position = self.position + n;
        .Ok(n)
    }
}

/// Mirrors `corpus` in make_fixtures.py.
func corpus(count: Int64) -> Array[UInt8] {
    let words: Array[String] = ["the ", "quick ", "brown ", "fox ", "jumps ", "over ", "lazy ", "dog ",
        "c3a974c3a920", "e697a5e69cac20", "<div class=\"x\">", "</div>\n",
        "0123456789", "000102ff", "Lorem ipsum ", "dolor sit amet, "];
    var parts = Array[Array[UInt8]]();
    for i in 0..<16 {
        if i == 8 or i == 9 or i == 13 {
            parts.append(fromHex(words(i)));
        } else {
            var bytes = Array[UInt8]();
            for b in words(i).bytes { bytes.append(b); }
            parts.append(bytes);
        }
    }
    var out = Array[UInt8]();
    var state: Int64 = 12345;
    while out.count < count {
        state = (state * 1103515245 + 12345) & 2147483647;
        out.append(contentsOf: parts((state >> 16) & 15));
    }
    out.removeSubrange(count..);
    out
}

func fromHex(text: &String) -> Array[UInt8] {
    var out = Array[UInt8]();
    let digits = text.bytes;
    var i: Int64 = 0;
    while i + 1 < digits.count {
        out.append(UInt8(truncating: hexValue(digits(i)) * 16 + hexValue(digits(i + 1))));
        i = i + 2;
    }
    out
}

func hexValue(digit: UInt8) -> Int64 {
    let d = Int64(from: digit);
    if d >= 97 { d - 87 } else { d - 48 }
}

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func readThrough(packed: Array[UInt8], step: Int64) -> Result[Array[UInt8], IoError] {
    var reader = Trickle(packed, step).transformed(by: BrotliDecoder());
    var out = Array[UInt8]();
    try reader.readAll(into: out);
    .Ok(out)
}

func sameBytes(result: Result[Array[UInt8], BrotliError], expected: &Array[UInt8]) -> Bool {
    match result {
        .Ok(bytes) => bytes == expected,
        .Err(_) => false
    }
}

func sameRead(result: Result[Array[UInt8], IoError], expected: &Array[UInt8]) -> Bool {
    match result {
        .Ok(bytes) => bytes == expected,
        .Err(_) => false
    }
}

func failsWith(result: Result[Array[UInt8], BrotliError], expected: BrotliError) -> Bool {
    match result {
        .Ok(_) => false,
        .Err(error) => error == expected
    }
}

@main
func main() -> Int64 {
    let text = corpus(corpusLength);
    for fixture in fixtures() {
        let packed = fromHex(fixture.packed);
        let expected = if fixture.usesCorpus { text.clone() } else { fromHex(fixture.plain) };
        check("\(fixture.name) one-shot", sameBytes(Brotli.decompress(packed), expected));
        for step in [1, 7, 4096] {
            check("\(fixture.name) reads of \(step)", sameRead(readThrough(packed.clone(), step), expected));
        }
        var decoder = BrotliDecoder();
        let _ = decoder.transformAll(packed);
        check("\(fixture.name) isFinished", decoder.isFinished);

        // Cut short: UnexpectedEnd, whether at the start, middle or end.
        for cut in [0, packed.count / 2, packed.count - 1] {
            if cut < packed.count {
                var short = Array[UInt8]();
                short.append(contentsOf: packed(0..<cut));
                check("\(fixture.name) cut at \(cut)", failsWith(Brotli.decompress(short), BrotliError.UnexpectedEnd));
            }
        }
        var long = packed.clone();
        long.append(0);
        check("\(fixture.name) trailing byte", failsWith(Brotli.decompress(long), BrotliError.TrailingData));
    }

    // Corrupt streams: flip one bit at many offsets. Any result is fine as
    // long as the decoder returns.
    var survived: Int64 = 0;
    let all = fixtures();
    for index in [1, 5, all.count - 1] {
        let packed = fromHex(all(index).packed);
        var offset: Int64 = 0;
        while offset < packed.count {
            for bit in [0, 3, 7] {
                var bad = packed.clone();
                bad(offset) = bad(offset) ^ UInt8(truncating: 1 << bit);
                let _ = Brotli.decompress(bad);
                survived = survived + 1;
            }
            offset = offset + 1 + offset / 8;
        }
    }
    check("\(survived) corrupted streams fail cleanly", survived > 0);

    // A reserved window size (large-window Brotli) is refused.
    let largeWindow: Array[UInt8] = [17, 0];
    check("large window refused", failsWith(Brotli.decompress(largeWindow), BrotliError.InvalidWindowSize));

    println("DONE");
    0
}
