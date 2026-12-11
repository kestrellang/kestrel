// Decodes every fixture whole and fed 1 and 7 bytes at a time, and checks
// the samples against Pillow's (see make_fixtures.py). Corrupt files must
// fail. Set JPEG_DUMP to a directory to write each decoded image there as
// raw samples, for comparing a mismatch with Pillow.

module images_jpeg_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Image, Rgba8, ImageFormat, Formats, DecodeOptions, CollectingSink, ImageSink, ImageDecoder, Orientation)
import images.jpeg.(JpegFormat)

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
    all.add(JpegFormat());
    all
}

func samplesChecksum(raw: RawImage) -> Int64 { Int64(from: Crc32.checksum(raw.planes(0).bytes)) }

/// Decodes `data` fed in `chunkSize`-byte pieces.
func decodeInChunks(data: Array[UInt8], chunkSize: Int64) -> RawImage? {
    var decoder = JpegFormat().makeDecoder(DecodeOptions());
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
    if collected.images.count != 1 { return .None; }
    .Some(collected.images(0))
}

func checkMetadata(dir: String) {
    guard let .Ok(raw) = RawImage.load(path: dir + "metadata.jpg", formats: formats()) else {
        check("metadata.jpg loads", false);
        return;
    }
    check("metadata orientation", raw.orientation.exifValue == 6);
    var iccOk = false;
    if let .Some(icc) = raw.metadata.iccProfile {
        iccOk = icc.count == 76800;
        for i in 0..<icc.count {
            if Int64(from: icc(i)) != i % 256 { iccOk = false; }
        }
    }
    check("metadata ICC profile joined from several segments", iccOk);
    var comment = false;
    for (key, value) in raw.metadata.text {
        if key == "comment" and value == "made by make_fixtures" { comment = true; }
    }
    check("metadata comment", comment);
    var density = false;
    if let .Some((x, y)) = raw.metadata.dotsPerMeter { density = x == 11811 and y == 11811; }
    check("metadata density", density);
    // The load helper applies orientation 6: 40×24 stands up as 24×40.
    match Image[Rgba8].load(path: dir + "metadata.jpg", formats: formats()) {
        .Ok(image) => check("load applies orientation", image.width == 24 and image.height == 40),
        .Err(_) => check("Image load", false)
    }
}

@main
func main() {
    let dir = directory("JPEG_FIXTURES");
    let dump = Environment.variable("JPEG_DUMP");
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        match RawImage.decode(data: data, formats: formats()) {
            .Ok(raw) => {
                if not expected.valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                if let .Some(out) = dump {
                    let _ = File.writeBytes(Path("\(out)/\(name).raw"), raw.planes(0).bytes.asSlice());
                }
                check("\(name) size", raw.width == expected.width and raw.height == expected.height);
                check("\(name) layout", raw.layout.description == expected.layout);
                check("\(name) samples", samplesChecksum(raw) == expected.crc);
            },
            .Err(e) => {
                if expected.valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not expected.valid);
            }
        }
        if expected.valid {
            for chunk in [1, 7] {
                match decodeInChunks(data, chunk) {
                    .Some(raw) => check("\(name) in \(chunk)-byte chunks", samplesChecksum(raw) == expected.crc),
                    .None => check("\(name) in \(chunk)-byte chunks decodes", false)
                }
            }
        }
    }
    checkMetadata(dir);
}
