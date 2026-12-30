// Charset decoding: labels, byte order marks, sample text in every family,
// the WHATWG error behavior on malformed input, and chunk-split invariance.

module encoding_tests_charsets

import encoding_tests_support.(check, checkText, readThrough, bytesOr)
import encoding_tests_fixtures.(charsetFixtures)
import encoding.(Charset, TextDecoder, ByteOrderMark, EncodingError)

/// Decodes `bytes` as the charset `label` names.
func decodeAs(label: String, bytes: Array[UInt8]) -> String {
    guard let some charset = Charset(label: label) else { return "<unknown label \(label)>"; }
    charset.decode(bytes)
}

func labels() {
    check("label utf-8", Charset(label: "utf-8") == Charset.UTF8);
    check("label trims and folds case", Charset(label: "\t UTF8 \n") == Charset.UTF8);
    check("label latin1 is windows-1252", Charset(label: "latin1") == Charset.Windows1252);
    check("label ascii is windows-1252", Charset(label: "us-ascii") == Charset.Windows1252);
    check("label sjis", Charset(label: "SJIS") == Charset.ShiftJIS);
    check("label gb2312 is GBK", Charset(label: "gb2312") == Charset.GBK);
    check("label iso-2022-kr is replacement", Charset(label: "iso-2022-kr") == Charset.Replacement);
    check("label unicode is utf-16le", Charset(label: "unicode") == Charset.UTF16LE);
    check("label unknown", Charset(label: "klingon") == null);
    check("label inner space", Charset(label: "utf 8") == null);
    checkText("name windows-1252", Charset.Windows1252.name, "windows-1252");
    checkText("name Shift_JIS", Charset.ShiftJIS.name, "Shift_JIS");
    checkText("name ISO-8859-8-I", Charset.ISO8859_8I.name, "ISO-8859-8-I");
}

func boms() {
    let utf8Bom: [UInt8] = [0xEF, 0xBB, 0xBF, 0x41];
    let utf16Bom: [UInt8] = [0xFF, 0xFE, 0x41, 0x00];
    let utf16BeBom: [UInt8] = [0xFE, 0xFF, 0x00, 0x41];
    match Charset.sniff(utf16BeBom) {
        some (charset, length) => check("sniff utf-16be", charset == .UTF16BE and length == 2),
        null => check("sniff utf-16be", false)
    };
    check("sniff nothing", Charset.sniff("abc".toBytes()) == null);

    // Sniff: the mark wins over the charset, as for web pages.
    checkText("sniff utf-8 mark", Charset.Windows1252.decode(utf8Bom), "A");
    checkText("sniff utf-16le mark", Charset.UTF8.decode(utf16Bom), "A");
    checkText("sniff utf-16be mark", Charset.ShiftJIS.decode(utf16BeBom), "A");
    var sniffer = TextDecoder(.Windows1252);
    let _ = sniffer.transformAll(utf16Bom);
    check("sniff updates charset", sniffer.charset == .UTF16LE);

    // Strip: only a mark for the decoder's own charset is removed.
    checkText("strip own mark", strip(.UTF8, utf8Bom), "A");
    checkText("strip other mark", strip(.UTF8, utf16Bom), "\u{FFFD}\u{FFFD}A\u{0}");

    // Keep: the mark is text.
    checkText("keep mark", keep(.UTF8, utf8Bom), "\u{FEFF}A");

    // A partial mark is ordinary text.
    let partial: [UInt8] = [0xEF, 0xBB];
    checkText("partial mark at end", Charset.UTF8.decode(partial), "\u{FFFD}");
    let notMark: [UInt8] = [0xEF, 0x41];
    checkText("partial mark then text", Charset.UTF8.decode(notMark), "\u{FFFD}A");
    let latinStart: [UInt8] = [0xFF, 0x41];
    checkText("0xFF then text in windows-1252", Charset.Windows1252.decode(latinStart), "ÿA");
    let empty: [UInt8] = [];
    checkText("empty input", Charset.UTF8.decode(empty), "");
}

func strip(charset: Charset, bytes: Array[UInt8]) -> String {
    var decoder = TextDecoder(charset, bom: .Strip);
    run(decoder, bytes)
}

func keep(charset: Charset, bytes: Array[UInt8]) -> String {
    var decoder = TextDecoder(charset, bom: .Keep);
    run(decoder, bytes)
}

func run(mutating decoder: TextDecoder, bytes: Array[UInt8]) -> String {
    var out = Array[UInt8]();
    match decoder.transformAll(bytes) { .Ok(b) => out.append(contentsOf: b), .Err(_) => {} };
    match decoder.finishAll() { .Ok(b) => out.append(contentsOf: b), .Err(_) => {} };
    String(fromUtf8Lossy: out)
}

func samples() {
    for (label, bytes, text) in charsetFixtures() {
        checkText("sample \(label)", decodeAs(label, bytes), text);
        // Every split point decodes the same.
        for step in [1, 2, 3] {
            guard let some charset = Charset(label: label) else { continue; }
            let got = String(fromUtf8Lossy: bytesOr("sample \(label) read", readThrough(TextDecoder(charset), bytes, step, step)));
            checkText("sample \(label) read step \(step)", got, text);
        }
    }
}

