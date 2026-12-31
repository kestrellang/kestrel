// Decodes every TIFF fixture and checks each page's layout and pixels
// against the source pixels (see make_fixtures.py), whole and in 7-byte
// pieces. Corrupt files must fail. Then re-encodes each page, plus every
// layout the encoder takes, and checks the result decodes to the same
// pixels. When TIFF_OUT is set, the encoded files are written there with
// the source pixels, for check_encoded_with_python.py.

module images_tiff_tests

import std.files.(Path, File)
import std.system.(Environment)
import deflate.(Crc32)
import images.(RawImage, Formats, DecodeOptions, EncodeOptions, CollectingSink, ImageSink, ImageDecoder, ImageFormat, PixelLayout, ChannelOrder, SampleType, Plane, ColorInfo, AlphaMode)
import images.tiff.(TiffFormat, TiffCompression)

func check(name: String, ok: Bool) {
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

func formats() -> Formats {
    var all = Formats.standard;
    all.add(TiffFormat());
    all
}

func upright() -> DecodeOptions {
    var options = DecodeOptions();
    options.applyOrientation = false;
    options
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
    var decoder = TiffFormat().makeDecoder(upright());
    var sink: any ImageSink = CollectingSink();
    var start: Int64 = 0;
    while start < data.count {
        var end = start + size;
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

func keep(name: String, data: Array[UInt8], image: RawImage) {
    guard let .Some(dir) = Environment.variable("TIFF_OUT") else { return; }
    let _ = File.writeBytes(Path("\(dir)/\(name)"), data.asSlice());
    let _ = File.writeBytes(Path("\(dir)/\(name).\(image.layout.description).raw"), packed(image).asSlice());
}

/// Encodes `image` both ways and checks it decodes to the same pixels.
func roundTrip(name: String, image: RawImage) {
    for compression in [TiffCompression.none, TiffCompression.deflate] {
        let label = match compression {
            .none => "none",
            .deflate => "deflate"
        };
        guard let .Ok(data) = TiffFormat(compression: compression).encode(image, EncodeOptions()) else {
            check("\(name) encodes (\(label))", false);
            continue;
        }
        match RawImage.decode(data: data, options: upright(), formats: formats()) {
            .Ok(again) => {
                check("\(name) round trips (\(label))", again.layout == image.layout and packed(again) == packed(image) and again.alpha == image.alpha);
                keep("\(name)_\(label).tif", data, image);
            },
            .Err(e) => {
                print("  \(name) (\(label)): \(e.description)\n");
                check("\(name) re-encoded decodes (\(label))", false);
            }
        }
    }
}

/// A synthetic image in `layout`.
func synthetic(layout: PixelLayout) -> RawImage {
    var image = RawImage(width: 23, height: 9, layout: layout);
    var bytes = image.planes(0).bytes;
    for i in 0..<bytes.count { bytes(i) = UInt8(truncating: i * 7 + (i / 5) * 3); }
    if layout.sample.isFloat {
        // Finite floats: small integers over 8.
        for i in 0..<(bytes.count / 4) {
            let value: Float32 = Float32(rounding: Float64(rounding: i % 97) / 8.0);
            let bits = Int64(from: value.bitPattern);
            for k in 0..<4 { bytes(i * 4 + k) = UInt8(truncating: bits >> (8 * k)); }
        }
    }
    image.planes(0).bytes = bytes;
    image
}

@main
func main() {
    var dir = "./";
    if let .Some(d) = Environment.variable("TIFF_FIXTURES") { dir = "\(d)/"; }
    for expected in fixtures() {
        let name = expected.name;
        guard let .Ok(data) = File.readBytes(Path(dir + name)) else {
            check("\(name) readable", false);
            continue;
        }
        let valid = expected.pages.count > 0;
        match RawImage.decodeAll(data: data, options: upright(), formats: formats()) {
            .Ok(pages) => {
                if not valid {
                    check("\(name) is rejected", false);
                    continue;
                }
                check("\(name) page count", pages.count == expected.pages.count);
                for i in 0..<pages.count {
                    if i >= expected.pages.count { break; }
                    let page = pages(i);
                    let want = expected.pages(i);
                    check("\(name) page \(i) size", page.width == expected.width and page.height == expected.height);
                    if page.layout.description != want.layout { print("  \(name) page \(i): got \(page.layout.description), want \(want.layout)\n"); }
                    check("\(name) page \(i) layout", page.layout.description == want.layout);
                    check("\(name) page \(i) pixels", Int64(from: Crc32.checksum(packed(page))) == want.crc);
                    if TiffFormat().canEncode(page.layout) { roundTrip("\(name)_page\(i)", page); }
                }
                if let .Some(chunked) = pieces(data, 7) {
                    check("\(name) in 7-byte pieces", chunked.count == pages.count and packed(chunked(0)) == packed(pages(0)));
                } else {
                    check("\(name) in 7-byte pieces decodes", false);
                }
                if name == "oriented.tif" { check("oriented.tif keeps its orientation", pages(0).orientation.exifValue == 6); }
                if name == "metadata.tif" {
                    let metadata = pages(0).metadata;
                    var icc = false;
                    if let .Some(profile) = metadata.iccProfile { icc = String(fromUtf8Lossy: profile) == "fake ICC profile bytes"; }
                    check("metadata.tif ICC profile", icc);
                    var dpi = false;
                    if let .Some(dpm) = metadata.dotsPerMeter { dpi = dpm.0 == 11811 and dpm.1 == 11811; }
                    check("metadata.tif resolution", dpi);
                }
            },
            .Err(e) => {
                if valid { print("  \(name): \(e.description)\n"); }
                check("\(name) decodes", not valid);
            }
        }
    }
    let layouts: [PixelLayout] = [.gray8, .grayAlpha8, .rgb8, .rgba8, .gray16, .grayAlpha16, .rgb16, .rgba16, .cmyk8, PixelLayout(channels: .gray, sample: .float32), PixelLayout(channels: .rgb, sample: .float32), .rgbaF32];
    for layout in layouts { roundTrip("synthetic_\(layout.description)", synthetic(layout)); }
    var premultiplied = synthetic(.rgba8);
    premultiplied.alpha = .premultiplied;
    roundTrip("synthetic_premultiplied", premultiplied);
}
