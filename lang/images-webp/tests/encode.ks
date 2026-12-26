// Encodes WebPs losslessly and decodes them again. Every fixture (lossy
// ones included) is re-encoded and must decode to the same pixels;
// synthetic images cover palettes of every bundling size, many colors,
// alpha and animations. When WEBP_OUT is set, each encoded file is written
// there with a `.crcs` file listing its composited frames' CRC-32s, for
// check_encoded_with_python.py.

module images_webp_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, Formats, EncodeOptions, DecodeOptions, Animation, FrameInfo, FrameDispose, FrameBlend, Rect, ConversionOptions)
import images.webp.(WebpFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func directory(variable: String) -> String? {
    match Environment.variable(variable) {
        .Some(dir) => .Some("\(dir)/"),
        .None => .None
    }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(WebpFormat());
    all
}

func frameChecksums(animation: Animation) -> Array[Int64] {
    var out: [Int64] = [];
    match animation.composited[Rgba8]() {
        .Ok(frames) => {
            for frame in frames { out.append(Int64(from: Crc32.checksum(frame.bytes))); }
        },
        .Err(_) => {}
    }
    out
}

func durations(animation: Animation) -> Array[Int64] {
    var out: [Int64] = [];
    for frame in animation.frames {
        if let .Some(info) = frame.frame { out.append(info.durationMilliseconds); }
    }
    out
}

func keep(name: String, data: Array[UInt8], crcs: Array[Int64]) {
    guard let .Some(dir) = directory("WEBP_OUT") else { return; }
    let _ = File.writeBytes(Path(dir + name), data.asSlice());
    var text = "";
    for crc in crcs { text = text + "\(crc)\n"; }
    let _ = File.writeText(Path(dir + name + ".crcs"), text);
}

func decodeAnimation(name: String, data: Array[UInt8]) -> Animation? {
    match Animation.decode(data: data, formats: formats()) {
        .Ok(animation) => .Some(animation),
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) decodes", false);
            .None
        }
    }
}

func rgba(raw: RawImage) -> Image[Rgba8]? {
    match raw.converted[Rgba8](options: ConversionOptions()) {
        .Ok(image) => .Some(image),
        .Err(_) => .None
    }
}

/// Re-encodes each fixture losslessly; it must decode to the same pixels.
func roundTripFixtures() {
    guard let .Some(dir) = directory("WEBP_FIXTURES") else {
        check("WEBP_FIXTURES is set", false);
        return;
    }
    var original: Int64 = 0;
    var ours: Int64 = 0;
    for expected in fixtures() {
        if not expected.valid or expected.unsupported { continue; }
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        if expected.durations.count > 1 {
            guard let .Some(animation) = decodeAnimation(name, data) else { continue; }
            guard let .Ok(encoded) = WebpFormat().encode(animation: animation, options: EncodeOptions()) else {
                check("\(name) encodes", false);
                continue;
            }
            guard let .Some(again) = decodeAnimation("\(name) re-encoded", encoded) else { continue; }
            let crcs = frameChecksums(animation);
            check("\(name) re-encoded frames", frameChecksums(again) == crcs);
            check("\(name) re-encoded loop count", again.loopCount == animation.loopCount);
            check("\(name) re-encoded durations", durations(again) == durations(animation));
            keep("roundtrip_\(name)", encoded, crcs);
            continue;
        }
        var options = DecodeOptions();
        options.applyOrientation = false;
        guard let .Ok(raw) = RawImage.decode(data: data, options: options, formats: formats()) else {
            check("\(name) decodes", false);
            continue;
        }
        guard let .Ok(encoded) = WebpFormat().encode(raw, EncodeOptions()) else {
            check("\(name) encodes", false);
            continue;
        }
        guard let .Ok(again) = RawImage.decode(data: encoded, options: options, formats: formats()) else {
            check("\(name) re-encoded decodes", false);
            continue;
        }
        guard let .Some(before) = rgba(raw) else { continue; }
        guard let .Some(after) = rgba(again) else { continue; }
        check("\(name) re-encoded losslessly", before.bytes == after.bytes);
        check("\(name) keeps its metadata", again.metadata.exif == raw.metadata.exif and again.metadata.xmp == raw.metadata.xmp and again.metadata.iccProfile == raw.metadata.iccProfile);
        original = original + data.count;
        ours = ours + encoded.count;
        keep("roundtrip_\(name)", encoded, [Int64(from: Crc32.checksum(after.bytes))]);
    }
    print("  fixtures: \(original) bytes as given, \(ours) bytes re-encoded losslessly\n");
}

