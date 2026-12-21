// Encodes each PNG in encode/ with JpegFormat and checks the bytes match
// the JPEG Pillow wrote (see make_encode_fixtures.py), then that the
// result decodes. Set JPEG_DUMP to a directory to write each output.

module images_jpeg_tests

import std.files.(Path, File)
import std.system.(Environment)
import images.(RawImage, Formats, EncodeOptions, ImageFormat, ConversionOptions)
import images.jpeg.(JpegFormat, ChromaSubsampling)

func encodeDirectory(variable: String) -> String {
    match Environment.variable(variable) {
        .Some(dir) => "\(dir)/",
        .None => "./"
    }
}

func report(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

@main
func main() -> Int64 {
    let dir = encodeDirectory("JPEG_ENCODE_FIXTURES");
    var formats = Formats.standard;
    formats.add(JpegFormat());
    for c in encodeCases() {
        guard let .Ok(source) = RawImage.load(path: dir + c.name + ".png", formats: formats) else {
            report("\(c.name) source loads", false);
            continue;
        }
        guard let .Ok(expected) = File.readBytes(Path(dir + c.name + ".jpg")) else {
            report("\(c.name) expected loads", false);
            continue;
        }
        let format = JpegFormat(quality: c.quality, subsampling: c.subsampling, progressive: c.progressive, optimizeHuffman: c.optimize);
        var layout = format.preferredLayout(for: source.layout);
        guard let .Ok(converted) = source.converted(layout: layout, options: ConversionOptions()) else {
            report("\(c.name) converts", false);
            continue;
        }
        var options = EncodeOptions();
        options.keepMetadata = false;
        match format.encode(converted, options) {
            .Ok(bytes) => {
                report("\(c.name) matches Pillow", bytes == expected);
                if let .Some(dump) = Environment.variable("JPEG_DUMP") { let _ = File.writeBytes(Path("\(dump)/\(c.name).jpg"), bytes.asSlice()); }
                let decoded = RawImage.decode(data: bytes, formats: formats);
                var ok = false;
                if let .Ok(image) = decoded { ok = image.width == source.width and image.height == source.height; }
                report("\(c.name) decodes", ok);
            },
            .Err(_) => report("\(c.name) encodes", false)
        };
    }
    0
}
