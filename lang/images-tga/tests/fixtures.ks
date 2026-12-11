// Decodes every TGA fixture and checks its layout, alpha mode and pixels
// against the source pixels (see make_fixtures.py), whole and in 7-byte
// pieces. Corrupt files must fail. Then re-encodes each image both ways,
// plus every layout the encoder takes, and checks the result decodes to
// the same pixels. When TGA_OUT is set, the encoded files are written
// there with the source pixels, for check_encoded_with_python.py.

module images_tga_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, AlphaMode)
import images.tga.(TgaFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(TgaFormat());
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
    var decoder = TgaFormat().makeDecoder(DecodeOptions());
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
    guard let .Some(dir) = Environment.variable("TGA_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).\(image.layout.description).raw"), packed(image).asSlice());
}

/// Encodes `image` raw and run-length encoded and checks both decode to
/// the same pixels.
func roundTrip(name: String, image: RawImage) {
    for rle in [false, true] {
        var label = "raw";
        if rle { label = "rle"; }
        guard let .Ok(data) = TgaFormat(rle: rle).encode(image, EncodeOptions()) else {
            check("\(name) encodes (\(label))", false);
            continue;
        }
        match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(again) => {
                check("\(name) round trips (\(label))", again.layout == image.layout and packed(again) == packed(image) and again.alpha == image.alpha);
                keep("\(name)_\(label).tga", data, image);
            },
            .Err(e) => {
                print("  \(name) (\(label)): \(e.description)\n");
                check("\(name) re-encoded decodes (\(label))", false);
            }
        }
    }
}

/// A synthetic image in `layout`, with runs and literals.
func synthetic(layout: PixelLayout) -> RawImage {
    var image = RawImage(width: 300, height: 9, layout: layout);
    if layout.channels.hasAlpha { image.alpha = .straight; }
    var bytes = image.planes(0).bytes;
    let channels = layout.channels.count;
    for i in 0..<bytes.count {
        let x = (i / channels) % 300;
        // Runs longer than a packet's 128 pixels, then noise.
        if x < 200 { bytes(i) = UInt8(truncating: (i % channels) * 40 + (i / (300 * channels)) * 9); } else { bytes(i) = UInt8(truncating: i * 7 + (i / 5) * 3); }
    }
    image.planes(0).bytes = bytes;
    image
}

func alphaName(mode: AlphaMode) -> String {
    if mode == .straight { return "straight"; }
    if mode == .premultiplied { return "premultiplied"; }
    "none"
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("TGA_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.layout != "";
        if valid { check("\(name) is recognized", TgaFormat().matches(data)); }
        match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(image) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) size", image.width == fixtureWidth and image.height == fixtureHeight);
                if image.layout.description != expected.layout { print("  \(name): got \(image.layout.description), want \(expected.layout)\n"); }
                check("\(name) layout", image.layout.description == expected.layout);
                check("\(name) alpha", alphaName(image.alpha) == expected.alpha);
                check("\(name) pixels", Int64(from: Crc32.checksum(packed(image))) == expected.crc);
                roundTrip(name, image);
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == 1 and packed(chunked(0)) == packed(image));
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
    let layouts: [PixelLayout] = [.gray8, .grayAlpha8, .rgb8, .rgba8];
    for layout in layouts { roundTrip("synthetic_\(layout.description)", synthetic(layout)); }
    // Other formats' headers aren't taken for TGA.
    let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1];
    let ico: [UInt8] = [0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 0, 0];
    check("PNG header is not TGA", not TgaFormat().matches(png));
    check("ICO header is not TGA", not TgaFormat().matches(ico));
    check("rgb16 prefers rgb8", TgaFormat().preferredLayout(for: .rgb16) == .rgb8);
    check("rgbaF32 prefers rgba8", TgaFormat().preferredLayout(for: .rgbaF32) == .rgba8);
}
