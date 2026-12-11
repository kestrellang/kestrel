// Decodes every Radiance HDR fixture and checks its size and pixels against
// make_fixtures.py, whole and in 7-byte pieces. Corrupt files must fail.
// Re-encoding a decoded image must give back the same RGBE values, so it
// decodes to the same floats; synthetic images check the encoder on
// values RGBE can't hold exactly. When HDR_OUT is set, the encoded files
// are written there with their source pixels, for
// check_encoded_with_python.py.

module images_hdr_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, ColorInfo)
import images.hdr.(HdrFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(HdrFormat());
    all
}

func rgbF32() -> PixelLayout { PixelLayout(channels: .rgb, sample: .float32) }

func pieces(data: Array[UInt8], size: Int64) -> Array[RawImage]? {
    var decoder = HdrFormat().makeDecoder(DecodeOptions());
    var sink: any ImageSink = CollectingSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + size;
        if end > data.count { end = data.count; }
        var piece: [UInt8] = [];
        for i in start..<end { piece.append(data(i)); }
        match decoder.write(piece, into: sink) {
            .Ok(_) => {},
            .Err(_) => { return .None; }
        }
        start = end;
    }
    match decoder.finish(into: sink) {
        .Ok(_) => {},
        .Err(_) => { return .None; }
    }
    guard let .Some(collected) = sink as? CollectingSink else { return .None; }
    .Some(collected.images)
}

func keep(name: String, data: Array[UInt8], image: RawImage) {
    guard let .Some(dir) = Environment.variable("HDR_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).rgbF32.raw"), image.planes(0).bytes.asSlice());
}

func encodeAndDecode(name: String, image: RawImage) -> RawImage? {
    guard let .Ok(data) = HdrFormat().encode(image, EncodeOptions()) else {
        check("\(name) encodes", false);
        return .None;
    }
    keep(name, data, image);
    match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
        .Ok(again) => .Some(again),
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) re-encoded decodes", false);
            .None
        }
    }
}

func floatAt(bytes: Array[UInt8], at: Int64) -> Float32 {
    var bits: Int64 = 0;
    for k in 0..<4 { bits = bits | (Int64(from: bytes(at + k)) << (8 * k)); }
    Float32(bitPattern: UInt32(truncating: bits))
}

func setFloat(mutating bytes: Array[UInt8], at: Int64, value: Float32) {
    let bits = Int64(from: value.bitPattern);
    for k in 0..<4 { bytes(at + k) = UInt8(truncating: bits >> (8 * k)); }
}

/// Every component within 1/128 of its pixel's largest component (RGBE's
/// precision), with negative and NaN inputs read as 0.
func closeEnough(got: RawImage, want: RawImage) -> Bool {
    if got.width != want.width or got.height != want.height or got.layout != want.layout { return false; }
    let zero: Float32 = 0.0;
    let a = got.planes(0).bytes;
    let b = want.planes(0).bytes;
    let pixels = want.width * want.height;
    for i in 0..<pixels {
        var largest = zero;
        var source = [zero, zero, zero];
        for c in 0..<3 {
            let v = floatAt(b, (i * 3 + c) * 4);
            if v > zero { source(c) = v; }
            if source(c) > largest { largest = source(c); }
        }
        let limit = Float64(from: largest) / 128.0;
        for c in 0..<3 {
            let difference = Float64(from: floatAt(a, (i * 3 + c) * 4)) - Float64(from: source(c));
            if difference > limit or difference < 0.0 - limit { return false; }
        }
    }
    true
}

/// Values from 2^-20 to 2^20 with runs, zeros, negatives and a NaN.
func synthetic(width: Int64, height: Int64) -> RawImage {
    var image = RawImage(width: width, height: height, layout: rgbF32());
    var bytes = image.planes(0).bytes;
    let count = width * height * 3;
    for i in 0..<count {
        let x = (i / 3) % width;
        var k = (i * 7 + (i / 5) * 3) % 41 - 20;
        if x > 3 and x < 30 { k = (i % 3) * 2; }
        let fraction: Float64 = 1.0 + Float64(rounding: (i * 37) % 101) / 101.0;
        var exponent: Float64 = 1.0;
        var steps = k;
        while steps > 0 { exponent = exponent * 2.0; steps = steps - 1; }
        while steps < 0 { exponent = exponent / 2.0; steps = steps + 1; }
        var value = Float32(rounding: fraction * exponent);
        if i % 53 == 0 { value = Float32(rounding: -1.5); }
        if i % 97 == 0 { value = Float32(rounding: 0.0); }
        setFloat(bytes, i * 4, value);
    }
    let one: Float32 = 1.0;
    let nothing: Float32 = 0.0;
    setFloat(bytes, 12, nothing / nothing);
    setFloat(bytes, 16, one);
    image.planes(0).bytes = bytes;
    image
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("HDR_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.width > 0;
        check("\(name) is recognized", HdrFormat().matches(data));
        match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(image) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) size", image.width == expected.width and image.height == expected.height);
                check("\(name) layout", image.layout == rgbF32());
                check("\(name) is linear", image.color == ColorInfo.linearSrgb);
                check("\(name) pixels", Int64(from: Crc32.checksum(image.planes(0).bytes)) == expected.crc);
                if let .Some(again) = encodeAndDecode("\(name)_again.hdr", image) {
                    check("\(name) round trips", again.planes(0).bytes == image.planes(0).bytes);
                }
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == 1 and chunked(0).planes(0).bytes == image.planes(0).bytes);
                } else {
                    check("\(name) in 7-byte pieces decodes", false);
                }
            },
            .Err(e) => {
                if valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not valid);
            }
        }
    }
    // Run-length encoded (width 8 and up) and flat (under 8) scanlines.
    for width in [5, 8, 300] {
        let source = synthetic(width, 7);
        if let .Some(again) = encodeAndDecode("synthetic_\(width).hdr", source) {
            check("synthetic \(width) wide is within RGBE precision", closeEnough(again, source));
        }
    }
    check("rgbaF32 prefers rgbF32", HdrFormat().preferredLayout(for: .rgbaF32) == rgbF32());
    check("rgba8 is not encodable", not HdrFormat().canEncode(.rgba8));
}
