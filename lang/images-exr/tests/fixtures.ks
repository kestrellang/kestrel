// Decodes every OpenEXR fixture and checks each part's layout, size and
// pixels against the OpenEXR library's decoding (see make_fixtures.py),
// whole and in 7-byte pieces. Corrupt and unsupported files must fail.
// Then re-encodes each image with every compression, as float and half,
// and checks the result decodes to the same pixels. When EXR_OUT is set,
// the encoded files are written there with their pixels, for
// check_encoded_with_python.py.

module images_exr_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, AlphaMode, ColorInfo, halfToFloat, floatToHalf)
import images.exr.(ExrFormat, ExrCompression, ExrPixelType)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(ExrFormat());
    all
}

func pieces(data: Array[UInt8], size: Int64) -> Array[RawImage]? {
    var decoder = ExrFormat().makeDecoder(DecodeOptions());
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
    guard let .Some(dir) = Environment.variable("EXR_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).\(image.layout.description).raw"), image.planes(0).bytes.asSlice());
}

/// The image with every sample rounded through a half float.
func throughHalf(image: RawImage) -> RawImage {
    var copy = image;
    var bytes = copy.planes(0).bytes;
    var i: Int64 = 0;
    while i < bytes.count {
        var bits: Int64 = 0;
        for k in 0..<4 { bits = bits | (Int64(from: bytes(i + k)) << (8 * k)); }
        let rounded = halfToFloat(floatToHalf(Float32(bitPattern: UInt32(truncating: bits))));
        let back = Int64(from: rounded.bitPattern);
        for k in 0..<4 { bytes(i + k) = UInt8(truncating: back >> (8 * k)); }
        i = i + 4;
    }
    copy.planes(0).bytes = bytes;
    copy
}

func compressionLabel(compression: ExrCompression) -> String {
    match compression {
        .none => "none",
        .rle => "rle",
        .zips => "zips",
        .zip => "zip"
    }
}

/// Encodes `image` with each compression as float, and as half, and checks
/// they decode to the same pixels (the half ones to the half-rounded pixels).
func roundTrip(name: String, image: RawImage) {
    let halved = throughHalf(image);
    for compression in [ExrCompression.none, ExrCompression.rle, ExrCompression.zips, ExrCompression.zip] {
        for half in [false, true] {
            var pixelType = ExrPixelType.float;
            var want = image;
            var label = "\(name)_\(compressionLabel(compression))_float";
            if half {
                pixelType = .half;
                want = halved;
                label = "\(name)_\(compressionLabel(compression))_half";
            }
            guard let .Ok(data) = ExrFormat(compression: compression, pixelType: pixelType).encode(image, EncodeOptions()) else {
                check("\(label) encodes", false);
                continue;
            }
            match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
                .Ok(again) => {
                    check("\(label) round trips", again.layout == want.layout and again.planes(0).bytes == want.planes(0).bytes and again.alpha == want.alpha);
                    keep("\(label).exr", data, want);
                },
                .Err(e) => {
                    print("  \(label): \(e.description)\n");
                    check("\(label) re-encoded decodes", false);
                }
            }
        }
    }
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("EXR_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.images.count > 0;
        check("\(name) is recognized", ExrFormat().matches(data));
        match RawImage.decodeAll(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(images) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) part count", images.count == expected.images.count);
                for i in 0..<images.count {
                    if i >= expected.images.count { break; }
                    let image = images(i);
                    let want = expected.images(i);
                    check("\(name) part \(i) size", image.width == want.width and image.height == want.height);
                    if image.layout.description != want.layout { print("  \(name) part \(i): got \(image.layout.description), want \(want.layout)\n"); }
                    check("\(name) part \(i) layout", image.layout.description == want.layout);
                    check("\(name) part \(i) pixels", Int64(from: Crc32.checksum(image.planes(0).bytes)) == want.crc);
                    check("\(name) part \(i) is linear", image.color == ColorInfo.linearSrgb);
                    if image.layout.channels.hasAlpha { check("\(name) part \(i) alpha is premultiplied", image.alpha == .premultiplied); }
                    if i == 0 { roundTrip("\(name)_\(i)", image); }
                }
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == images.count and chunked(0).planes(0).bytes == images(0).planes(0).bytes);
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
    // Straight alpha is premultiplied on the way out.
    var straight = RawImage(width: 3, height: 1, layout: .rgbaF32);
    straight.alpha = .straight;
    var bytes = straight.planes(0).bytes;
    let values: [Float32] = [1.0, 0.5, 0.25, 0.5, 2.0, 2.0, 2.0, 0.0, 0.125, 0.25, 0.5, 1.0];
    for i in 0..<values.count {
        let bits = Int64(from: values(i).bitPattern);
        for k in 0..<4 { bytes(i * 4 + k) = UInt8(truncating: bits >> (8 * k)); }
    }
    straight.planes(0).bytes = bytes;
    if let .Ok(data) = ExrFormat().encode(straight, EncodeOptions()) {
        if let .Ok(again) = RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
            let want: [Float32] = [0.5, 0.25, 0.125, 0.5, 0.0, 0.0, 0.0, 0.0, 0.125, 0.25, 0.5, 1.0];
            var same = again.alpha == .premultiplied;
            for i in 0..<want.count {
                var bits: Int64 = 0;
                for k in 0..<4 { bits = bits | (Int64(from: again.planes(0).bytes(i * 4 + k)) << (8 * k)); }
                if Float32(bitPattern: UInt32(truncating: bits)) != want(i) { same = false; }
            }
            check("straight alpha is premultiplied when written", same);
        } else {
            check("straight alpha image decodes", false);
        }
    } else {
        check("straight alpha image encodes", false);
    }
    check("rgba8 prefers rgbaF32", ExrFormat().preferredLayout(for: .rgba8) == .rgbaF32);
    check("rgb16 is not encodable", not ExrFormat().canEncode(.rgb16));
}
