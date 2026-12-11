module images.jpeg

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageInfo, ImageMetadata, PixelLayout, ColorInfo, AlphaMode, Orientation, RawImage, Rect, PlaneInfo, SinkChoice, exifOrientation)

/// The JPEG format: decodes baseline, extended and progressive
/// Huffman-coded files; encodes `gray8` and `rgb8` as baseline or
/// progressive JFIF, matching libjpeg-turbo's output byte for byte.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(JpegFormat(quality: 85, progressive: true));
/// let photo = try Image[Rgba8].load(path: "photo.jpg", formats: formats);
/// try photo.save(path: "small.jpg", formats: formats);
/// ```
public struct JpegFormat: ImageFormat {
    /// 1 to 100, scaling the standard quantization tables as libjpeg does.
    public let quality: Int64;
    public let subsampling: ChromaSubsampling;
    /// Writes a progressive file with libjpeg's default scan script.
    public let progressive: Bool;
    /// Builds Huffman tables for the image instead of using the standard
    /// ones. Progressive files always do.
    public let optimizeHuffman: Bool;

    public init(quality quality: Int64 = 75, subsampling subsampling: ChromaSubsampling = .halfWidthAndHeight, progressive progressive: Bool = false, optimizeHuffman optimizeHuffman: Bool = false) {
        self.quality = quality;
        self.subsampling = subsampling;
        self.progressive = progressive;
        self.optimizeHuffman = optimizeHuffman;
    }

    public var name: String { "jpeg" }
    public var extensions: Array[String] { ["jpg", "jpeg", "jpe", "jfif"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 3 and header(0) == 0xFF and header(1) == 0xD8 and header(2) == 0xFF
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { JpegDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { layout == .gray8 or layout == .rgb8 }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        if layout.channels == .gray or layout.channels == .grayAlpha { return .gray8; }
        .rgb8
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "jpeg", message: "JPEG can't write \(image.layout.description) directly"));
        }
        if image.width > 65535 or image.height > 65535 { return .Err(jpegUnsupported("JPEG is limited to 65535 pixels a side")); }
        var metadata: ImageMetadata? = .None;
        if options.keepMetadata { metadata = .Some(image.metadata); }
        .Ok(encodeJpeg(image, self.quality, self.subsampling, self.progressive, self.optimizeHuffman, metadata))
    }
}

func jpegError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "jpeg", message: message) }

func jpegUnsupported(message: String) -> ImageError { ImageError(kind: .unsupported, format: "jpeg", message: message) }

// Decoder stages.
let stageSignature: Int64 = 0;
let stageMarkers: Int64 = 1;
let stageScan: Int64 = 2;
let stageDone: Int64 = 3;

struct JpegDecoder: ImageDecoder {
    let options: DecodeOptions;
    /// Input not yet used, from `position` on.
    var data: Array[UInt8];
    var position: Int64;
    var stage: Int64;
    /// Where to resume looking for the marker that ends the current scan.
    var scanSearch: Int64;

    // Tables, which may be redefined between scans.
    var dcTables: Array[HuffmanTable];
    var acTables: Array[HuffmanTable];
    var quantTables: Array[Array[Int64]];
    var restartInterval: Int64;

    // The frame.
    var width: Int64;
    var height: Int64;
    var progressive: Bool;
    var frame: Array[Component];
    /// Each component's quantization table, latched at its first scan.
    var componentQuant: Array[Array[Int64]];
    var planes: Array[Array[UInt8]];
    var coefficients: Array[Array[Int16]];
    var scan: ScanParameters?;
    var begun: Bool;
    var deliver: Bool;

