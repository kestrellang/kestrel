module images.jpeg

import images.(ImageError, exifOrientation)

// APPn segments: JFIF, EXIF, XMP, ICC profiles and Adobe's color flag.

let exifHeader: String = "Exif\u{0}\u{0}";
let xmpHeader: String = "http://ns.adobe.com/xap/1.0/\u{0}";
let iccHeader: String = "ICC_PROFILE\u{0}";

/// True if `data` starts with the bytes of `prefix`.
func hasPrefix(data: Array[UInt8], prefix: String) -> Bool {
    var i: Int64 = 0;
    for b in prefix.bytes {
        if i >= data.count or data(i) != b { return false; }
        i = i + 1;
    }
    true
}

/// `data` from `start` on.
func bytesFrom(data: Array[UInt8], start: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    if start >= data.count { return out; }
    out.reserveCapacity(data.count - start);
    for i in start..<data.count { out.append(data(i)); }
    out
}

extend JpegDecoder {
    mutating func readApplication(n: Int64, body: Array[UInt8]) -> Result[(), ImageError] {
        if n == 0 and hasPrefix(body, "JFIF\u{0}") {
            self.sawJfif = true;
            if body.count >= 12 {
                let units = body(7);
                let x = (Int64(from: body(8)) << 8) | Int64(from: body(9));
                let y = (Int64(from: body(10)) << 8) | Int64(from: body(11));
                // Units 1 are dots per inch, 2 dots per centimeter.
                if units == 1 { self.metadata.dotsPerMeter = .Some(((x * 5000 + 63) / 127, (y * 5000 + 63) / 127)); }
                if units == 2 { self.metadata.dotsPerMeter = .Some((x * 100, y * 100)); }
            }
            return .Ok(());
        }
        if n == 14 and hasPrefix(body, "Adobe") {
            if body.count >= 12 { self.adobeTransform = Int64(from: body(11)); }
            return .Ok(());
        }
        if n == 1 and hasPrefix(body, exifHeader) {
            // Orientation is read even when metadata is dropped.
            self.orientation = exifOrientation(body);
            if self.options.keepMetadata and self.metadata.exif == .None {
                try self.account(body.count);
                self.metadata.exif = .Some(bytesFrom(body, 6));
            }
            return .Ok(());
        }
        if n == 1 and hasPrefix(body, xmpHeader) {
            if self.options.keepMetadata {
                try self.account(body.count);
                self.metadata.xmp = .Some(String(fromUtf8Lossy: bytesFrom(body, xmpHeader.bytes.count)));
            }
            return .Ok(());
        }
        if n == 2 and hasPrefix(body, iccHeader) and body.count >= 14 {
            // Pieces are numbered from 1; keep each in its slot.
            try self.account(body.count);
            let sequence = Int64(from: body(12));
            while self.iccChunks.count < sequence { self.iccChunks.append([]); }
            if sequence > 0 { self.iccChunks(sequence - 1) = bytesFrom(body, 14); }
            return .Ok(());
        }
        if self.options.keepMetadata {
            try self.account(body.count);
            self.metadata.unknownChunks.append(("APP\(n)", body));
        }
        .Ok(())
    }

    /// Records a COM segment as text.
    mutating func keepText(key: String, body: Array[UInt8]) {
        if self.metadataBytes + body.count > self.options.maxMetadataBytes { return; }
        self.metadataBytes = self.metadataBytes + body.count;
        self.metadata.text.append((key, String(fromUtf8Lossy: body)));
    }

    /// Counts metadata against `maxMetadataBytes`.
    mutating func account(bytes: Int64) -> Result[(), ImageError] {
        self.metadataBytes = self.metadataBytes + bytes;
        if self.metadataBytes > self.options.maxMetadataBytes {
            return .Err(ImageError(kind: .limitExceeded, format: "jpeg", message: "metadata is over \(self.options.maxMetadataBytes) bytes"));
        }
        .Ok(())
    }

    /// Joins the ICC profile's pieces.
    mutating func finishMetadata() {
        if self.iccChunks.count == 0 { return; }
        var profile: [UInt8] = [];
        for chunk in self.iccChunks { profile.append(contentsOf: chunk); }
        self.metadata.iccProfile = .Some(profile);
    }
}
