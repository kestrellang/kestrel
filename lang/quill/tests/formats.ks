// Checks for the smaller formats: form-urlencoded, .env and CBOR.
// Prints one PASS/FAIL line per check.

module quill.tests.formats

import quill.value.(Value)
import quill.error.(DeserializeError)
import quill.deserialize.(Deserialize, extract)
import quill.json.emitter.(emitJson)
import quill.form.(Form, parseForm, emitForm, fromForm)
import quill.env.(Env, parseEnv, emitEnv)
import quill.cbor.(Cbor, parseCbor, emitCbor)

func checkEqual(name: String, got: String, want: String) {
    if got == want {
        println("PASS \(name)")
    } else {
        println("FAIL \(name): got \(got), want \(want)")
    }
}

func hex(bytes: [UInt8]) -> String {
    var out = String();
    for b in bytes { out.append("\(b:02x)") }
    out
}

func unhex(text: String) -> [UInt8] {
    var out: [UInt8] = [];
    let bytes = text.bytes;
    var i: Int64 = 0;
    while i + 1 < bytes.count {
        out.append(UInt8(parsing: text.asSlice().subslice(from: i, to: i + 2), radix: 16).unwrap());
        i = i + 2;
    }
    out
}

struct Search: Deserialize {
    var q: String
    var tags: [String]
    static func fromValue(value: Value) -> Search throws DeserializeError {
        let q = try extract[String](from: value, "q");
        let tags = try extract[[String]](from: value, "tag");
        Search(q: q, tags: tags)
    }
}

// ---------------------------------------------------------------------------
// Form
// ---------------------------------------------------------------------------

