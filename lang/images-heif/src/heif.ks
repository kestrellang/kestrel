module images.heif

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageInfo, ImageMetadata, PlaneInfo, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, Orientation, RawImage, SinkChoice)

// AVIF and HEIC are both HEIF: an ISOBMFF file whose `meta` box lists
// items (coded images, alpha planes, EXIF, XMP), their properties and
// where their bytes are. This package reads the primary item's
// description; decoding its AV1 or HEVC pixels isn't supported yet.

/// AVIF images (AV1 in HEIF). Describes the primary image (size, bit
/// depth, alpha, color, orientation, ICC, EXIF and XMP) through
/// `ImageInfo.probe`; decoding pixels fails as unsupported.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(AvifFormat());
/// let info = try ImageInfo.probe(path: "photo.avif", formats: formats);
/// ```
public struct AvifFormat: ImageFormat {
    public init() {}

    public var name: String { "avif" }
    public var extensions: Array[String] { ["avif", "avifs"] }

    public func matches(header: Array[UInt8]) -> Bool { hasBrand(header, ["avif", "avis"]) }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { HeifDecoder(options: options, format: "avif") }

    public func canEncode(layout: PixelLayout) -> Bool { false }
    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { layout }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        .Err(ImageError(kind: .unsupported, format: "avif", message: "writing AVIF isn't supported"))
    }
}

/// HEIC images (HEVC in HEIF), as iPhones save them. Describes the
/// primary image through `ImageInfo.probe`; decoding pixels fails as
/// unsupported.
public struct HeicFormat: ImageFormat {
    public init() {}

    public var name: String { "heic" }
    public var extensions: Array[String] { ["heic", "heif", "heics"] }

    public func matches(header: Array[UInt8]) -> Bool {
        hasBrand(header, ["heic", "heix", "heim", "heis", "hevc", "hevx"]) or (hasBrand(header, ["mif1", "msf1"]) and not hasBrand(header, ["avif", "avis"]))
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { HeifDecoder(options: options, format: "heic") }

    public func canEncode(layout: PixelLayout) -> Bool { false }
    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { layout }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        .Err(ImageError(kind: .unsupported, format: "heic", message: "writing HEIC isn't supported"))
    }
}

/// Whether the leading `ftyp` box names any of `brands`, as its major
/// brand or a compatible one.
func hasBrand(header: Array[UInt8], brands: Array[String]) -> Bool {
    if header.count < 16 or uint32At(header, 4) != code("ftyp") { return false; }
    var end = uint32At(header, 0);
    if end > header.count { end = header.count; }
    if end < 16 { return false; }
    var at: Int64 = 8;
    while at + 4 <= end {
        // Skip minor_version, which sits between the major and compatible brands.
        if at != 12 {
            let brand = uint32At(header, at);
            for b in brands {
                if brand == code(b) { return true; }
            }
        }
        at += 4;
    }
    false
}

/// Buffers the file; everything happens in `finish`.
struct HeifDecoder: ImageDecoder {
    let options: DecodeOptions;
    let format: String;
    var data: Array[UInt8];

    init(options options: DecodeOptions, format format: String) {
        self.options = options;
        self.format = format;
        self.data = [];
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        self.data.append(contentsOf: input);
        .Ok(.needsInput)
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        let described = try describeHeif(self.data, self.format);
        let info = described.info;
        if sink.beginImage(0, info) == .decode {
            return .Err(ImageError(kind: .unsupported, format: self.format, message: "\(described.codec) pixel decoding isn't supported yet; ImageInfo.probe reads this file's size, layout and metadata"));
        }
        sink.endImage(0, info.metadata);
        .Ok(())
    }
}

/// One item from `iinf`, with its location from `iloc` and its property
/// indices (into `ipco`, from 1) from `ipma`, in the order listed.
struct Item {
    let id: Int64;
    let kind: Int64;
    let contentType: String;
    var method: Int64;
    var extents: Array[(Int64, Int64)];
    var properties: Array[Int64];
}

/// A reference from `iref`: `kind` from one item to another.
struct Reference {
    let kind: Int64;
    let from: Int64;
    let to: Int64;
}

/// Everything `meta` says, ready to look things up in.
struct Meta {
    var primary: Int64;
    var items: Array[Item];
    var properties: Array[Box];
    var references: Array[Reference];
    /// The `idat` box's body, for items stored in it.
    var idatStart: Int64;

