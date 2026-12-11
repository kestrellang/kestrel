// Decodes every ICO fixture, whole and fed 1 and 7 bytes at a time, and
// checks each entry against Pillow (see make_ico_fixtures.py). Corrupt
// files must fail.

module images_tests

import std.files.(Path, File)
import images.(RawImage, IcoFormat, ImageFormat, DecodeOptions, CollectingSink, ImageSink, ImageDecoder, Rgba8, ConversionOptions)

/// Width, height and RGBA checksum of each image.
func summaries(images: Array[RawImage]) -> Array[(Int64, Int64, Int64)] {
    var out: [(Int64, Int64, Int64)] = [];
    for raw in images { out.append((raw.width, raw.height, rgba8Checksum(raw))); }
    out
}

func decodeIcoInChunks(data: Array[UInt8], chunkSize: Int64) -> Array[RawImage]? {
    var decoder = IcoFormat().makeDecoder(DecodeOptions());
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
    .Some(collected.images)
}

func sameSummaries(a: Array[(Int64, Int64, Int64)], b: Array[(Int64, Int64, Int64)]) -> Bool {
    if a.count != b.count { return false; }
    for i in 0..<a.count {
        if a(i).0 != b(i).0 or a(i).1 != b(i).1 or a(i).2 != b(i).2 { return false; }
    }
    true
}

@main
func main() {
    let dir = directory("ICO_FIXTURES");
    for expected in icoFixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        match RawImage.decodeAll(data: data) {
            .Ok(images) => {
                if not expected.valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) entries", sameSummaries(summaries(images), expected.entries));
            },
            .Err(e) => {
                if expected.valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not expected.valid);
            }
        }
        if not expected.valid { continue; }
        // decode gives the largest entry.
        match RawImage.decode(data: data) {
            .Ok(raw) => check("\(name) decode picks the largest", raw.width == expected.entries(0).0 and rgba8Checksum(raw) == expected.entries(0).2),
            .Err(_) => check("\(name) decode", false)
        }
        for chunk in [1, 7] {
            match decodeIcoInChunks(data, chunk) {
                .Some(images) => check("\(name) in \(chunk)-byte chunks", sameSummaries(summaries(images), expected.entries)),
                .None => check("\(name) in \(chunk)-byte chunks decodes", false)
            }
        }
    }
}
