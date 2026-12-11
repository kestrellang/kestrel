// Decodes every fixture as an animation, whole and fed 1 and 7 bytes at a
// time, and checks each composited frame against Pillow's (see
// make_fixtures.py). Corrupt files must fail.

module images_gif_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, ImageFormat, Formats, DecodeOptions, CollectingSink, ImageSink, ImageDecoder, Animation)
import images.gif.(GifFormat)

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
    all.add(GifFormat());
    all
}

/// Decodes every frame of `data` fed in `chunkSize`-byte pieces.
func decodeInChunks(data: Array[UInt8], chunkSize: Int64) -> Animation? {
    var decoder = GifFormat().makeDecoder(DecodeOptions());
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

@main
func main() {
    let dir = directory("GIF_FIXTURES");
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
                // Pillow reports the stored repeat count; no extension plays once.
                var loops = expected.loopCount + 1;
                if expected.loopCount == 0 { loops = 0; }
                if expected.loopCount < 0 { loops = 1; }
                check("\(name) loop count", animation.loopCount == loops);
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
}
