module crypto.pem

import crypto.bytes.(Base64Style, encodeBase64, decodeBase64)
import crypto.error.(CryptoError)

/// One PEM block (RFC 7468): a label and the binary data, usually DER,
/// that the text armor carries.
///
/// ```text
/// -----BEGIN PUBLIC KEY-----
/// MCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=
/// -----END PUBLIC KEY-----
/// ```
///
/// Parsing is strict: exactly one block, matching BEGIN and END labels,
/// standard padded base64, and nothing but whitespace around it. The
/// legacy encrypted form (`Proc-Type` headers) is rejected.
///
/// # Examples
///
/// ```
/// let document = try PEMDocument(parsing: text);
/// if document.label == "PUBLIC KEY" { use(document.bytes); }
/// let armored = PEMDocument(label: "PUBLIC KEY", bytes: der).text;
/// ```
public struct PEMDocument {
    private var labelStorage: String;
    private var storage: Array[UInt8];

    /// A block with `label` (such as `"PUBLIC KEY"`) around `bytes`.
    public init(label label: String, bytes bytes: Array[UInt8]) {
        self.labelStorage = label;
        self.storage = bytes;
    }

    /// Parses the single PEM block in `text`. Throws `.InvalidEncoding`
    /// if it is malformed.
    public init(parsing text: String) throws CryptoError {
        let input = trimWhitespace(text.toBytes());
        let begin = "-----BEGIN ".toBytes();
        let end = "-----END ".toBytes();
        let dashes = "-----".toBytes();

        if not hasBytes(input, begin, at: 0) { throw CryptoError.InvalidEncoding; }
        guard let some labelEnd = findBytes(input, dashes, from: begin.count) else {
            throw CryptoError.InvalidEncoding;
        }
        var label: [UInt8] = [];
        label.append(contentsOf: input(begin.count..<labelEnd));

        let bodyStart = labelEnd + dashes.count;
        guard let some bodyEnd = findBytes(input, end, from: bodyStart) else {
            throw CryptoError.InvalidEncoding;
        }
        // After "-----END " come the same label, the closing dashes, and
        // nothing else.
        let closeStart = bodyEnd + end.count;
        if not hasBytes(input, label, at: closeStart) { throw CryptoError.InvalidEncoding; }
        if not hasBytes(input, dashes, at: closeStart + label.count) { throw CryptoError.InvalidEncoding; }
        if closeStart + label.count + dashes.count != input.count { throw CryptoError.InvalidEncoding; }

        // The body is standard base64 broken across lines.
        var body: [UInt8] = [];
        for i in bodyStart..<bodyEnd {
            let c = input(i);
            if isWhitespace(c) { continue; }
            if not isStandardBase64(c) { throw CryptoError.InvalidEncoding; }
            body.append(c);
        }
        if body.count % 4 != 0 { throw CryptoError.InvalidEncoding; }
        guard let some decoded = decodeBase64(String(fromUtf8Unchecked: body)) else {
            throw CryptoError.InvalidEncoding;
        }
        self.labelStorage = String(fromUtf8Unchecked: label);
        self.storage = decoded;
    }

    /// The text between `BEGIN ` and the dashes, such as `"PRIVATE KEY"`.
    public var label: String { self.labelStorage }

    /// The decoded contents.
    public var bytes: Array[UInt8] { self.storage }

    /// The armored text: base64 in 64-character lines, ending in a newline.
    public var text: String {
        let encoded = encodeBase64(self.storage, Base64Style.Standard).toBytes();
        var out: [UInt8] = [];
        out.append(contentsOf: "-----BEGIN \(self.labelStorage)-----\n".toBytes());
        var offset: Int64 = 0;
        while offset < encoded.count {
            let lineEnd = if offset + 64 < encoded.count { offset + 64 } else { encoded.count };
            out.append(contentsOf: encoded(offset..<lineEnd));
            out.append(0x0a);
            offset = lineEnd;
        }
        out.append(contentsOf: "-----END \(self.labelStorage)-----\n".toBytes());
        String(fromUtf8Unchecked: out)
    }
}

func isWhitespace(c: UInt8) -> Bool {
    c == 0x20 or c == 0x09 or c == 0x0a or c == 0x0d
}

/// `A–Z a–z 0–9 + / =`: the only characters a PEM body may hold.
func isStandardBase64(c: UInt8) -> Bool {
    if c >= 0x41 and c <= 0x5a { return true; }
    if c >= 0x61 and c <= 0x7a { return true; }
    if c >= 0x30 and c <= 0x39 { return true; }
    c == 0x2b or c == 0x2f or c == 0x3d
}

func trimWhitespace(bytes: Array[UInt8]) -> Array[UInt8] {
    var start: Int64 = 0;
    var end = bytes.count;
    while start < end and isWhitespace(bytes(start)) { start += 1; }
    while end > start and isWhitespace(bytes(end - 1)) { end -= 1; }
    var out: [UInt8] = [];
    out.append(contentsOf: bytes(start..<end));
    out
}

/// Whether `needle` occurs in `haystack` starting exactly at `offset`.
func hasBytes(haystack: Array[UInt8], needle: Array[UInt8], at offset: Int64) -> Bool {
    if offset < 0 or offset + needle.count > haystack.count { return false; }
    for i in 0..<needle.count {
        if haystack(offset + i) != needle(i) { return false; }
    }
    true
}

/// The first offset at or after `start` where `needle` occurs.
func findBytes(haystack: Array[UInt8], needle: Array[UInt8], from start: Int64) -> Int64? {
    var offset = start;
    while offset + needle.count <= haystack.count {
        if hasBytes(haystack, needle, at: offset) { return offset; }
        offset += 1;
    }
    null
}
