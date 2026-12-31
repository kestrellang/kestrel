// Decodes every DDS fixture and checks each image's layout, alpha mode and
// pixels against expected.ks (see make_fixtures.py), whole and in 7-byte
// pieces. Corrupt files must fail. Then checks the encoder: uncompressed
// files round trip exactly; block-compressed ones stay within an error
// bound of the source, and BC1 keeps alpha's 1-bit cut. When DDS_OUT is
// set, the encoded files are written there with the pixels this decoder
// read from them, for check_encoded_with_python.py.

module images_dds_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, AlphaMode)
import images.dds.(DdsFormat, DdsCompression)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(DdsFormat());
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

/// Every image in `data`, fed to the decoder `size` bytes at a time.
func pieces(data: Array[UInt8], size: Int64) -> Array[RawImage] throws String {
    var decoder = DdsFormat().makeDecoder(DecodeOptions());
    var sink: any ImageSink = CollectingSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + size;
        if end > data.count { end = data.count; }
        var piece: [UInt8] = [];
        piece.reserveCapacity(end - start);
        for i in start..<end { piece.append(data(i)); }
        if let .Err(e) = decoder.write(piece, into: sink) { throw e.description; }
        start = end;
    }
    if let .Err(e) = decoder.finish(into: sink) { throw e.description; }
    guard let .Some(collected) = sink as? CollectingSink else { throw "no images"; }
    collected.images
}

func keep(name: String, data: Array[UInt8], image: RawImage) {
    guard let .Some(dir) = Environment.variable("DDS_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).\(image.layout.description).raw"), packed(image).asSlice());
}

func alphaName(mode: AlphaMode) -> String {
    if mode == .straight { return "straight"; }
    if mode == .premultiplied { return "premultiplied"; }
    "none"
}

func checkFixture(dir: String, expected: Expected) {
    let name = expected.name;
    guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
        check("\(name) readable", false);
        return;
    }
    let valid = expected.layout != "";
    if valid { check("\(name) is recognized", DdsFormat().matches(data)); }
    let images = match pieces(data, data.count) {
        .Ok(images) => images,
        .Err(e) => {
            if valid { print("  \(name): \(e)\n"); }
            check("\(name) decodes", not valid);
            return;
        }
    };
    if not valid {
        check("\(name) is rejected", false);
        return;
    }
    if images.count != expected.crcs.count { print("  \(name): \(images.count) images, want \(expected.crcs.count)\n"); }
    check("\(name) image count", images.count == expected.crcs.count);
    for i in 0..<images.count {
        if i >= expected.crcs.count { break; }
        let image = images(i);
        let label = "\(name) #\(i)";
        check("\(label) size", image.width == expected.width and image.height == expected.height);
        if image.layout.description != expected.layout { print("  \(label): got \(image.layout.description), want \(expected.layout)\n"); }
        check("\(label) layout", image.layout.description == expected.layout);
        check("\(label) alpha", alphaName(image.alpha) == expected.alpha);
        check("\(label) pixels", Int64(from: Crc32.checksum(packed(image))) == expected.crcs(i));
    }
    match pieces(data, 7) {
        .Ok(chunked) => {
            var same = chunked.count == images.count;
            if same {
                for i in 0..<images.count { same = same and packed(chunked(i)) == packed(images(i)); }
            }
            check("\(name) in 7-byte pieces", same);
        },
        .Err(_) => check("\(name) in 7-byte pieces decodes", false)
    };
    // Uncompressed 8-bit images round trip through the encoder.
    let first = images(0);
    if DdsFormat().canEncode(first.layout) and first.alpha != .premultiplied { roundTrip(name, first); }
}

/// Encodes `image` uncompressed and checks it decodes to the same pixels.
func roundTrip(name: String, image: RawImage) {
    guard let .Ok(data) = DdsFormat().encode(image, EncodeOptions()) else {
        check("\(name) encodes", false);
        return;
    }
    match pieces(data, data.count) {
        .Ok(again) => {
            check("\(name) round trips", again.count == 1 and again(0).layout == image.layout and packed(again(0)) == packed(image));
            keep("\(name)_none.dds", data, again(0));
        },
        .Err(e) => {
            print("  \(name): \(e)\n");
            check("\(name) re-encoded decodes", false);
        }
    }
}

/// A smooth test picture with hard edges and a 1-bit-ish alpha ring.
func picture(width: Int64, height: Int64, layout: PixelLayout) -> RawImage {
    var image = RawImage(width: width, height: height, layout: layout);
    if layout.channels.hasAlpha { image.alpha = .straight; }
    var bytes = image.planes(0).bytes;
    let channels = layout.channels.count;
    for y in 0..<height {
        for x in 0..<width {
            var rgba: [Int64] = [x * 255 / width, y * 255 / height, (x + y) * 127 / (width + height) + 64, 255];
            // A dark square with a bright border.
            if x > width / 4 and x < width / 2 and y > height / 4 and y < height / 2 {
                rgba(0) = 30;
                rgba(1) = 200 - x;
                rgba(2) = 90;
            }
            let dx = x - width * 3 / 4;
            let dy = y - height / 2;
            if dx * dx + dy * dy < (height / 4) * (height / 4) { rgba(3) = 0; }
            if dx * dx + dy * dy < (height / 6) * (height / 6) { rgba(3) = 255 - x; }
            let o = (y * width + x) * channels;
            if channels < 3 {
                bytes(o) = UInt8(truncating: (rgba(0) + rgba(1) + rgba(2)) / 3);
                if channels == 2 { bytes(o + 1) = UInt8(truncating: rgba(3)); }
                continue;
            }
            for c in 0..<channels { bytes(o + c) = UInt8(truncating: rgba(c)); }
        }
    }
    image.planes(0).bytes = bytes;
    image
}