    func item(id: Int64) -> Item? {
        for item in self.items {
            if item.id == id { return .Some(item); }
        }
        .None
    }

    /// The first property of `kind` associated with `item`.
    func property(item: Item, kind: Int64) -> Box? {
        for index in item.properties {
            if index >= 1 and index <= self.properties.count and self.properties(index - 1).kind == kind { return .Some(self.properties(index - 1)); }
        }
        .None
    }

    /// Items with a reference of `kind` pointing to `to`.
    func referencing(kind: Int64, to: Int64) -> Array[Int64] {
        var out: [Int64] = [];
        for r in self.references {
            if r.kind == kind and r.to == to { out.append(r.from); }
        }
        out
    }

    /// Items `from` refers to with `kind`, in order.
    func referencedBy(kind: Int64, from: Int64) -> Array[Int64] {
        var out: [Int64] = [];
        for r in self.references {
            if r.kind == kind and r.from == from { out.append(r.to); }
        }
        out
    }
}

struct Described {
    let info: ImageInfo;
    /// "AV1" or "HEVC" (or the item type), for the unsupported message.
    let codec: String;
}

func describeHeif(data: Array[UInt8], format: String) -> Result[Described, ImageError] {
    let top = try boxesIn(data, 0, data.count, format);
    if top.count == 0 or top(0).kind != code("ftyp") { return .Err(heifError(format, "no ftyp box first")); }
    guard let .Some(metaBox) = findBox(top, code("meta")) else {
        return .Err(ImageError(kind: .unsupported, format: format, message: "no meta box: an image sequence without a still image"));
    }
    let meta = try readMeta(data, metaBox, format);
    guard let .Some(primary) = meta.item(meta.primary) else { return .Err(heifError(format, "primary item \(meta.primary) isn't listed")); }
    // A grid or overlay takes its codec, depth and color from its first tile.
    var coded = primary;
    if primary.kind == code("grid") or primary.kind == code("iovl") {
        let tiles = meta.referencedBy(code("dimg"), primary.id);
        if tiles.count == 0 { return .Err(heifError(format, "grid without tiles")); }
        guard let .Some(tile) = meta.item(tiles(0)) else { return .Err(heifError(format, "grid tile \(tiles(0)) isn't listed")); }
        coded = tile;
    }
    guard let .Some(ispe) = meta.property(primary, code("ispe")) else { return .Err(heifError(format, "primary image has no size (ispe)")); }
    if ispe.end - ispe.start < 12 { return .Err(heifError(format, "ispe box ends early")); }
    var width = uint32At(data, ispe.start + 4);
    var height = uint32At(data, ispe.start + 8);
    // Each clean aperture crops what came before it (an encoder's own
    // crop to the real size, then perhaps another).
    for index in primary.properties {
        if index < 1 or index > meta.properties.count { continue; }
        let clap = meta.properties(index - 1);
        if clap.kind != code("clap") or clap.end - clap.start < 32 { continue; }
        width = roundedRatio(uint32At(data, clap.start), uint32At(data, clap.start + 4), width);
        height = roundedRatio(uint32At(data, clap.start + 8), uint32At(data, clap.start + 12), height);
    }
    if width <= 0 or height <= 0 { return .Err(heifError(format, "image has zero width or height")); }
    let config = codecConfig(data, meta, coded);
    var depth = config.depth;
    if let .Some(pixi) = propertyOf(meta, primary, coded, code("pixi")) {
        if pixi.end - pixi.start >= 6 and byteAt(data, pixi.start + 4) >= 1 { depth = byteAt(data, pixi.start + 5); }
    }
    var metadata = ImageMetadata();
    var color = ColorInfo.srgb;
    // Every colr box counts (one may hold nclx and another an ICC
    // profile); the primary's win over its first tile's.
    var colorItems = [coded, primary];
    if coded.id == primary.id { colorItems = [primary]; }
    for item in colorItems {
        for index in item.properties {
            if index < 1 or index > meta.properties.count { continue; }
            let b = meta.properties(index - 1);
            if b.kind != code("colr") or b.end - b.start < 4 { continue; }
            let colourType = uint32At(data, b.start);
            if colourType == code("nclx") and b.end - b.start >= 11 {
                color = ColorInfo(primaries: uint16At(data, b.start + 4), transfer: uint16At(data, b.start + 6), matrix: 0, fullRange: true);
            } else if colourType == code("prof") or colourType == code("rICC") {
                metadata.iccProfile = .Some(slice(data, b.start + 4, b.end));
            }
        }
    }
    // Alpha: an auxiliary item marked as alpha that points at the primary.
    var alpha = AlphaMode.none;
    for id in meta.referencing(code("auxl"), primary.id) {
        guard let .Some(aux) = meta.item(id) else { continue; }
        guard let .Some(auxC) = meta.property(aux, code("auxC")) else { continue; }
        var cursor = Cursor(data: data, at: auxC.start + 4, end: auxC.end, format: format);
        let urn = cursor.string();
        if urn == "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha" or urn == "urn:mpeg:hevc:2015:auxid:1" {
            alpha = .straight;
            if meta.referencedBy(code("prem"), primary.id).contains(id) { alpha = .premultiplied; }
        }
    }
    // EXIF and XMP items describe the primary.
    for id in meta.referencing(code("cdsc"), primary.id) {
        guard let .Some(item) = meta.item(id) else { continue; }
        let bytes = try itemData(data, meta, item, format);
        if item.kind == code("Exif") {
            if bytes.count < 4 { continue; }
            // A 4-byte offset to the TIFF header, then the EXIF; tolerate
            // writers that start with the TIFF header itself.
            let offset = uint32At(bytes, 0);
            if offset == 0x4d4d002a or offset == 0x49492a00 {
                metadata.exif = .Some(bytes);
                continue;
            }
            if 4 + offset > bytes.count { continue; }
            metadata.exif = .Some(slice(bytes, 4 + offset, bytes.count));
        } else if item.kind == code("mime") and item.contentType == "application/rdf+xml" {
            metadata.xmp = .Some(String(fromUtf8Lossy: bytes.asSlice()));
        }
    }
    var channels = ChannelOrder.rgb;
    if config.monochrome { channels = .gray; }
    if alpha != .none {
        channels = .rgba;
        if config.monochrome { channels = .grayAlpha; }
    }
    var sample = SampleType.uint8;
    if depth > 8 { sample = .uint16; }
    let layout = PixelLayout(channels: channels, sample: sample);
    let orientation = transformOrientation(data, meta, primary);
    let info = ImageInfo(width: width, height: height, planes: [PlaneInfo(width: width, height: height, layout: layout)], color: color, alpha: alpha, orientation: orientation, frame: .None, metadata: metadata);
    .Ok(Described(info: info, codec: config.codec))
}

