// Encodes GIFs and decodes them again. Every fixture is re-encoded as an
// animation and must composite to the same frames; synthetic images check
// exact palettes, quantization error, transparency and long LZW streams.
// When GIF_OUT is set, each encoded file is written there with a
// `.crcs` file listing its composited frames' CRC-32s, for
// check_encoded_with_python.py.

module images_gif_encode_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, Formats, EncodeOptions, Animation, IndexedImage)
import images.gif.(GifFormat)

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
    all.add(GifFormat());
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

/// Saves `data` and the CRCs Pillow should see, when GIF_OUT is set.
func keep(name: String, data: Array[UInt8], crcs: Array[Int64]) {
    guard let .Some(dir) = directory("GIF_OUT") else { return; }
    let _ = File.writeBytes(Path(dir + name), data.asSlice());
    var text = "";
    for crc in crcs { text = text + "\(crc)\n"; }
    let _ = File.writeText(Path(dir + name + ".crcs"), text);
}

/// Decodes `data` as an animation, or reports why not.
func decodeGif(name: String, data: Array[UInt8]) -> Animation? {
    match Animation.decode(data: data, formats: formats()) {
        .Ok(animation) => .Some(animation),
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) decodes", false);
            .None
        }
    }
}

/// Re-encodes each fixture and checks it plays the same.
func roundTripFixtures() {
    guard let .Some(dir) = directory("GIF_FIXTURES") else {
        check("GIF_FIXTURES is set", false);
        return;
    }
    let names = ["anim_basic.gif", "anim_dispose0.gif", "anim_dispose1.gif", "anim_dispose2.gif", "anim_dispose3.gif", "anim_local_palettes.gif", "anim_loop3.gif", "anim_mixed.gif", "anim_once.gif", "still_1x1.gif", "still_256colors.gif", "still_2colors.gif", "still_31x17_interlaced.gif", "still_5x3.gif", "still_64x40.gif"];
    for name in names {
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        guard let .Some(original) = decodeGif(name, data) else { continue; }
        guard let .Ok(encoded) = GifFormat().encode(animation: original, options: EncodeOptions()) else {
            check("\(name) encodes", false);
            continue;
        }
        guard let .Some(again) = decodeGif("\(name) re-encoded", encoded) else { continue; }
        let crcs = frameChecksums(original);
        check("\(name) re-encoded canvas", again.width == original.width and again.height == original.height);
        check("\(name) re-encoded loop count", again.loopCount == original.loopCount);
        check("\(name) re-encoded durations", durations(again) == durations(original));
        check("\(name) re-encoded frames", frameChecksums(again) == crcs);
        keep("roundtrip_\(name)", encoded, crcs);
    }
}

/// Gradients and stripes: thousands of colors.
func photo(width: Int64, height: Int64, alpha: Bool) -> Image[Rgba8] {
    var image = Image[Rgba8](width: width, height: height);
    for y in 0..<height {
        for x in 0..<width {
            let r = (x * 255) / width;
            let g = (y * 255) / height;
            let b = ((x * 7 + y * 3) % 64) * 4;
            var a: Int64 = 255;
            // A transparent disc in the middle.
            let dx = x - width / 2;
            let dy = y - height / 2;
            if alpha and dx * dx + dy * dy < (height / 4) * (height / 4) { a = 0; }
            image(x, y) = Rgba8(r: UInt8(truncating: r), g: UInt8(truncating: g), b: UInt8(truncating: b), a: UInt8(truncating: a));
        }
    }
    image
}

/// Exactly `colors` colors in a pseudo-random pattern, which defeats LZW's
/// strings and forces many table resets.
func noise(width: Int64, height: Int64, colors: Int64) -> Image[Rgba8] {
    var image = Image[Rgba8](width: width, height: height);
    var state: Int64 = 12345;
    for y in 0..<height {
        for x in 0..<width {
            state = (state * 1103515245 + 12345) & 0x7FFFFFFF;
            let c = (state >> 8) % colors;
            image(x, y) = Rgba8(r: UInt8(truncating: c * 37), g: UInt8(truncating: c), b: UInt8(truncating: c * 101), a: 255);
        }
    }
    image
}

/// Mean absolute difference per channel, alpha included. The color of
/// a pixel transparent in both doesn't count.
func meanError(a: Image[Rgba8], b: Image[Rgba8]) -> Int64 {
    var total: Int64 = 0;
    for i in 0..<a.bytes.count {
        let alpha = i - i % 4 + 3;
        if i != alpha and a.bytes(alpha) == 0 and b.bytes(alpha) == 0 { continue; }
        let d = Int64(from: a.bytes(i)) - Int64(from: b.bytes(i));
        if d < 0 { total = total - d; } else { total = total + d; }
    }
    total / a.bytes.count
}

