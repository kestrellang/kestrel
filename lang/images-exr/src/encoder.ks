module images.exr

import deflate.(Zlib, CompressionLevel)
import images.(RawImage, AlphaMode, floatToHalf)

func appendInt32(mutating out: Array[UInt8], v: Int64) {
    for k in 0..<4 { out.append(UInt8(truncating: v >> (8 * k))); }
}

func appendText(mutating out: Array[UInt8], text: String) {
    for b in text.bytes { out.append(b); }
    out.append(0);
}

/// name, type, size, then the value.
func appendAttribute(mutating out: Array[UInt8], name: String, typeName: String, value: Array[UInt8]) {
    appendText(out, name);
    appendText(out, typeName);
    appendInt32(out, value.count);
    out.append(contentsOf: value);
}

func float32Bytes(value: Float32) -> Array[UInt8] {
    var out: [UInt8] = [];
    appendInt32(out, Int64(from: value.bitPattern));
    out
}

func floatAt(bytes: Array[UInt8], at: Int64) -> Float32 {
    Float32(bitPattern: UInt32(truncating: readUInt32(bytes, at)))
}

/// One scanline image: channels sorted by name (A, B, G, R or A, Y), one
/// chunk per 1 or 16 lines, alpha premultiplied as EXR expects.
func encodeExr(image: RawImage, compression: ExrCompression, pixelType: ExrPixelType) -> Array[UInt8] {
    let plane = image.planes(0);
    let width = image.width;
    let height = image.height;
    let channels = plane.layout.channels.count;
    // Channel names in file order and the component each comes from.
    var names: [String] = ["Y"];
    var components: [Int64] = [0];
    if channels == 2 {
        names = ["A", "Y"];
        components = [1, 0];
    }
    if channels == 3 {
        names = ["B", "G", "R"];
        components = [2, 1, 0];
    }
    if channels == 4 {
        names = ["A", "B", "G", "R"];
        components = [3, 2, 1, 0];
    }
    let half = match pixelType {
        .half => true,
        .float => false
    };
    let code = match compression {
        .none => 0,
        .rle => 1,
        .zips => 2,
        .zip => 3
    };
    let lines = linesPerChunk(code);
    let premultiply = image.alpha == .straight and plane.layout.channels.hasAlpha;

    var out: [UInt8] = [118, 47, 49, 1, 2, 0, 0, 0];
    var list: [UInt8] = [];
    for name in names {
        appendText(list, name);
        var pixelCode: Int64 = 2;
        if half { pixelCode = 1; }
        appendInt32(list, pixelCode);
        appendInt32(list, 0);
        appendInt32(list, 1);
        appendInt32(list, 1);
    }
    list.append(0);
    appendAttribute(out, "channels", "chlist", list);
    let codeByte: [UInt8] = [UInt8(truncating: code)];
    appendAttribute(out, "compression", "compression", codeByte);
    var window: [UInt8] = [];
    appendInt32(window, 0);
    appendInt32(window, 0);
    appendInt32(window, width - 1);
    appendInt32(window, height - 1);
    appendAttribute(out, "dataWindow", "box2i", window);
    appendAttribute(out, "displayWindow", "box2i", window);
    let increasing: [UInt8] = [0];
    appendAttribute(out, "lineOrder", "lineOrder", increasing);
    let one: Float32 = 1.0;
    let zero: Float32 = 0.0;
    appendAttribute(out, "pixelAspectRatio", "float", float32Bytes(one));
    var center = float32Bytes(zero);
    center.append(contentsOf: float32Bytes(zero));
    appendAttribute(out, "screenWindowCenter", "v2f", center);
    appendAttribute(out, "screenWindowWidth", "float", float32Bytes(one));
    out.append(0);

    // The offset table, filled in as chunks are written.
    let chunks = (height + lines - 1) / lines;
    let table = out.count;
    for _ in 0..<(chunks * 8) { out.append(0); }
    for chunk in 0..<chunks {
        let y0 = chunk * lines;
        var y1 = y0 + lines;
        if y1 > height { y1 = height; }
        var raw: [UInt8] = [];
        for y in y0..<y1 {
            let start = y * plane.strideBytes;
            for c in 0..<names.count {
                let component = components(c);
                for x in 0..<width {
                    let p = start + x * channels * 4;
                    var value = floatAt(plane.bytes, p + component * 4);
                    if premultiply and component < channels - 1 { value = value * floatAt(plane.bytes, p + (channels - 1) * 4); }
                    if half {
                        let bits = Int64(from: floatToHalf(value));
                        raw.append(UInt8(truncating: bits));
                        raw.append(UInt8(truncating: bits >> 8));
                    } else {
                        appendInt32(raw, Int64(from: value.bitPattern));
                    }
                }
            }
        }
        var stored = raw;
        if code != 0 {
            let predicted = deconstruct(raw);
            var packed: [UInt8] = [];
            if code == 1 { appendRle(packed, predicted); } else { packed = Zlib.compress(predicted.asSlice(), level: CompressionLevel(4)); }
            // zlib level 4: within 1% of level 6 on renders, in about half the time.
            // Chunks that don't shrink are stored as they are.
            if packed.count < raw.count { stored = packed; }
        }
        let offset = out.count;
        for k in 0..<8 { out(table + chunk * 8 + k) = UInt8(truncating: offset >> (8 * k)); }
        appendInt32(out, y0);
        appendInt32(out, stored.count);
        out.append(contentsOf: stored);
    }
    out
}