/// n / d rounded, or `fallback` when d is 0.
func roundedRatio(n: Int64, d: Int64, fallback: Int64) -> Int64 {
    if d == 0 { return fallback; }
    (2 * n + d) / (2 * d)
}

/// A property of the primary item, else of the item that carries its codec.
func propertyOf(meta: Meta, primary: Item, coded: Item, kind: Int64) -> Box? {
    if let .Some(b) = meta.property(primary, kind) { return .Some(b); }
    meta.property(coded, kind)
}

func slice(data: Array[UInt8], start: Int64, end: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    out.reserveCapacity(end - start);
    for i in start..<end { out.append(data(i)); }
    out
}

struct CodecConfig {
    let codec: String;
    let depth: Int64;
    let monochrome: Bool;
}

/// Bit depth and monochrome from `av1C` or `hvcC`.
func codecConfig(data: Array[UInt8], meta: Meta, item: Item) -> CodecConfig {
    if let .Some(av1C) = meta.property(item, code("av1C")) {
        if av1C.end - av1C.start >= 3 {
            let flags = byteAt(data, av1C.start + 2);
            var depth: Int64 = 8;
            if (flags & 0x40) != 0 {
                depth = 10;
                if (flags & 0x20) != 0 { depth = 12; }
            }
            return CodecConfig(codec: "AV1", depth: depth, monochrome: (flags & 0x10) != 0);
        }
    }
    if let .Some(hvcC) = meta.property(item, code("hvcC")) {
        if hvcC.end - hvcC.start >= 19 {
            let chroma = byteAt(data, hvcC.start + 16) & 3;
            let depth = (byteAt(data, hvcC.start + 17) & 7) + 8;
            return CodecConfig(codec: "HEVC", depth: depth, monochrome: chroma == 0);
        }
    }
    var name = "this item type";
    if item.kind == code("av01") { name = "AV1"; }
    if item.kind == code("hvc1") { name = "HEVC"; }
    if item.kind == code("jpeg") { name = "JPEG-in-HEIF"; }
    CodecConfig(codec: name, depth: 8, monochrome: false)
}