func formText(source: String) -> String {
    match parseForm(source) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func formChecks() {
    checkEqual("form decodes + and %XX", formText("q=kestrel+lang&e=caf%C3%A9%26co"), "{\"q\":\"kestrel lang\",\"e\":\"café&co\"}");
    checkEqual("form repeated keys become arrays", formText("t=a&t=b&t=c"), "{\"t\":[\"a\",\"b\",\"c\"]}");
    checkEqual("form missing = and empty pairs", formText("flag&&x=1&"), "{\"flag\":\"\",\"x\":\"1\"}");
    checkEqual("form bad percent escape", formText("a=%zz"), "line 1, column 3: '%' must be followed by two hex digits");
    checkEqual("form invalid UTF-8", formText("a=%FF"), "line 1, column 3: percent-escapes decode to invalid UTF-8");

    let doc = Value.Obj(["q": Value.Str("a b&c=d/é"), "n": Value.Int(3), "skip": Value.Null, "t": Value.Arr([Value.Str("x"), Value.Boolean(true)])]);
    checkEqual("form encodes", emitForm(doc).unwrap(or: "error"), "q=a+b%26c%3Dd%2F%C3%A9&n=3&t=x&t=true");
    checkEqual("form rejects nested objects", if emitForm(Value.Obj(["o": Value.Obj([:])])).isErr { "error" } else { "ok" }, "error");

    match fromForm[Search]("q=birds&tag=hawk&tag=kestrel") {
        .Ok(s) => checkEqual("fromForm into a struct", "\(s.q) \(s.tags)", "birds [hawk, kestrel]"),
        .Err(e) => checkEqual("fromForm into a struct", e.description(), "ok")
    };
    checkEqual("Form content type", Form.contentType(), "application/x-www-form-urlencoded");
}

// ---------------------------------------------------------------------------
// .env
// ---------------------------------------------------------------------------

func envText(source: String) -> String {
    match parseEnv(source) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func envChecks() {
    let source = "# config\nPORT=8080\nexport NAME = my app  # trailing\nRAW='a\\n$b'\nMSG=\"line1\\nline2 \\\"q\\\"\"\nEMPTY=\nURL=http://x/#frag\n";
    checkEqual("env parses the common forms", envText(source), "{\"PORT\":\"8080\",\"NAME\":\"my app\",\"RAW\":\"a\\\\n$b\",\"MSG\":\"line1\\nline2 \\\"q\\\"\",\"EMPTY\":\"\",\"URL\":\"http://x/#frag\"}");
    checkEqual("env double quotes span lines", envText("K=\"a\nb\"\n"), "{\"K\":\"a\\nb\"}");
    checkEqual("env last duplicate wins", envText("A=1\nA=2\n"), "{\"A\":\"2\"}");
    checkEqual("env missing =", envText("JUSTAKEY\n"), "line 1, column 9: expected '=' after 'JUSTAKEY'");
    checkEqual("env bad key", envText("1A=x\n"), "line 1, column 1: expected a key");
    checkEqual("env unterminated quote", envText("A=\"abc\n"), "line 1, column 3: unterminated double-quoted value");
    checkEqual("env text after quote", envText("A=\"x\" y\n"), "line 1, column 7: unexpected text after closing quote");

    let doc = Value.Obj(["PLAIN": Value.Str("abc"), "SPACED": Value.Str("a b"), "EMPTY": Value.Str(""), "N": Value.Int(5), "Q": Value.Str("say \"hi\"\n")]);
    let text = emitEnv(doc).unwrap(or: "error");
    checkEqual("env emits and quotes when needed", text, "PLAIN=abc\nSPACED=\"a b\"\nEMPTY=\"\"\nN=5\nQ=\"say \\\"hi\\\"\\n\"\n");
    checkEqual("env round trip", envText(text), "{\"PLAIN\":\"abc\",\"SPACED\":\"a b\",\"EMPTY\":\"\",\"N\":\"5\",\"Q\":\"say \\\"hi\\\"\\n\"}");
    checkEqual("env rejects bad keys on emit", if emitEnv(Value.Obj(["a b": Value.Str("x")])).isErr { "error" } else { "ok" }, "error");
}

// ---------------------------------------------------------------------------
// CBOR
// ---------------------------------------------------------------------------

/// Decodes hex-encoded CBOR and renders it as JSON.
func cborText(source: String) -> String {
    match parseCbor(unhex(source)) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func cborChecks() {
    // Encodings from RFC 8949 Appendix A.
    checkEqual("cbor 0", hex(emitCbor(Value.Int(0))), "00");
    checkEqual("cbor 23", hex(emitCbor(Value.Int(23))), "17");
    checkEqual("cbor 24", hex(emitCbor(Value.Int(24))), "1818");
    checkEqual("cbor 1000", hex(emitCbor(Value.Int(1000))), "1903e8");
    checkEqual("cbor 1000000000000", hex(emitCbor(Value.Int(1000000000000))), "1b000000e8d4a51000");
    checkEqual("cbor max uint64", hex(emitCbor(Value.UInt(18446744073709551615))), "1bffffffffffffffff");
    checkEqual("cbor -1", hex(emitCbor(Value.Int(-1))), "20");
    checkEqual("cbor -1000", hex(emitCbor(Value.Int(-1000))), "3903e7");
    checkEqual("cbor 1.5 as single", hex(emitCbor(Value.Float(1.5))), "fa3fc00000");
    checkEqual("cbor 1.1 as double", hex(emitCbor(Value.Float(1.1))), "fb3ff199999999999a");
    checkEqual("cbor simple values", hex(emitCbor(Value.Arr([Value.Boolean(false), Value.Boolean(true), Value.Null]))), "83f4f5f6");
    checkEqual("cbor text", hex(emitCbor(Value.Str("\u{fc}"))), "62c3bc");
    checkEqual("cbor bytes", hex(emitCbor(Value.Bytes([1, 2, 3, 4]))), "4401020304");
    checkEqual("cbor map keeps order", hex(emitCbor(Value.Obj(["b": Value.Int(1), "a": Value.Arr([Value.Int(2), Value.Int(3)])]))), "a2616201616182020" + "3");

    checkEqual("cbor decodes ints", cborText("831903e83903e71bffffffffffffffff"), "[1000,-1000,18446744073709551615]");
    checkEqual("cbor decodes half floats", cborText("84f93c00f97bfff90001f9c400"), "[1.0,65504.0,5.9604644775390625e-8,-4.0]");
    checkEqual("cbor decodes indefinite containers", cborText("bf61619f0102ff6162f5ff"), "{\"a\":[1,2],\"b\":true}");
    checkEqual("cbor decodes indefinite strings", cborText("7f657374726561646d696e67ff"), "\"streaming\"");
    checkEqual("cbor drops tags", cborText("c074323031332d30332d32315432303a30343a30305a"), "\"2013-03-21T20:04:00Z\"");
    checkEqual("cbor bytes decode", cborText("4401020304"), "[1,2,3,4]");

    checkEqual("cbor truncated", cborText("1903"), "CBOR error at byte 2: unexpected end of input");
    checkEqual("cbor trailing bytes", cborText("0000"), "CBOR error at byte 1: trailing bytes after the data item");
    checkEqual("cbor non-text key", cborText("a10102"), "CBOR error at byte 1: map keys must be text strings");
    checkEqual("cbor too-negative integer", cborText("3bffffffffffffffff"), "CBOR error at byte 0: negative integer is below Int64.minValue");
    checkEqual("cbor bad UTF-8", cborText("61ff"), "CBOR error at byte 0: text string is not valid UTF-8");
    var deep: [UInt8] = [];
    for _ in 0..<100000 { deep.append(0x81) }
    checkEqual("cbor nesting is capped", match parseCbor(deep) { .Ok(_) => "ok", .Err(e) => e.description() }, "CBOR error at byte 513: nesting deeper than 512 levels");

    let doc = Value.Obj(["name": Value.Str("quill"), "n": Value.Int(-7), "big": Value.UInt(18446744073709551615), "f": Value.Float(0.1), "raw": Value.Bytes([0, 255]), "list": Value.Arr([Value.Null, Value.Boolean(true)])]);
    match Cbor.decode(Cbor.encode(doc).unwrap(or: [])) {
        .Ok(back) => checkEqual("cbor round trip", emitJson(back), emitJson(doc)),
        .Err(e) => checkEqual("cbor round trip", e.description(), "ok")
    };
}

@main
func main() -> Int64 {
    formChecks();
    envChecks();
    cborChecks();
    0
}
