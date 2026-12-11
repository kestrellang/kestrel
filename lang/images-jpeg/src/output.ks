module images.jpeg

import images.(ImageSink, ImageMetadata, Rect, exifOrientation)

/// How the stored components become output samples.
struct ColorTransform: Equatable {
    let name: String;

    static var gray: ColorTransform { ColorTransform(name: "gray") }
    static var rgb: ColorTransform { ColorTransform(name: "rgb") }
    static var ycbcr: ColorTransform { ColorTransform(name: "ycbcr") }
    static var cmyk: ColorTransform { ColorTransform(name: "cmyk") }
    static var ycck: ColorTransform { ColorTransform(name: "ycck") }

    func isEqual(to other: ColorTransform) -> Bool { self.name == other.name }
}

/// Rows per `receive` call.
let bandRows: Int64 = 16;

/// Upsamples, color-converts and delivers every row. `inverted` undoes
/// Adobe's inverted CMYK so 0 means no ink.
func emitRows(frame: Array[Component], planes: Array[Array[UInt8]], width: Int64, height: Int64, transform: ColorTransform, inverted: Bool, mutating sink: any ImageSink) {
    let n = frame.count;
    var maxH: Int64 = 1;
    var maxV: Int64 = 1;
    for c in frame {
        if c.h > maxH { maxH = c.h; }
        if c.v > maxV { maxV = c.v; }
    }
    let tables = ColorTables();
    var rows: Array[Array[UInt8]] = [];
    // Room for the upsampler's last odd column.
    for _ in 0..<n { rows.append(Array[UInt8](repeating: 0, count: width + 8)); }
    let rowBytes = width * n;
    var band = Array[UInt8](repeating: 0, count: rowBytes * bandRows);
    var bandStart: Int64 = 0;
    for y in 0..<height {
        for ci in 0..<n {
            var row = rows(ci);
            rows(ci) = [];
            upsampleRow(frame(ci), planes(ci), y, maxH, maxV, width, row);
            rows(ci) = row;
        }
        band.ensureUnique();
        let out = band.asUnsafeSlice().pointer.offset(by: (y - bandStart) * rowBytes);
        convertRow(rows, width, transform, inverted, tables, out);
        if y + 1 - bandStart == bandRows or y + 1 == height {
            sink.receive(0, Rect(x: 0, y: bandStart, width: width, height: y + 1 - bandStart), band, rowBytes);
            bandStart = y + 1;
        }
    }
}

/// One row of full-size component samples to interleaved output.
func convertRow(rows: Array[Array[UInt8]], width: Int64, transform: ColorTransform, inverted: Bool, tables: ColorTables, out: Pointer[UInt8]) {
    let c0 = rows(0).asUnsafeSlice().pointer;
    if transform == .gray {
        for x in 0..<width { unsafe out.offset(by: x).write(c0.offset(by: x).read()); }
        return;
    }
    let c1 = rows(1).asUnsafeSlice().pointer;
    let c2 = rows(2).asUnsafeSlice().pointer;
    let n = rows.count;
    if transform == .rgb or transform == .cmyk {
        for x in 0..<width {
            for ci in 0..<n {
                var v = unsafe rows(ci).asUnsafeSlice().pointer.offset(by: x).read();
                if inverted { v = 255 - v; }
                unsafe out.offset(by: x * n + ci).write(v);
            }
        }
        return;
    }
    // YCbCr → RGB (jdcolor.c ycc_rgb_convert); YCCK converts the first
    // three to inverted CMY and passes K through.
    for x in 0..<width {
        let luma = unsafe Int64(from: c0.offset(by: x).read());
        let cb = unsafe Int64(from: c1.offset(by: x).read());
        let cr = unsafe Int64(from: c2.offset(by: x).read());
        let r = luma + tables.crR(cr);
        let g = luma + ((tables.cbG(cb) + tables.crG(cr)) >> 16);
        let b = luma + tables.cbB(cb);
        if transform == .ycbcr {
            unsafe out.offset(by: x * 3).write(clamp255(r));
            unsafe out.offset(by: x * 3 + 1).write(clamp255(g));
            unsafe out.offset(by: x * 3 + 2).write(clamp255(b));
            continue;
        }
        var cmyk: [Int64] = [Int64(from: clamp255(255 - r)), Int64(from: clamp255(255 - g)), Int64(from: clamp255(255 - b)), unsafe Int64(from: rows(3).asUnsafeSlice().pointer.offset(by: x).read())];
        for ci in 0..<4 {
            var v = cmyk(ci);
            if inverted { v = 255 - v; }
            unsafe out.offset(by: x * 4 + ci).write(UInt8(truncating: v));
        }
    }
}
