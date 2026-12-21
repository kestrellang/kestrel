// Decodes every fixture as an animation, whole and fed 1 and 7 bytes at a
// time, and checks each composited frame against Pillow's (see
// make_fixtures.py). Corrupt files must fail, and lossy files must fail as unsupported.

module images_webp_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, ImageFormat, Formats, DecodeOptions, CollectingSink, ImageSink, ImageDecoder, Animation, ImageErrorKind)
import images.webp.(WebpFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func directory(variable: String) -> String {
    match Environment.variable(variable) {
        .Some(dir) => "\(dir)/",
        .None => "./"
    }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(WebpFormat());
    all
}

/// Decodes every frame of `data` fed in `chunkSize`-byte pieces.
func decodeInChunks(data: Array[UInt8], chunkSize: Int64) -> Animation? {
    var decoder = WebpFormat().makeDecoder(DecodeOptions());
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

/// CRC-32 of each composited frame.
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

func checkMetadata(dir: String) {
    guard let .Ok(raw) = RawImage.load(path: dir + "metadata.webp", formats: formats()) else {
        check("metadata.webp loads", false);
        return;
    }
    check("metadata orientation", raw.orientation.exifValue == 6);
    var icc = false;
    if let .Some(profile) = raw.metadata.iccProfile { icc = profile.count == 1024 and profile(300) == 44; }
    check("metadata ICC profile", icc);
    match Image[Rgba8].load(path: dir + "metadata.webp", formats: formats()) {
        .Ok(image) => check("load applies orientation", image.width == 24 and image.height == 40),
        .Err(_) => check("Image load", false)
    }
}

@main
func main() {
    let dir = directory("WEBP_FIXTURES");
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        match Animation.decode(data: data, formats: formats()) {
            .Ok(animation) => {
                if not expected.valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) canvas", animation.width == expected.width and animation.height == expected.height);
                check("\(name) loop count", animation.loopCount == expected.loopCount);
                var durations: [Int64] = [];
                for frame in animation.frames {
                    if let .Some(info) = frame.frame { durations.append(info.durationMilliseconds); }
                }
                check("\(name) durations", durations == expected.durations);
                let crcs = frameChecksums(animation);
                check("\(name) frame count", crcs.count == expected.crcs.count);
                for i in 0..<crcs.count {
                    if i < expected.crcs.count { check("\(name) frame \(i)", crcs(i) == expected.crcs(i)); }
                }
            },
            .Err(e) => {
                if expected.valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not expected.valid);
                if expected.unsupported { check("\(name) is reported unsupported", e.kind == .unsupported); }
            }
        }
        if expected.valid {
            for chunk in [1, 7] {
                match decodeInChunks(data, chunk) {
                    .Some(animation) => check("\(name) in \(chunk)-byte chunks", frameChecksums(animation) == expected.crcs),
                    .None => check("\(name) in \(chunk)-byte chunks decodes", false)
                }
            }
            // The first image alone, as the load helpers return it (not
            // turned upright, since Pillow doesn't).
            var upright = DecodeOptions();
            upright.applyOrientation = false;
            match Image[Rgba8].decode(data: data, options: upright, formats: formats()) {
                .Ok(image) => check("\(name) first frame alone", Int64(from: Crc32.checksum(image.bytes)) == expected.crcs(0)),
                .Err(_) => check("\(name) first frame alone decodes", false)
            }
        }
    }
    checkMetadata(dir);
}