func photo(width: Int64, height: Int64, alpha: Bool) -> Image[Rgba8] {
    var image = Image[Rgba8](width: width, height: height);
    var state: Int64 = 99;
    for y in 0..<height {
        for x in 0..<width {
            state = (state * 1103515245 + 12345) & 0x7FFFFFFF;
            let grain = (state >> 16) % 5;
            let r = (x * 255) / width + grain;
            let g = (y * 255) / height;
            let b = ((x + y) * 128) / (width + height) + 60;
            var a: Int64 = 255;
            if alpha { a = (x * 255) / width; }
            image(x, y) = Rgba8(r: UInt8(truncating: r), g: UInt8(truncating: g), b: UInt8(truncating: b), a: UInt8(truncating: a));
        }
    }
    image
}

func noise(width: Int64, height: Int64, colors: Int64) -> Image[Rgba8] {
    var image = Image[Rgba8](width: width, height: height);
    var state: Int64 = 12345;
    for y in 0..<height {
        for x in 0..<width {
            state = (state * 1103515245 + 12345) & 0x7FFFFFFF;
            let c = (state >> 8) % colors;
            image(x, y) = Rgba8(r: UInt8(truncating: c * 37), g: UInt8(truncating: c), b: UInt8(truncating: c * 101), a: UInt8(truncating: 255 - c % 2));
        }
    }
    image
}

func stillRoundTrip(name: String, image: Image[Rgba8]) {
    guard let .Ok(data) = WebpFormat().encode(image.toRaw(), EncodeOptions()) else {
        check("\(name) encodes", false);
        return;
    }
    match Image[Rgba8].decode(data: data, formats: formats()) {
        .Ok(decoded) => {
            check("\(name) round trips", decoded.bytes == image.bytes);
            print("  \(name): \(image.width)x\(image.height) in \(data.count) bytes\n");
            keep(name, data, [Int64(from: Crc32.checksum(decoded.bytes))]);
        },
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) decodes", false);
        }
    }
}

func stills() {
    for colors in [1, 2, 3, 4, 5, 16, 17, 255, 256, 257] {
        stillRoundTrip("noise_\(colors).webp", noise(61, 37, colors));
    }
    stillRoundTrip("photo.webp", photo(300, 200, false));
    stillRoundTrip("photo_alpha.webp", photo(300, 200, true));
    stillRoundTrip("tiny.webp", Image[Rgba8](width: 1, height: 1, filling: Rgba8(r: 1, g: 2, b: 3, a: 4)));
    stillRoundTrip("flat.webp", Image[Rgba8](width: 700, height: 500, filling: Rgba8(r: 9, g: 8, b: 7, a: 255)));
    stillRoundTrip("wide.webp", photo(3000, 2, false));
    stillRoundTrip("tall.webp", photo(1, 900, true));
    stillRoundTrip("big_noise.webp", noise(400, 300, 100000));
}

func frame(image: Image[Rgba8], x: Int64, y: Int64, dispose: FrameDispose, blend: FrameBlend, canvas: (Int64, Int64)) -> RawImage {
    var raw = image.toRaw();
    raw.frame = .Some(FrameInfo(durationMilliseconds: 70, region: Rect(x: x, y: y, width: image.width, height: image.height), dispose: dispose, blend: blend, canvasWidth: canvas.0, canvasHeight: canvas.1, loopCount: 3));
    raw
}

func animationRoundTrip(name: String, animation: Animation) {
    guard let .Ok(data) = WebpFormat().encode(animation: animation, options: EncodeOptions()) else {
        check("\(name) encodes", false);
        return;
    }
    guard let .Some(again) = decodeAnimation(name, data) else { return; }
    let crcs = frameChecksums(animation);
    check("\(name) frames", frameChecksums(again) == crcs);
    check("\(name) loop count", again.loopCount == animation.loopCount);
    check("\(name) durations", durations(again) == durations(animation));
    keep(name, data, crcs);
}

func animations() {
    var stills: [RawImage] = [];
    for t in 0..<4 { stills.append(photo(64 + t * 0, 48, t % 2 == 1).toRaw()); }
    animationRoundTrip("stills.webp", Animation(stills: stills, durationMilliseconds: 90, loopCount: 0));
    let canvas = (40, 30);
    let base = photo(40, 30, false);
    // Opaque, so blending doesn't depend on rounding: libwebp's integer
    // blend and FrameCompositor's float one differ by one level for
    // partial alpha.
    var sprite = noise(10, 8, 3);
    for i in 0..<(sprite.bytes.count / 4) { sprite.bytes(i * 4 + 3) = 255; }
    // Even offsets keep their regions.
    animationRoundTrip("regions.webp", Animation(frames: [frame(base, 0, 0, .none, .source, canvas), frame(sprite, 4, 6, .background, .over, canvas), frame(sprite, 20, 10, .none, .source, canvas)]));
    // Odd offsets and restore-previous force whole frames.
    animationRoundTrip("odd_offsets.webp", Animation(frames: [frame(base, 0, 0, .none, .source, canvas), frame(sprite, 5, 7, .previous, .over, canvas), frame(sprite, 21, 3, .none, .over, canvas)]));
}

@main
func main() {
    roundTripFixtures();
    stills();
    animations();
}
