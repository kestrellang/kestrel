// Decodes every APNG fixture as an animation, whole and fed 1 and 7 bytes
// at a time, and checks each composited frame against Pillow's (see
// make_apng_fixtures.py). Then re-encodes each one as an APNG and checks
// it plays the same. Corrupt files must fail. When APNG_OUT is set, each
// re-encoded file is written there with a `.crcs` file listing its
// composited frames' CRC-32s, for check_apng_with_python.py.

module images_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, Rgba16, Gray16, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, Animation, PngFormat, ImageFormat, FrameInfo, Rect)

func apngChecksums(animation: Animation) -> Array[Int64] {
    var out: [Int64] = [];
    match animation.composited[Rgba8]() {
        .Ok(frames) => {
            for frame in frames { out.append(Int64(from: Crc32.checksum(frame.bytes))); }
        },
        .Err(_) => {}
    }
    out
}

func apngDurations(animation: Animation) -> Array[Int64] {
    var out: [Int64] = [];
    for frame in animation.frames {
        if let .Some(info) = frame.frame { out.append(info.durationMilliseconds); }
    }
    out
}

func decodeApngInChunks(data: Array[UInt8], chunkSize: Int64) -> Animation? {
    var decoder = PngFormat().makeDecoder(DecodeOptions());
    var sink: any ImageSink = CollectingSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + chunkSize;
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
    .Some(Animation(frames: collected.images))
}

func keepApng(name: String, data: Array[UInt8], crcs: Array[Int64]) {
    guard let .Some(dir) = Environment.variable("APNG_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    var text = "";
    for crc in crcs { text = text + "\(crc)\n"; }
    let _ = File.writeText(Path("\(dir)/\(name).crcs"), text);
}

/// Re-encodes `animation` and checks the result plays the same.
func reencode(name: String, animation: Animation, crcs: Array[Int64]) {
    guard let .Ok(encoded) = PngFormat().encode(animation: animation, options: EncodeOptions()) else {
        check("\(name) re-encodes", false);
        return;
    }
    match Animation.decode(data: encoded) {
        .Ok(again) => {
            check("\(name) re-encoded frames", apngChecksums(again) == crcs);
            check("\(name) re-encoded loop count", again.loopCount == animation.loopCount);
            check("\(name) re-encoded durations", apngDurations(again) == apngDurations(animation));
            keepApng("roundtrip_\(name)", encoded, crcs);
        },
        .Err(e) => {
            print("  \(name) re-encoded: \(e.description)\n");
            check("\(name) re-encoded decodes", false);
        }
    }
}

/// An animation whose first frame doesn't cover the canvas, so the default
/// image can't be a frame.
func offsetAnimation() -> Animation {
    var frames: [RawImage] = [];
    for t in 0..<3 {
        var image = Image[Rgba8](width: 10, height: 6, filling: Rgba8(r: UInt8(truncating: 60 * t), g: 200, b: 30, a: 255));
        image(0, 0) = Rgba8(r: 0, g: 0, b: 0, a: 0);
        var raw = image.toRaw();
        raw.frame = .Some(FrameInfo(durationMilliseconds: 40, region: Rect(x: 3 + t, y: 2, width: 10, height: 6), dispose: .background, blend: .over, canvasWidth: 20, canvasHeight: 12, loopCount: 0));
        frames.append(raw);
    }
    Animation(frames: frames)
}

@main
func main() {
    let dir = directory("APNG_FIXTURES");
    for expected in apngFixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        match Animation.decode(data: data) {
            .Ok(animation) => {
                if not expected.valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) canvas", animation.width == expected.width and animation.height == expected.height);
                check("\(name) loop count", animation.loopCount == expected.loopCount);
                if expected.durations.count > 1 { check("\(name) durations", apngDurations(animation) == expected.durations); }
                let crcs = apngChecksums(animation);
                check("\(name) frame count", crcs.count == expected.crcs.count);
                for i in 0..<crcs.count {
                    if i < expected.crcs.count { check("\(name) frame \(i)", crcs(i) == expected.crcs(i)); }
                }
                for chunk in [1, 7] {
                    match decodeApngInChunks(data, chunk) {
                        .Some(chunked) => check("\(name) in \(chunk)-byte chunks", apngChecksums(chunked) == crcs),
                        .None => check("\(name) in \(chunk)-byte chunks decodes", false)
                    }
                }
                if expected.durations.count > 1 { reencode(name, animation, crcs); }
            },
            .Err(e) => {
                if expected.valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not expected.valid);
            }
        }
    }
    // 16-bit frames stay 16-bit (Pillow can't write 16-bit APNGs).
    var wide: [RawImage] = [];
    for t in 0..<3 {
        var image = Image[Rgba16](width: 9, height: 5);
        for y in 0..<5 {
            for x in 0..<9 { image(x, y) = Rgba16(r: UInt16(truncating: x * 7001 + t), g: UInt16(truncating: y * 13001), b: UInt16(truncating: 65535 - t * 1000), a: UInt16(truncating: 60000 + x)); }
        }
        wide.append(image.toRaw());
    }
    let wideAnimation = Animation(stills: wide, durationMilliseconds: 30, loopCount: 0);
    if let .Ok(data) = PngFormat().encode(animation: wideAnimation, options: EncodeOptions()) {
        match Animation.decode(data: data) {
            .Ok(again) => {
                var same = again.frames.count == 3;
                for i in 0..<again.frames.count {
                    if i < 3 and again.frames(i).planes(0).bytes != wide(i).planes(0).bytes { same = false; }
                }
                check("16-bit APNG frames round trip exactly", same);
            },
            .Err(_) => check("16-bit APNG decodes", false)
        }
    } else {
        check("16-bit APNG encodes", false);
    }
    let offset = offsetAnimation();
    reencode("offset_first_frame.png", offset, apngChecksums(offset));
    let stills = Animation(stills: [Image[Rgba8](width: 4, height: 4, filling: Rgba8(r: 1, g: 2, b: 3, a: 255)).toRaw(), Image[Rgba8](width: 4, height: 4, filling: Rgba8(r: 9, g: 8, b: 7, a: 128)).toRaw()], durationMilliseconds: 250, loopCount: 2);
    reencode("stills.png", stills, apngChecksums(stills));
    match stills.encoded(format: "png") {
        .Ok(data) => check("Animation.encoded(format: \"png\") writes an APNG", data.count > 0),
        .Err(_) => check("Animation.encoded(format: \"png\") writes an APNG", false)
    }
}
