module images.gif

import images.(Image, Rgba8, IndexedImage, RawImage, EncodeOptions, ImageError, ConversionOptions, FrameDispose)

// The GIF writer: GIF89a with a global color table taken from the first
// frame, local tables for frames whose palette differs, a NETSCAPE2.0
// loop extension for animations and a graphic control extension wherever
// a frame has a delay, a disposal or transparency.

/// Writes `frames` as one GIF. Frames without `FrameInfo` cover the canvas
/// from its top left corner.
func encodeGif(frames: Array[RawImage], width: Int64, height: Int64, loopCount: Int64, animated: Bool, format: GifFormat, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
    if frames.count == 0 { return .Err(gifEncodeError("no frames to write")); }
    if width < 1 or height < 1 or width > 65535 or height > 65535 {
        return .Err(gifEncodeError("GIF canvases are 1 to 65535 pixels on a side"));
    }
    var indexed: [IndexedImage] = [];
    for frame in frames {
        let image = try frame.converted[Rgba8](options: ConversionOptions());
        if image.width > 65535 or image.height > 65535 { return .Err(gifEncodeError("a frame is larger than 65535 pixels")); }
        indexed.append(IndexedImage(quantizing: image, maxColors: format.maxColors, dither: format.dither));
    }
    var out: [UInt8] = [71, 73, 70, 56, 57, 97];
    let global = paddedPalette(indexed(0).palette);
    putUInt16(out, width);
    putUInt16(out, height);
    out.append(UInt8(truncating: 0x80 | ((paletteBits(global) - 1) << 4) | (paletteBits(global) - 1)));
    out.append(0);
    out.append(0);
    out.append(contentsOf: global);
    if animated and loopCount != 1 {
        // GIF stores repeats after the first play; 0 is forever.
        var repeats: Int64 = 0;
        if loopCount > 1 { repeats = loopCount - 1; }
        if repeats > 65535 { repeats = 65535; }
        let header: [UInt8] = [0x21, 0xFF, 11];
        out.append(contentsOf: header);
        for b in "NETSCAPE2.0".bytes { out.append(b); }
        out.append(3);
        out.append(1);
        putUInt16(out, repeats);
        out.append(0);
    }
    if options.keepMetadata { writeComments(out, frames(0)); }
    for i in 0..<frames.count {
        writeFrame(out, frames(i), indexed(i), global, animated);
    }
    out.append(0x3B);
    .Ok(out)
}

func gifEncodeError(message: String) -> ImageError { ImageError(kind: .unsupported, format: "gif", message: message) }

func putUInt16(mutating out: Array[UInt8], value: Int64) {
    out.append(UInt8(truncating: value));
    out.append(UInt8(truncating: value >> 8));
}

/// Bits per index for a palette of RGB triples: 1 to 8.
func paletteBits(palette: Array[UInt8]) -> Int64 {
    var bits: Int64 = 1;
    while (1 << bits) * 3 < palette.count { bits = bits + 1; }
    bits
}

/// The palette with black entries up to the next power of two, as color
/// tables must be.
func paddedPalette(palette: Array[UInt8]) -> Array[UInt8] {
    var out = palette;
    let entries = 1 << paletteBits(palette);
    while out.count < entries * 3 { out.append(0); }
    out
}

/// Comment extensions for the image's "comment" text entries.
func writeComments(mutating out: Array[UInt8], image: RawImage) {
    for (key, value) in image.metadata.text {
        if key != "comment" { continue; }
        out.append(0x21);
        out.append(0xFE);
        var text: [UInt8] = [];
        for b in value.bytes { text.append(b); }
        writeSubBlocks(out, text);
    }
}

/// `data` in sub-blocks of up to 255 bytes, then the zero terminator.
func writeSubBlocks(mutating out: Array[UInt8], data: Array[UInt8]) {
    var at: Int64 = 0;
    while at < data.count {
        var size = data.count - at;
        if size > 255 { size = 255; }
        out.append(UInt8(truncating: size));
        for i in 0..<size { out.append(data(at + i)); }
        at = at + size;
    }
    out.append(0);
}

/// One frame: graphic control extension, image descriptor, local color
/// table when its palette isn't the global one, and LZW data.
func writeFrame(mutating out: Array[UInt8], frame: RawImage, indexed: IndexedImage, global: Array[UInt8], animated: Bool) {
    var left: Int64 = 0;
    var top: Int64 = 0;
    var delay: Int64 = 0;
    var disposal: Int64 = 0;
    if let .Some(info) = frame.frame {
        left = info.region.x;
        top = info.region.y;
        delay = (info.durationMilliseconds + 5) / 10;
        if delay > 65535 { delay = 65535; }
        disposal = 1;
        if info.dispose == .background { disposal = 2; }
        if info.dispose == .previous { disposal = 3; }
    }
    if animated or indexed.transparentIndex >= 0 {
        var flags = disposal << 2;
        var transparent: Int64 = 0;
        if indexed.transparentIndex >= 0 {
            flags = flags | 1;
            transparent = indexed.transparentIndex;
        }
        let control: [UInt8] = [0x21, 0xF9, 4, UInt8(truncating: flags)];
        out.append(contentsOf: control);
        putUInt16(out, delay);
        out.append(UInt8(truncating: transparent));
        out.append(0);
    }
    let palette = paddedPalette(indexed.palette);
    let local = palette != global;
    out.append(0x2C);
    putUInt16(out, left);
    putUInt16(out, top);
    putUInt16(out, indexed.width);
    putUInt16(out, indexed.height);
    var bits = paletteBits(global);
    if local {
        bits = paletteBits(palette);
        out.append(UInt8(truncating: 0x80 | (bits - 1)));
        out.append(contentsOf: palette);
    } else {
        out.append(0);
    }
    var codeSize = bits;
    if codeSize < 2 { codeSize = 2; }
    out.append(UInt8(truncating: codeSize));
    writeSubBlocks(out, compressLzw(indexed.indices, codeSize));
}