/// irot (anticlockwise quarter turns) and imir, applied in the order the
/// item lists them, as the EXIF orientation that does the same. imir 0
/// swaps top and bottom and 1 swaps left and right: the HEIF 2nd edition
/// reading, which libheif and libavif (since 1.0) follow; the first
/// edition's "axis" wording suggested the opposite.
func transformOrientation(data: Array[UInt8], meta: Meta, item: Item) -> Orientation {
    // A 2x2 matrix on (x, y) with y pointing down: [a b; c d].
    var m: [Int64] = [1, 0, 0, 1];
    for index in item.properties {
        if index < 1 or index > meta.properties.count { continue; }
        let b = meta.properties(index - 1);
        if b.end - b.start < 1 { continue; }
        if b.kind == code("irot") {
            for _ in 0..<(byteAt(data, b.start) & 3) {
                // (x, y) -> (y, -x): a quarter turn anticlockwise.
                m = [m(2), m(3), 0 - m(0), 0 - m(1)];
            }
        } else if b.kind == code("imir") {
            if (byteAt(data, b.start) & 1) == 0 { m = [m(0), m(1), 0 - m(2), 0 - m(3)]; } else { m = [0 - m(0), 0 - m(1), m(2), m(3)]; }
        }
    }
    let table: [[Int64]] = [[1, 0, 0, 1], [-1, 0, 0, 1], [-1, 0, 0, -1], [1, 0, 0, -1], [0, 1, 1, 0], [0, -1, 1, 0], [0, -1, -1, 0], [0, 1, -1, 0]];
    for i in 0..<8 {
        let t = table(i);
        if t(0) == m(0) and t(1) == m(1) and t(2) == m(2) and t(3) == m(3) { return Orientation(exifValue: i + 1); }
    }
    Orientation.normal
}

/// An item's bytes: its extents joined, from the file or from `idat`.
func itemData(data: Array[UInt8], meta: Meta, item: Item, format: String) -> Result[Array[UInt8], ImageError] {
    var out: [UInt8] = [];
    var base: Int64 = 0;
    if item.method == 1 {
        if meta.idatStart < 0 { return .Err(heifError(format, "item \(item.id) is in a missing idat box")); }
        base = meta.idatStart;
    } else if item.method != 0 {
        return .Err(ImageError(kind: .unsupported, format: format, message: "item \(item.id) uses construction method \(item.method)"));
    }
    for extent in item.extents {
        let start = base + extent.0;
        let end = start + extent.1;
        if start < 0 or end > data.count { return .Err(ImageError(kind: .truncated, format: format, message: "item \(item.id) runs past the end of the file")); }
        for i in start..<end { out.append(data(i)); }
    }
    .Ok(out)
}

func readMeta(data: Array[UInt8], box: Box, format: String) -> Result[Meta, ImageError] {
    // meta is a full box: skip version and flags.
    let children = try boxesIn(data, box.start + 4, box.end, format);
    var meta = Meta(primary: -1, items: [], properties: [], references: [], idatStart: -1);
    if let .Some(pitm) = findBox(children, code("pitm")) {
        var c = Cursor(data: data, at: pitm.start, end: pitm.end, format: format);
        let version = try c.u8();
        c.at += 3;
        if version == 0 { meta.primary = try c.u16(); } else { meta.primary = try c.u32(); }
    } else {
        return .Err(heifError(format, "no primary item (pitm)"));
    }
    if let .Some(iinf) = findBox(children, code("iinf")) { try readItemInfos(data, iinf, format, meta); }
    if let .Some(iloc) = findBox(children, code("iloc")) { try readLocations(data, iloc, format, meta); }
    if let .Some(iprp) = findBox(children, code("iprp")) {
        let parts = try boxesIn(data, iprp.start, iprp.end, format);
        if let .Some(ipco) = findBox(parts, code("ipco")) { meta.properties = try boxesIn(data, ipco.start, ipco.end, format); }
        for part in parts {
            if part.kind == code("ipma") { try readAssociations(data, part, format, meta); }
        }
    }
    if let .Some(iref) = findBox(children, code("iref")) { try readReferences(data, iref, format, meta); }
    if let .Some(idat) = findBox(children, code("idat")) { meta.idatStart = idat.start; }
    .Ok(meta)
}

