// Decodes every PNM fixture and checks each image's layout and pixels
// against the source samples (see make_fixtures.py), whole and in 7-byte
// pieces. Corrupt files must fail. Then re-encodes each image, plus every
// layout the encoder takes, and checks the result decodes to the same
// pixels. When PNM_OUT is set, the encoded files are written there with
// the source pixels, for check_encoded_with_python.py.

module images_pnm_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, SampleType)
import images.pnm.(PnmFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(PnmFormat());
    all
}

/// The pixels with rows packed tightly.
func packed(image: RawImage) -> Array[UInt8] {
    let plane = image.planes(0);
    let rowBytes = image.width * plane.layout.bytesPerPixel;
    if plane.strideBytes == rowBytes { return plane.bytes; }
    var out: [UInt8] = [];
    for y in 0..<image.height {
        for i in 0..<rowBytes { out.append(plane.bytes(y * plane.strideBytes + i)); }
    }
    out
}

func pieces(data: Array[UInt8], size: Int64) -> Array[RawImage]? {
    var decoder = PnmFormat().makeDecoder(DecodeOptions());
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
    guard let .Some(dir) = Environment.variable("PNM_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).\(image.layout.description).raw"), packed(image).asSlice());
}

/// Encodes `image` and checks it decodes to the same pixels.
func roundTrip(name: String, image: RawImage) {
    guard let .Ok(data) = PnmFormat().encode(image, EncodeOptions()) else {
        check("\(name) encodes", false);
        return;
    }
    match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
        .Ok(again) => {
            check("\(name) round trips", again.layout == image.layout and packed(again) == packed(image) and again.alpha == image.alpha);
            keep(name, data, image);
        },
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) re-encoded decodes", false);
        }
    }
}

/// A synthetic image in `layout`.
func synthetic(layout: PixelLayout) -> RawImage {
    var image = RawImage(width: 23, height: 9, layout: layout);
    if layout.channels.hasAlpha { image.alpha = .straight; }
    var bytes = image.planes(0).bytes;
    for i in 0..<bytes.count { bytes(i) = UInt8(truncating: i * 7 + (i / 5) * 3); }
    if layout.sample.isFloat {
        // Finite floats: small integers over 8, some negative.
        for i in 0..<(bytes.count / 4) {
            let value: Float32 = Float32(rounding: Float64(rounding: i % 97 - 20) / 8.0);
            let bits = Int64(from: value.bitPattern);
            for k in 0..<4 { bytes(i * 4 + k) = UInt8(truncating: bits >> (8 * k)); }
        }
    }
    image.planes(0).bytes = bytes;
    image
}

/// The extension that names what the encoder writes for `layout`.
func extensionFor(layout: PixelLayout) -> String {
    if layout.sample.isFloat { return "pfm"; }
    if layout.channels.hasAlpha { return "pam"; }
    if layout.channels.count == 1 { return "pgm"; }
    "ppm"
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("PNM_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.images.count > 0;
        check("\(name) is recognized", PnmFormat().matches(data));
        match RawImage.decodeAll(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(images) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) image count", images.count == expected.images.count);
                for i in 0..<images.count {
                    if i >= expected.images.count { break; }
                    let image = images(i);
                    let want = expected.images(i);
                    check("\(name) image \(i) size", image.width == expected.width and image.height == expected.height);
                    if image.layout.description != want.layout { print("  \(name) image \(i): got \(image.layout.description), want \(want.layout)\n"); }
                    check("\(name) image \(i) layout", image.layout.description == want.layout);
                    check("\(name) image \(i) pixels", Int64(from: Crc32.checksum(packed(image))) == want.crc);
                    roundTrip("\(name)_\(i).\(extensionFor(image.layout))", image);
                }
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == images.count and packed(chunked(0)) == packed(images(0)));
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
    let layouts: [PixelLayout] = [.gray8, .grayAlpha8, .rgb8, .rgba8, .gray16, .grayAlpha16, .rgb16, .rgba16, PixelLayout(channels: .gray, sample: .float32), PixelLayout(channels: .rgb, sample: .float32)];
    for layout in layouts { roundTrip("synthetic_\(layout.description).\(extensionFor(layout))", synthetic(layout)); }
    check("rgbaF32 is not encodable", not PnmFormat().canEncode(.rgbaF32));
    check("rgbaF32 prefers rgbF32", PnmFormat().preferredLayout(for: .rgbaF32) == PixelLayout(channels: .rgb, sample: .float32));
    check("cmyk8 prefers rgb8", PnmFormat().preferredLayout(for: .cmyk8) == .rgb8);
}
