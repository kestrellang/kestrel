// Decodes every PSD fixture and checks its layout, alpha mode and pixels
// against expected.ks (see make_fixtures.py), whole and in 7-byte pieces.
// Corrupt and unsupported files must fail. Then checks the metadata the
// decoder reads from image resources.

module images_psd_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, AlphaMode, ColorInfo)
import images.psd.(PsdFormat)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(PsdFormat());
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

func pieces(data: Array[UInt8], size: Int64) -> Array[RawImage]? {
    var decoder = PsdFormat().makeDecoder(DecodeOptions());
    var sink: any ImageSink = CollectingSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + size;
        if end > data.count { end = data.count; }
        var piece: [UInt8] = [];
        for i in start..<end { piece.append(data(i)); }
        if let .Err(_) = decoder.write(piece, into: sink) { return .None; }
        start = end;
    }
    if let .Err(_) = decoder.finish(into: sink) { return .None; }
    guard let .Some(collected) = sink as? CollectingSink else { return .None; }
    .Some(collected.images)
}

func alphaName(mode: AlphaMode) -> String {
    if mode == .straight { return "straight"; }
    if mode == .premultiplied { return "premultiplied"; }
    "none"
}

func read(dir: String, name: String) -> Array[UInt8] {
    guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
        check("\(name) readable", false);
        return [];
    }
    data
}

func checkMetadata(dir: String) {
    let data = read(dir, "metadata.psd");
    guard let .Ok(image) = RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) else {
        check("metadata.psd decodes", false);
        return;
    }
    let meta = image.metadata;
    var icc: Int64 = 0;
    if let .Some(profile) = meta.iccProfile { icc = profile.count; }
    check("metadata.psd ICC profile", icc == 300);
    var xmp = "";
    if let .Some(text) = meta.xmp { xmp = text; }
    check("metadata.psd XMP", xmp == "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>");
    var exif: Int64 = 0;
    if let .Some(bytes) = meta.exif { exif = bytes.count; }
    check("metadata.psd EXIF", exif == 8);
    var resolution = (0, 0);
    if let .Some(r) = meta.dotsPerMeter { resolution = r; }
    if resolution.0 != 11811 or resolution.1 != 11811 { print("  metadata.psd: \(resolution.0) x \(resolution.1) dots per metre\n"); }
    check("metadata.psd resolution", resolution.0 == 11811 and resolution.1 == 11811);
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("PSD_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        let data = read(dir, name);
        if data.isEmpty { continue; }
        let valid = expected.layout != "";
        if valid { check("\(name) is recognized", PsdFormat().matches(data)); }
        match RawImage.decode(data: data, options: DecodeOptions(), formats: formats()) {
            .Ok(image) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) size", image.width == fixtureWidth and image.height == fixtureHeight);
                if image.layout.description != expected.layout { print("  \(name): got \(image.layout.description), want \(expected.layout)\n"); }
                check("\(name) layout", image.layout.description == expected.layout);
                check("\(name) alpha", alphaName(image.alpha) == expected.alpha);
                check("\(name) pixels", Int64(from: Crc32.checksum(packed(image))) == expected.crc);
                if image.layout.sample.isFloat { check("\(name) is linear", image.color == ColorInfo.linearSrgb); }
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == 1 and packed(chunked(0)) == packed(image));
                } else {
                    check("\(name) in 7-byte pieces decodes", false);
                }
            },
            .Err(e) => {
                if valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not valid);
            }
        }
    }
    checkMetadata(dir);
    check("PSD can't encode", not PsdFormat().canEncode(.rgba8));
    let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10];
    check("PNG header is not PSD", not PsdFormat().matches(png));
}