/// Mean squared error over the channels in `which` (indices into each
/// pixel of `a` and `b`, which share a layout).
func meanSquaredError(a: Array[UInt8], b: Array[UInt8], channels: Int64, which: Array[Int64]) -> Int64 {
    var total: Int64 = 0;
    var count: Int64 = 0;
    for p in 0..<(a.count / channels) {
        for c in which {
            let d = Int64(from: a(p * channels + c)) - Int64(from: b(p * channels + c));
            total += d * d;
            count += 1;
        }
    }
    total / count
}

/// Encodes with `compression`, decodes, and checks the error per channel
/// group stays under `limit` (mean squared error).
func checkLossy(label: String, compression: DdsCompression, image: RawImage, colorLimit: Int64, alphaLimit: Int64) {
    guard let .Ok(data) = DdsFormat(compression: compression).encode(image, EncodeOptions()) else {
        check("\(label) encodes", false);
        return;
    }
    guard let .Ok(images) = pieces(data, data.count) else {
        check("\(label) decodes", false);
        return;
    }
    let decoded = images(0);
    keep("\(label).dds", data, decoded);
    check("\(label) size", decoded.width == image.width and decoded.height == image.height);
    let source = packed(image);
    let got = packed(decoded);
    let channels = image.layout.channels.count;
    if compression == .bc4 {
        check("\(label) layout", decoded.layout == .gray8);
        let error = meanSquaredError(source, got, 1, [0]);
        print("  \(label): gray MSE \(error)\n");
        check("\(label) gray error", error <= colorLimit);
        return;
    }
    if compression == .bc5 {
        // Red and green only; blue decodes as 0.
        check("\(label) layout", decoded.layout == .rgb8);
        var rg: [UInt8] = [];
        for p in 0..<(image.width * image.height) {
            rg.append(source(p * channels));
            rg.append(source(p * channels + 1));
            rg.append(0);
        }
        let error = meanSquaredError(rg, got, 3, [0, 1]);
        print("  \(label): red/green MSE \(error)\n");
        check("\(label) red/green error", error <= colorLimit);
        return;
    }
    check("\(label) layout", decoded.layout == .rgba8);
    var rgba: [UInt8] = [];
    for p in 0..<(image.width * image.height) {
        for c in 0..<3 { rgba.append(source(p * channels + c)); }
        if channels == 4 { rgba.append(source(p * channels + 3)); } else { rgba.append(255); }
    }
    let colorError = meanSquaredError(rgba, got, 4, [0, 1, 2]);
    print("  \(label): color MSE \(colorError)\n");
    if compression == .bc1 {
        // Colour error only where the pixel stays visible.
        var cut = true;
        for p in 0..<(image.width * image.height) {
            var want: UInt8 = 255;
            if rgba(p * 4 + 3) < 128 { want = 0; }
            cut = cut and got(p * 4 + 3) == want;
        }
        check("\(label) alpha is cut at 128", cut);
        var visible: [UInt8] = [];
        var mine: [UInt8] = [];
        for p in 0..<(image.width * image.height) {
            if rgba(p * 4 + 3) < 128 { continue; }
            for c in 0..<4 {
                visible.append(rgba(p * 4 + c));
                mine.append(got(p * 4 + c));
            }
        }
        let visibleError = meanSquaredError(visible, mine, 4, [0, 1, 2]);
        print("  \(label): visible color MSE \(visibleError)\n");
        check("\(label) color error", visibleError <= colorLimit);
        return;
    }
    check("\(label) color error", colorError <= colorLimit);
    let alphaError = meanSquaredError(rgba, got, 4, [3]);
    print("  \(label): alpha MSE \(alphaError)\n");
    check("\(label) alpha error", alphaError <= alphaLimit);
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("DDS_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() { checkFixture(dir, expected); }
    let layouts: [PixelLayout] = [.gray8, .grayAlpha8, .rgb8, .rgba8];
    for layout in layouts { roundTrip("picture_\(layout.description)", picture(61, 45, layout)); }
    // Sizes: whole blocks, partial blocks, smaller than a block. Limits
    // sit just above what ImageMagick's DXT1 encoder reaches on the same
    // pictures (MSE 12 and 14; 1437 on 3x2, whose six colours form a grid
    // no four-colour line fits).
    let sizes: [(Int64, Int64, Int64, Int64)] = [(64, 48, 12, 1), (61, 45, 12, 1), (3, 2, 1437, 4)];
    for size in sizes {
        let tag = "\(size.0)x\(size.1)";
        let color = size.2;
        let single = size.3;
        checkLossy("bc1_rgba_\(tag)", .bc1, picture(size.0, size.1, .rgba8), color, 0);
        checkLossy("bc1_rgb_\(tag)", .bc1, picture(size.0, size.1, .rgb8), color, 0);
        checkLossy("bc3_rgba_\(tag)", .bc3, picture(size.0, size.1, .rgba8), color, single);
        checkLossy("bc4_gray_\(tag)", .bc4, picture(size.0, size.1, .gray8), single, 0);
        checkLossy("bc5_rgb_\(tag)", .bc5, picture(size.0, size.1, .rgb8), single, 0);
    }
    check("BC4 refuses rgb8", not DdsFormat(compression: .bc4).canEncode(.rgb8));
    check("rgb16 prefers rgb8", DdsFormat().preferredLayout(for: .rgb16) == .rgb8);
    let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10];
    check("PNG header is not DDS", not DdsFormat().matches(png));
}