/// Encodes a still, decodes it and returns the decoded pixels.
func encodeStill(name: String, image: Image[Rgba8], format: GifFormat) -> Image[Rgba8]? {
    guard let .Ok(data) = format.encode(image.toRaw(), EncodeOptions()) else {
        check("\(name) encodes", false);
        return .None;
    }
    match Image[Rgba8].decode(data: data, formats: formats()) {
        .Ok(decoded) => {
            keep(name, data, [Int64(from: Crc32.checksum(decoded.bytes))]);
            .Some(decoded)
        },
        .Err(e) => {
            print("  \(name): \(e.description)\n");
            check("\(name) decodes", false);
            .None
        }
    }
}

func stills() {
    let exact = noise(300, 200, 256);
    if let .Some(decoded) = encodeStill("noise_256.gif", exact, GifFormat()) {
        check("256 colors stay exact through table resets", decoded.bytes == exact.bytes);
    }
    let few = noise(97, 31, 3);
    if let .Some(decoded) = encodeStill("noise_3.gif", few, GifFormat()) {
        check("3 colors stay exact", decoded.bytes == few.bytes);
    }
    let flat = Image[Rgba8](width: 1000, height: 700, filling: Rgba8(r: 9, g: 8, b: 7, a: 255));
    if let .Some(decoded) = encodeStill("flat.gif", flat, GifFormat()) {
        check("one color with long LZW strings", decoded.bytes == flat.bytes);
    }
    let tiny = Image[Rgba8](width: 1, height: 1, filling: Rgba8(r: 1, g: 2, b: 3, a: 255));
    if let .Some(decoded) = encodeStill("tiny.gif", tiny, GifFormat()) {
        check("1x1", decoded.bytes == tiny.bytes);
    }
    let clear = Image[Rgba8](width: 5, height: 4);
    if let .Some(decoded) = encodeStill("clear.gif", clear, GifFormat()) {
        check("fully transparent", decoded.bytes == clear.bytes);
    }
    // `photo` spreads its colors evenly through the whole RGB cube, the
    // worst case for 256 entries. Pillow's median cut and octree land at
    // a mean error of 11 on this metric (alpha counted), 24 with 16 colors.
    let picture = photo(200, 150, false);
    if let .Some(decoded) = encodeStill("photo.gif", picture, GifFormat()) {
        let error = meanError(decoded, picture);
        print("  photo mean error \(error)\n");
        check("photo quantized within 9 levels", error <= 9);
    }
    if let .Some(decoded) = encodeStill("photo_dither.gif", picture, GifFormat(dither: true)) {
        let error = meanError(decoded, picture);
        print("  dithered photo mean error \(error)\n");
        check("dithered photo within 10 levels", error <= 10);
    }
    if let .Some(decoded) = encodeStill("photo_16.gif", picture, GifFormat(maxColors: 16)) {
        let indexed = IndexedImage(quantizing: picture, maxColors: 16);
        check("16 colors means at most 16 entries", indexed.palette.count <= 48);
        let error = meanError(decoded, picture);
        print("  16-color photo mean error \(error)\n");
        check("16-color photo within 22 levels", error <= 22);
    }
    let holed = photo(200, 150, true);
    if let .Some(decoded) = encodeStill("photo_alpha.gif", holed, GifFormat()) {
        var alphaKept = true;
        for i in 0..<(holed.bytes.count / 4) {
            if decoded.bytes(i * 4 + 3) != holed.bytes(i * 4 + 3) { alphaKept = false; }
        }
        check("transparent pixels stay transparent after quantizing", alphaKept);
        check("photo with transparency within 9 levels", meanError(decoded, holed) <= 9);
    }
}

func animations() {
    var frames: [RawImage] = [];
    for t in 0..<4 {
        var image = photo(64, 48, false);
        for y in 0..<10 {
            for x in 0..<10 { image(t * 12 + x, 20 + y) = Rgba8(r: 255, g: 255, b: 255, a: 255); }
        }
        frames.append(image.toRaw());
    }
    let animation = Animation(stills: frames, durationMilliseconds: 120, loopCount: 0);
    guard let .Ok(data) = animation.encoded(format: "gif", formats: formats()) else {
        check("animation encodes", false);
        return;
    }
    guard let .Some(again) = decodeGif("animation", data) else { return; }
    check("animation frame count", again.frames.count == 4);
    check("animation loops forever", again.loopCount == 0);
    check("animation durations", durations(again) == [120, 120, 120, 120]);
    keep("animation.gif", data, frameChecksums(again));
    let once = Animation(stills: frames, durationMilliseconds: 50, loopCount: 1);
    guard let .Ok(onceData) = once.encoded(format: "gif", formats: formats()) else {
        check("one-shot animation encodes", false);
        return;
    }
    if let .Some(decoded) = decodeGif("one-shot animation", onceData) {
        check("one-shot animation plays once", decoded.loopCount == 1);
    }
    let thrice = Animation(stills: frames, durationMilliseconds: 50, loopCount: 3);
    if let .Ok(thriceData) = thrice.encoded(format: "gif", formats: formats()) {
        if let .Some(decoded) = decodeGif("three-play animation", thriceData) {
            check("three-play animation", decoded.loopCount == 3);
        }
    }
}

@main
func main() {
    roundTripFixtures();
    stills();
    animations();
}
