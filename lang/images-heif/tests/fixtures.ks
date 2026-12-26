// Probes every AVIF and HEIC fixture and checks what it reports against
// expected.ks (see make_fixtures.py): size, layout, alpha, orientation,
// colour and metadata, whole and fed 7 bytes at a time. Decoding pixels
// must fail as unsupported, and corrupt files must fail to probe.

module images_heif_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, ImageInfo, InfoSink, Formats, DecodeOptions, ImageSink, ImageDecoder, ImageFormat, AlphaMode, ImageError)
import images.heif.(AvifFormat, HeicFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(AvifFormat());
    all.add(HeicFormat());
    all
}

func alphaName(mode: AlphaMode) -> String {
    if mode == .straight { return "straight"; }
    if mode == .premultiplied { return "premultiplied"; }
    "none"
}

func crcOf(bytes: Array[UInt8]?) -> Int64 {
    guard let .Some(b) = bytes else { return -1; }
    Int64(from: Crc32.checksum(b))
}

/// Probes `data` fed to the matching decoder `size` bytes at a time.
func probeInPieces(data: Array[UInt8], size: Int64) -> Array[ImageInfo] throws ImageError {
    guard let .Some(format) = formats().detect(data) else { throw ImageError(kind: .unknownFormat, format: "", message: "not detected"); }
    var decoder = format.makeDecoder(DecodeOptions());
    var sink: any ImageSink = InfoSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + size;
        if end > data.count { end = data.count; }
        var piece: [UInt8] = [];
        for i in start..<end { piece.append(data(i)); }
        let _ = try decoder.write(piece, into: sink);
        start = end;
    }
    try decoder.finish(into: sink);
    guard let .Some(collected) = sink as? InfoSink else { throw ImageError(kind: .corrupt, format: "", message: "lost the sink"); }
    collected.infos
}

func checkInfo(name: String, info: ImageInfo, expected: Expected) {
    check("\(name) size", info.width == expected.width and info.height == expected.height);
    let layout = info.planes(0).layout.description;
    if layout != expected.layout { print("  \(name): layout \(layout), want \(expected.layout)\n"); }
    check("\(name) layout", layout == expected.layout);
    check("\(name) alpha", alphaName(info.alpha) == expected.alpha);
    if info.orientation.exifValue != expected.orientation { print("  \(name): orientation \(info.orientation.exifValue), want \(expected.orientation)\n"); }
    check("\(name) orientation", info.orientation.exifValue == expected.orientation);
    check("\(name) color", info.color.primaries == expected.primaries and info.color.transfer == expected.transfer);
    check("\(name) ICC", crcOf(info.metadata.iccProfile) == expected.icc);
    check("\(name) EXIF", crcOf(info.metadata.exif) == expected.exif);
    var xmp: Array[UInt8]? = .None;
    if let .Some(text) = info.metadata.xmp {
        var bytes: [UInt8] = [];
        for b in text.bytes { bytes.append(b); }
        xmp = .Some(bytes);
    }
    check("\(name) XMP", crcOf(xmp) == expected.xmp);
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("HEIF_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.layout != "";
        if valid {
            let isAvif = name.ends(with: ".avif");
            check("\(name) is recognized", AvifFormat().matches(data) == isAvif and HeicFormat().matches(data) == not isAvif);
        }
        match ImageInfo.probe(data: data, formats: formats()) {
            .Ok(infos) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) has one image", infos.count == 1);
                checkInfo(name, infos(0), expected);
                match probeInPieces(data, 7) {
                    .Ok(pieces) => {
                        check("\(name) in 7-byte pieces", pieces.count == 1);
                        if pieces.count == 1 { checkInfo("\(name) in pieces", pieces(0), expected); }
                    },
                    .Err(e) => check("\(name) in 7-byte pieces probes", false)
                };
                match RawImage.decode(data: data, formats: formats()) {
                    .Ok(_) => check("\(name) pixels are unsupported", false),
                    .Err(e) => check("\(name) pixels are unsupported", e.kind == .unsupported)
                };
            },
            .Err(e) => {
                if valid { print("  \(name): \(e.description)\n"); }
                check("\(name) probes", not valid);
            }
        }
    }
    let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0, 0, 0, 0, 0];
    check("PNG header is not AVIF or HEIC", not AvifFormat().matches(png) and not HeicFormat().matches(png));
    check("AVIF can't encode", not AvifFormat().canEncode(.rgb8));
}