    // What the APPn segments said.
    var metadata: ImageMetadata;
    var metadataBytes: Int64;
    var orientation: Orientation;
    var sawJfif: Bool;
    /// The Adobe APP14 transform flag, or -1 without the marker.
    var adobeTransform: Int64;
    /// ICC profile pieces by sequence number.
    var iccChunks: Array[Array[UInt8]];

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
        self.position = 0;
        self.stage = stageSignature;
        self.scanSearch = 0;
        self.dcTables = [HuffmanTable(), HuffmanTable(), HuffmanTable(), HuffmanTable()];
        self.acTables = [HuffmanTable(), HuffmanTable(), HuffmanTable(), HuffmanTable()];
        self.quantTables = [[], [], [], []];
        self.restartInterval = 0;
        self.width = 0;
        self.height = 0;
        self.progressive = false;
        self.frame = [];
        self.componentQuant = [];
        self.planes = [];
        self.coefficients = [];
        self.scan = .None;
        self.begun = false;
        self.deliver = true;
        self.metadata = ImageMetadata();
        self.metadataBytes = 0;
        self.orientation = .normal;
        self.sawJfif = false;
        self.adobeTransform = -1;
        self.iccChunks = [];
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        // Bytes after EOI are ignored, as libjpeg does.
        if self.stage == stageDone { return .Ok(.done); }
        self.compact();
        self.data.append(contentsOf: input);
        loop {
            if self.stage == stageSignature {
                if self.data.count < 2 { return .Ok(.needsInput); }
                if self.data(0) != 0xFF or self.data(1) != 0xD8 { return .Err(jpegError("missing SOI marker")); }
                self.position = 2;
                self.stage = stageMarkers;
                continue;
            }
            if self.stage == stageScan {
                guard let .Some(end) = self.findScanEnd() else { return .Ok(.needsInput); }
                try self.runScan(end);
                continue;
            }
            // stageMarkers: skip anything up to an 0xFF, then fill bytes.
            while self.position < self.data.count and self.data(self.position) != 0xFF {
                self.position = self.position + 1;
            }
            if self.data.count - self.position < 2 { return .Ok(.needsInput); }
            let marker = Int64(from: self.data(self.position + 1));
            if marker == 0xFF {
                self.position = self.position + 1;
                continue;
            }
            if marker == 0xD9 {
                try self.finishImage(into: sink);
                return .Ok(.done);
            }
            if marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) {
                self.position = self.position + 2;
                continue;
            }
            if marker == 0xD8 { return .Err(jpegError("a second SOI marker")); }
            if self.data.count - self.position < 4 { return .Ok(.needsInput); }
            let length = (Int64(from: self.data(self.position + 2)) << 8) | Int64(from: self.data(self.position + 3));
            if length < 2 { return .Err(jpegError("bad segment length")); }
            if self.data.count - self.position < 2 + length { return .Ok(.needsInput); }
            var body: [UInt8] = [];
            body.reserveCapacity(length - 2);
            for i in (self.position + 4)..<(self.position + 2 + length) { body.append(self.data(i)); }
            self.position = self.position + 2 + length;
            try self.segment(marker, body, into: sink);
        }
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if self.stage != stageDone { return .Err(ImageError(kind: .truncated, format: "jpeg", message: "data ended before the EOI marker")); }
        .Ok(())
    }

    /// Drops input already used, once it's most of the buffer.
    mutating func compact() {
        if self.position < 4096 or self.position * 2 < self.data.count { return; }
        var rest: [UInt8] = [];
        rest.reserveCapacity(self.data.count - self.position + 4096);
        for i in self.position..<self.data.count { rest.append(self.data(i)); }
        self.scanSearch = self.scanSearch - self.position;
        self.data = rest;
        self.position = 0;
    }

    /// The offset of the marker ending the current scan's entropy-coded
    /// data (anything but a stuffed 0x00 or an RSTn), if it has arrived.
    mutating func findScanEnd() -> Int64? {
        var i = self.scanSearch;
        while i + 1 < self.data.count {
            if self.data(i) == 0xFF {
                let next = self.data(i + 1);
                if next != 0 and next != 0xFF and (next < 0xD0 or next > 0xD7) { return .Some(i); }
            }
            i = i + 1;
        }
        self.scanSearch = i;
        .None
    }

    mutating func segment(marker: Int64, body: Array[UInt8], mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if marker == 0xC0 or marker == 0xC1 or marker == 0xC2 { return self.readFrame(marker == 0xC2, body); }
        if marker == 0xC3 or (marker >= 0xC5 and marker <= 0xCF and marker != 0xC8 and marker != 0xCC) {
            if marker >= 0xC9 { return .Err(jpegUnsupported("arithmetic coding is not supported")); }
            return .Err(jpegUnsupported("lossless and hierarchical JPEG are not supported"));
        }
        if marker == 0xC4 { return self.readHuffmanTables(body); }
        if marker == 0xDB { return self.readQuantTables(body); }
        if marker == 0xDD {
            if body.count < 2 { return .Err(jpegError("short DRI segment")); }
            self.restartInterval = (Int64(from: body(0)) << 8) | Int64(from: body(1));
            return .Ok(());
        }
        if marker == 0xDA { return self.readScanHeader(body, into: sink); }
        if marker >= 0xE0 and marker <= 0xEF { return self.readApplication(marker - 0xE0, body); }
        if marker == 0xFE {
            if self.options.keepMetadata { self.keepText("comment", body); }
            return .Ok(());
        }
        .Ok(())
    }

    mutating func readFrame(progressive: Bool, body: Array[UInt8]) -> Result[(), ImageError] {
        if self.frame.count > 0 { return .Err(jpegError("more than one frame")); }
        if body.count < 6 { return .Err(jpegError("short SOF segment")); }
        if body(0) != 8 { return .Err(jpegUnsupported("\(body(0))-bit samples are not supported")); }
        self.height = (Int64(from: body(1)) << 8) | Int64(from: body(2));
        self.width = (Int64(from: body(3)) << 8) | Int64(from: body(4));
        let count = Int64(from: body(5));
        if self.height == 0 { return .Err(jpegUnsupported("heights set by a DNL marker are not supported")); }
        if count != 1 and count != 3 and count != 4 { return .Err(jpegUnsupported("\(count)-component images are not supported")); }
        if body.count < 6 + count * 3 { return .Err(jpegError("short SOF segment")); }
        try self.options.check("jpeg", self.width, self.height);
        self.progressive = progressive;
        var maxH: Int64 = 1;
        var maxV: Int64 = 1;
        for i in 0..<count {
            let h = Int64(from: body(7 + i * 3)) >> 4;
            let v = Int64(from: body(7 + i * 3)) & 15;
            if h < 1 or h > 4 or v < 1 or v > 4 { return .Err(jpegError("bad sampling factor")); }
            if body(8 + i * 3) > 3 { return .Err(jpegError("bad quantization table number")); }
            if h > maxH { maxH = h; }
            if v > maxV { maxV = v; }
        }
        let mcusX = ceilDivide(self.width, 8 * maxH);
        let mcusY = ceilDivide(self.height, 8 * maxV);
        for i in 0..<count {
            let h = Int64(from: body(7 + i * 3)) >> 4;
            let v = Int64(from: body(7 + i * 3)) & 15;
            if maxH % h != 0 or maxV % v != 0 { return .Err(jpegUnsupported("fractional sampling ratios are not supported")); }
            let dw = ceilDivide(self.width * h, maxH);
            let dh = ceilDivide(self.height * v, maxV);
            let c = Component(id: Int64(from: body(6 + i * 3)), h: h, v: v, quantSlot: Int64(from: body(8 + i * 3)), downsampledWidth: dw, downsampledHeight: dh, widthInBlocks: ceilDivide(dw, 8), heightInBlocks: ceilDivide(dh, 8), blocksPerLine: mcusX * h, blocksPerColumn: mcusY * v);
            self.frame.append(c);
            self.componentQuant.append([]);
            let blocks = c.blocksPerLine * c.blocksPerColumn;
            self.planes.append(Array[UInt8](repeating: 0, count: blocks * 64));
            if progressive {
                self.coefficients.append(Array[Int16](repeating: 0, count: blocks * 64));
            } else {
                self.coefficients.append([]);
            }
        }
        .Ok(())
    }

    mutating func readHuffmanTables(body: Array[UInt8]) -> Result[(), ImageError] {
        var at: Int64 = 0;
        while at < body.count {
            if at + 17 > body.count { return .Err(jpegError("short DHT segment")); }
            let kind = Int64(from: body(at)) >> 4;
            let slot = Int64(from: body(at)) & 15;
            if kind > 1 or slot > 3 { return .Err(jpegError("bad Huffman table number")); }
            var counts: [Int64] = [];
            var total: Int64 = 0;
            for i in 0..<16 {
                counts.append(Int64(from: body(at + 1 + i)));
                total = total + counts(i);
            }
            at = at + 17;
            if total > 256 or at + total > body.count { return .Err(jpegError("short DHT segment")); }
            var symbols: [UInt8] = [];
            for i in 0..<total { symbols.append(body(at + i)); }
            at = at + total;
            guard let .Some(table) = HuffmanTable.build(counts, symbols) else {
                return .Err(jpegError("bad Huffman table"));
            }
            if kind == 0 { self.dcTables(slot) = table; } else { self.acTables(slot) = table; }
        }
        .Ok(())
    }

    mutating func readQuantTables(body: Array[UInt8]) -> Result[(), ImageError] {
        var at: Int64 = 0;
        while at < body.count {
            let wide = (Int64(from: body(at)) >> 4) != 0;
            let slot = Int64(from: body(at)) & 15;
            if slot > 3 { return .Err(jpegError("bad quantization table number")); }
            var size: Int64 = 64;
            if wide { size = 128; }
            if at + 1 + size > body.count { return .Err(jpegError("short DQT segment")); }
            var table = Array[Int64](repeating: 0, count: 64);
            for k in 0..<64 {
                var value = Int64(from: body(at + 1 + k));
                if wide { value = (Int64(from: body(at + 1 + k * 2)) << 8) | Int64(from: body(at + 2 + k * 2)); }
                table(zigzag(k)) = value;
            }
            self.quantTables(slot) = table;
            at = at + 1 + size;
        }
        .Ok(())
    }

    mutating func readScanHeader(body: Array[UInt8], mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if self.frame.count == 0 { return .Err(jpegError("SOS before SOF")); }
        if body.count < 1 { return .Err(jpegError("short SOS segment")); }
        let count = Int64(from: body(0));
        if count < 1 or count > 4 or body.count < 4 + count * 2 { return .Err(jpegError("short SOS segment")); }
        var components: [Int64] = [];
        var dcSlots: [Int64] = [];
        var acSlots: [Int64] = [];
        for i in 0..<count {
            let id = Int64(from: body(1 + i * 2));
            var index: Int64 = -1;
            for c in 0..<self.frame.count {
                if self.frame(c).id == id { index = c; }
            }
            if index < 0 { return .Err(jpegError("scan names an unknown component")); }
            let dc = Int64(from: body(2 + i * 2)) >> 4;
            let ac = Int64(from: body(2 + i * 2)) & 15;
            if dc > 3 or ac > 3 { return .Err(jpegError("bad Huffman table number")); }
            components.append(index);
            dcSlots.append(dc);
            acSlots.append(ac);
        }
        let start = Int64(from: body(1 + count * 2));
        let end = Int64(from: body(2 + count * 2));
        let high = Int64(from: body(3 + count * 2)) >> 4;
        let low = Int64(from: body(3 + count * 2)) & 15;
        if self.progressive {
            if start > end or end > 63 or (start == 0 and end != 0) or (start > 0 and count != 1) or low > 13 {
                return .Err(jpegError("bad progressive scan parameters"));
            }
        }
        var blocks: Int64 = 0;
        for i in 0..<count {
            let c = self.frame(components(i));
            blocks = blocks + c.h * c.v;
            // Tables must exist for the passes that use them.
            let needsDc = not self.progressive or (start == 0 and high == 0);
            let needsAc = not self.progressive or start > 0;
            if needsDc and not self.dcTables(dcSlots(i)).defined { return .Err(jpegError("scan uses an undefined Huffman table")); }
            if needsAc and not self.acTables(acSlots(i)).defined { return .Err(jpegError("scan uses an undefined Huffman table")); }
            if self.componentQuant(components(i)).count == 0 {
                let table = self.quantTables(c.quantSlot);
                if table.count == 0 { return .Err(jpegError("scan uses an undefined quantization table")); }
                self.componentQuant(components(i)) = table;
            }
        }
        if count > 1 and blocks > 10 { return .Err(jpegError("too many blocks in an MCU")); }
        self.scan = .Some(ScanParameters(components: components, dcSlots: dcSlots, acSlots: acSlots, start: start, end: end, high: high, low: low));
        if not self.begun { self.beginImage(into: sink); }
        self.stage = stageScan;
        self.scanSearch = self.position;
        .Ok(())
    }

    /// Tells the sink about the image, at the first scan.
    mutating func beginImage(mutating into sink: any ImageSink) {
        self.begun = true;
        self.finishMetadata();
        var layout = PixelLayout.rgb8;
        if self.frame.count == 1 { layout = .gray8; }
        if self.frame.count == 4 { layout = .cmyk8; }
        let planes = [PlaneInfo(width: self.width, height: self.height, layout: layout)];
        let info = ImageInfo(width: self.width, height: self.height, planes: planes, color: .srgb, alpha: .none, orientation: self.orientation, frame: .None, metadata: self.metadata);
        self.deliver = sink.beginImage(0, info) == .decode;
    }

    /// Decodes the scan whose data ends at `end`.
    mutating func runScan(end: Int64) -> Result[(), ImageError] {
        guard let .Some(scan) = self.scan else { return .Err(jpegError("scan data without SOS")); }
        if self.deliver {
            var planes = self.planes;
            var coefficients = self.coefficients;
            self.planes = [];
            self.coefficients = [];
            let message = decodeScan(self.data, self.position, end, scan, self.frame, self.progressive, self.restartInterval, self.dcTables, self.acTables, self.componentQuant, planes, coefficients);
            self.planes = planes;
            self.coefficients = coefficients;
            if not message.isEmpty { return .Err(jpegError(message)); }
        }
        self.position = end;
        self.stage = stageMarkers;
        .Ok(())
    }

    /// EOI: finish progressive coefficients, convert and deliver rows.
    mutating func finishImage(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if not self.begun { return .Err(jpegError("no image before EOI")); }
        self.stage = stageDone;
        if self.deliver {
            if self.progressive { self.transformCoefficients(); }
            emitRows(self.frame, self.planes, self.width, self.height, self.colorTransform(), self.adobeTransform >= 0 and self.frame.count == 4, sink);
        }
        sink.endImage(0, self.metadata);
        self.planes = [];
        self.coefficients = [];
        .Ok(())
    }

    /// Runs the IDCT over every block of a progressive image.
    mutating func transformCoefficients() {
        var work = Array[Int64](repeating: 0, count: 72);
        for ci in 0..<self.frame.count {
            let c = self.frame(ci);
            var quant = self.componentQuant(ci);
            // A component no scan touched decodes as zero, as in libjpeg.
            if quant.count == 0 { quant = Array[Int64](repeating: 0, count: 64); }
            var plane = self.planes(ci);
            self.planes(ci) = [];
            plane.ensureUnique();
            let out = plane.asUnsafeSlice().pointer;
            let coefficients = self.coefficients(ci).asUnsafeSlice().pointer;
            for by in 0..<c.heightInBlocks {
                for bx in 0..<c.widthInBlocks {
                    inverseDct(coefficients.offset(by: (by * c.blocksPerLine + bx) * 64), quant, work, out, by * 8 * c.stride + bx * 8, c.stride);
                }
            }
            self.planes(ci) = plane;
            self.coefficients(ci) = [];
        }
    }

    /// libjpeg's guess at the color transform (jdapimin.c).
    func colorTransform() -> ColorTransform {
        let n = self.frame.count;
        if n == 1 { return .gray; }
        if n == 3 {
            if self.sawJfif { return .ycbcr; }
            if self.adobeTransform == 0 { return .rgb; }
            if self.adobeTransform > 0 { return .ycbcr; }
            if self.frame(0).id == 82 and self.frame(1).id == 71 and self.frame(2).id == 66 { return .rgb; }
            return .ycbcr;
        }
        if self.adobeTransform == 0 or self.adobeTransform < 0 { return .cmyk; }
        .ycck
    }
}

func ceilDivide(a: Int64, b: Int64) -> Int64 { (a + b - 1) / b }