func readItemInfos(data: Array[UInt8], box: Box, format: String, mutating meta: Meta) -> Result[(), ImageError] {
    var c = Cursor(data: data, at: box.start, end: box.end, format: format);
    let version = try c.u8();
    c.at += 3;
    if version == 0 { let _ = try c.u16(); } else { let _ = try c.u32(); }
    for infe in try boxesIn(data, c.at, box.end, format) {
        if infe.kind != code("infe") { continue; }
        var e = Cursor(data: data, at: infe.start, end: infe.end, format: format);
        let v = try e.u8();
        e.at += 3;
        // Versions 0 and 1 predate item types; HEIF files use 2 and 3.
        if v < 2 { continue; }
        var id: Int64 = 0;
        if v == 2 { id = try e.u16(); } else { id = try e.u32(); }
        let _ = try e.u16();
        let kind = try e.u32();
        let _ = e.string();
        var contentType = "";
        if kind == code("mime") { contentType = e.string(); }
        meta.items.append(Item(id: id, kind: kind, contentType: contentType, method: 0, extents: [], properties: []));
    }
    .Ok(())
}

func readLocations(data: Array[UInt8], box: Box, format: String, mutating meta: Meta) -> Result[(), ImageError] {
    var c = Cursor(data: data, at: box.start, end: box.end, format: format);
    let version = try c.u8();
    c.at += 3;
    let sizes = try c.u8();
    let more = try c.u8();
    let offsetSize = sizes >> 4;
    let lengthSize = sizes & 15;
    let baseSize = more >> 4;
    var indexSize: Int64 = 0;
    if version == 1 or version == 2 { indexSize = more & 15; }
    var count: Int64 = 0;
    if version < 2 { count = try c.u16(); } else { count = try c.u32(); }
    for _ in 0..<count {
        var id: Int64 = 0;
        if version < 2 { id = try c.u16(); } else { id = try c.u32(); }
        var method: Int64 = 0;
        if version == 1 or version == 2 { method = (try c.u16()) & 15; }
        let _ = try c.u16();
        let base = try sized(c, baseSize);
        let extentCount = try c.u16();
        var extents: [(Int64, Int64)] = [];
        for _ in 0..<extentCount {
            if indexSize > 0 { let _ = try sized(c, indexSize); }
            let offset = try sized(c, offsetSize);
            let length = try sized(c, lengthSize);
            extents.append((base + offset, length));
        }
        for i in 0..<meta.items.count {
            if meta.items(i).id == id {
                meta.items(i).method = method;
                meta.items(i).extents = extents;
            }
        }
    }
    .Ok(())
}

/// An `iloc` field of 0, 4 or 8 bytes.
func sized(mutating c: Cursor, size: Int64) -> Result[Int64, ImageError] {
    if size == 8 { return c.u64(); }
    if size != 0 and size != 4 { return .Err(heifError(c.format, "iloc field of \(size) bytes")); }
    c.uint(size)
}

func readAssociations(data: Array[UInt8], box: Box, format: String, mutating meta: Meta) -> Result[(), ImageError] {
    var c = Cursor(data: data, at: box.start, end: box.end, format: format);
    let version = try c.u8();
    let flags = try c.uint(3);
    let count = try c.u32();
    for _ in 0..<count {
        var id: Int64 = 0;
        if version < 1 { id = try c.u16(); } else { id = try c.u32(); }
        let associations = try c.u8();
        var indices: [Int64] = [];
        for _ in 0..<associations {
            // The top bit marks the property essential.
            if (flags & 1) != 0 { indices.append((try c.u16()) & 0x7fff); } else { indices.append((try c.u8()) & 0x7f); }
        }
        for i in 0..<meta.items.count {
            if meta.items(i).id == id { meta.items(i).properties.append(contentsOf: indices); }
        }
    }
    .Ok(())
}

func readReferences(data: Array[UInt8], box: Box, format: String, mutating meta: Meta) -> Result[(), ImageError] {
    let version = byteAt(data, box.start);
    var idSize: Int64 = 2;
    if version == 1 { idSize = 4; }
    for r in try boxesIn(data, box.start + 4, box.end, format) {
        var c = Cursor(data: data, at: r.start, end: r.end, format: format);
        let from = try c.uint(idSize);
        let count = try c.u16();
        for _ in 0..<count { meta.references.append(Reference(kind: r.kind, from: from, to: try c.uint(idSize))); }
    }
    .Ok(())
}