/// Malformed input, with the output the WHATWG algorithms give.
func malformed() {
    let cases: [(String, Array[UInt8], String)] = [
        // UTF-8: maximal subparts become one U+FFFD each.
        ("utf-8", [0xE2, 0x82, 0x41], "\u{FFFD}A"),
        ("utf-8", [0xF0, 0x9F], "\u{FFFD}"),
        ("utf-8", [0xC0, 0x80], "\u{FFFD}\u{FFFD}"),
        ("utf-8", [0xED, 0xA0, 0x80], "\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("utf-8", [0xF4, 0x90, 0x80, 0x80], "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("utf-8", [0x80, 0xBF], "\u{FFFD}\u{FFFD}"),
        // UTF-16: lone surrogates and an odd trailing byte.
        ("utf-16le", [0x3D, 0xD8, 0x41, 0x00], "\u{FFFD}A"),
        ("utf-16le", [0x00, 0xDC, 0x41, 0x00], "\u{FFFD}A"),
        ("utf-16le", [0x41, 0x00, 0x42], "A\u{FFFD}"),
        ("utf-16be", [0xD8, 0x3D], "\u{FFFD}"),
        ("utf-16be", [0xD8, 0x3D, 0xD8, 0x3D, 0xDE, 0x00], "\u{FFFD}😀"),
        // Single-byte: windows-1252 maps every byte; ISO-8859-3 leaves holes.
        ("windows-1252", [0x80, 0x81, 0x9F], "€\u{81}Ÿ"),
        ("iso-8859-3", [0xA5, 0x41], "\u{FFFD}A"),
        ("iso-8859-8-i", [0xE0], "א"),
        ("x-user-defined", [0x41, 0x80, 0xFF], "A\u{F780}\u{F7FF}"),
        // replacement: any input is one U+FFFD.
        ("iso-2022-kr", [0x41, 0x42, 0x43], "\u{FFFD}"),
        ("iso-2022-kr", [], ""),
        // Shift_JIS: a bad trail byte that is ASCII is read again.
        ("shift_jis", [0x93, 0x20], "\u{FFFD} "),
        ("shift_jis", [0x93], "\u{FFFD}"),
        ("shift_jis", [0x80, 0xA0, 0xFD], "\u{80}\u{FFFD}\u{FFFD}"),
        ("shift_jis", [0xF0, 0x40], "\u{E000}"),
        // EUC-JP: half-width katakana and JIS X 0212.
        ("euc-jp", [0x8E, 0xB1], "ｱ"),
        ("euc-jp", [0x8F, 0xB0, 0xA1], "丂"),
        ("euc-jp", [0xA4, 0x41], "\u{FFFD}A"),
        // ISO-2022-JP: escapes with nothing between them, and a cut escape.
        ("iso-2022-jp", [0x1B, 0x28, 0x42, 0x1B, 0x28, 0x42, 0x41], "\u{FFFD}A"),
        ("iso-2022-jp", [0x1B, 0x24], "\u{FFFD}$"),
        ("iso-2022-jp", [0x1B, 0x28, 0x4A, 0x5C, 0x7E], "¥‾"),
        ("iso-2022-jp", [0x1B, 0x28, 0x49, 0x31], "ｱ"),
        ("iso-2022-jp", [0x1B, 0x24, 0x42, 0x30], "\u{FFFD}"),
        ("iso-2022-jp", [0x0E], "\u{FFFD}"),
        // gb18030: the euro, four-byte ranges, and U+E7C7.
        ("gb18030", [0x80], "€"),
        ("gb18030", [0x81, 0x30, 0x84, 0x36], "¥"),
        ("gb18030", [0x81, 0x35, 0xF4, 0x37], "\u{E7C7}"),
        ("gb18030", [0x84, 0x31, 0xA4, 0x39], "\u{FFFF}"),
        ("gb18030", [0x84, 0x31, 0xA5, 0x30], "\u{FFFD}"),
        ("gb18030", [0x81, 0x30, 0x41], "\u{FFFD}0A"),
        ("gb18030", [0x81, 0x30, 0x81, 0x41], "\u{FFFD}0丄"),
        ("gbk", [0xFF], "\u{FFFD}"),
        // Big5: the four pointers that decode to two code points.
        ("big5", [0x88, 0x62, 0x88, 0x64], "Ê̄Ê̌"),
        ("big5", [0x87, 0x40], "䏰"),
        ("big5", [0xA4, 0x20], "\u{FFFD} "),
        // EUC-KR.
        ("euc-kr", [0xB0, 0xA1], "가"),
        ("euc-kr", [0xB0], "\u{FFFD}"),
        ("euc-kr", [0xB0, 0x30], "\u{FFFD}0")
    ];
    for (label, bytes, want) in cases {
        checkText("malformed \(label) \(bytes)", decodeAs(label, bytes), want);
        guard let some charset = Charset(label: label) else { continue; }
        let got = String(fromUtf8Lossy: bytesOr("malformed read", readThrough(TextDecoder(charset), bytes, 1, 1)));
        checkText("malformed \(label) \(bytes) step 1", got, want);
    }

    // Fatal decoding stops at the first error.
    let bad: [UInt8] = [0x41, 0xFF, 0x42];
    check("strict utf-8 fails", Charset.UTF8.decode(strict: bad) == .Err(.Malformed(offset: 1)));
    let good: [UInt8] = [0x41, 0x42];
    check("strict utf-8 succeeds", Charset.UTF8.decode(strict: good) == .Ok("AB"));
    let cut: [UInt8] = [0x41, 0xE2, 0x82];
    check("strict utf-8 truncated", Charset.UTF8.decode(strict: cut) == .Err(.Malformed(offset: -1)));
}

@main
func main() {
    labels();
    boms();
    samples();
    malformed();
}
