// Checks for the smaller formats: form-urlencoded, .env, CBOR, CSV and
// MessagePack.
// Prints one PASS/FAIL line per check.

module quill.tests.formats

import quill.value.(Value)
import quill.error.(DeserializeError)
import quill.deserialize.(Deserialize, extract, extractOptional)
import quill.json.emitter.(emitJson)
import quill.form.(Form, parseForm, emitForm, fromForm)
import quill.env.(Env, parseEnv, emitEnv, fromEnv)
import quill.cbor.(Cbor, parseCbor, emitCbor)
import quill.serialize.(Serialize)
import quill.error.(SerializeError)
import quill.csv.(Csv, Tsv, CsvOptions, parseCsv, emitCsv, fromCsv, toCsv)
import quill.msgpack.(MsgPack, parseMsgPack, emitMsgPack)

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

struct Person: Deserialize, Serialize {
    var name: String
    var city: String
    static func fromValue(value: Value) -> Person throws DeserializeError {
        Person(name: try extract[String](from: value, "name"), city: try extract[String](from: value, "city"))
    }
    func toValue() -> Value throws SerializeError {
        Value.Obj(["name": Value.Str(self.name.clone()), "city": Value.Str(self.city.clone())])
    }
}

/// Parses CSV with `options` and renders it as JSON, or the error text.
func csvText(source: String, options: CsvOptions = CsvOptions()) -> String {
    match parseCsv(source, options) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func csvChecks() {
    checkEqual("csv headers and quoting", csvText("name,age\nAna,31\r\nBo,\"4,2\"\n"), "[{\"name\":\"Ana\",\"age\":\"31\"},{\"name\":\"Bo\",\"age\":\"4,2\"}]");
    checkEqual("csv doubled quotes and line breaks", csvText("a\n\"x\"\"y\nz\"\n"), "[{\"a\":\"x\\\"y\\nz\"}]");
    checkEqual("csv empty fields", csvText("a,b,c\n,,\n"), "[{\"a\":\"\",\"b\":\"\",\"c\":\"\"}]");
    checkEqual("csv byte-order mark", csvText("\u{FEFF}a\n1"), "[{\"a\":\"1\"}]");
    checkEqual("csv without headers", csvText("1,2\n\n3\n", CsvOptions(headers: false)), "[[\"1\",\"2\"],[\"3\"]]");
    checkEqual("csv quote inside an unquoted field", csvText("a\nx\"y\n"), "[{\"a\":\"x\\\"y\"}]");
    checkEqual("tsv", emitJson(Tsv.decode("a\tb\n1\t2\n").unwrap(or: Value.Null)), "[{\"a\":\"1\",\"b\":\"2\"}]");
    checkEqual("csv ragged row", csvText("a,b\n1\n"), "line 2, column 1: row has 1 fields, the header has 2");
    checkEqual("csv duplicate header", csvText("a,a\n"), "line 1, column 1: duplicate header 'a'");
    checkEqual("csv unterminated quote", csvText("a\n\"abc"), "line 2, column 1: unterminated quoted field");
    checkEqual("csv text after a closing quote", csvText("\"a\"b,c"), "line 1, column 4: unexpected text after closing quote");

    let rows = Value.Arr([
        Value.Obj(["name": Value.Str("Ana"), "note": Value.Str("say \"hi\", ok")]),
        Value.Obj(["name": Value.Str("Bo"), "age": Value.Int(4), "ok": Value.Boolean(true)])
    ]);
    checkEqual("csv emit unions columns and quotes", emitCsv(rows).unwrap(or: "error"), "name,note,age,ok\nAna,\"say \"\"hi\"\", ok\",,\nBo,,4,true\n");
    checkEqual("csv emit without headers", emitCsv(Value.Arr([Value.Arr([Value.Int(1), Value.Str("a\tb")])]), CsvOptions(delimiter: '\t', headers: false)).unwrap(or: "error"), "1\t\"a\tb\"\n");
    checkEqual("csv rejects nested values", if emitCsv(Value.Arr([Value.Obj(["a": Value.Arr([])])])).isErr { "error" } else { "ok" }, "error");

    match fromCsv[Person]("name,city\nAna,Lisbon\nBo,Oslo\n") {
        .Ok(people) => checkEqual("fromCsv", "\(people.count) \(people(1).name) \(people(1).city)", "2 Bo Oslo"),
        .Err(e) => checkEqual("fromCsv", e.description(), "ok")
    };
    let people = [Person(name: "Ana", city: "Lisbon")];
    checkEqual("toCsv", toCsv(people).unwrap(or: "error"), "name,city\nAna,Lisbon\n");
}

/// Decodes hex-encoded MessagePack and renders it as JSON.
func msgpackText(source: String) -> String {
    match parseMsgPack(unhex(source)) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func msgpackHex(value: Value) -> String {
    hex(emitMsgPack(value).unwrap(or: []))
}

func msgpackChecks() {
    checkEqual("msgpack fixint", msgpackHex(Value.Int(127)), "7f");
    checkEqual("msgpack uint8", msgpackHex(Value.Int(128)), "cc80");
    checkEqual("msgpack uint16", msgpackHex(Value.Int(256)), "cd0100");
    checkEqual("msgpack uint32", msgpackHex(Value.Int(65536)), "ce00010000");
    checkEqual("msgpack uint64", msgpackHex(Value.UInt(18446744073709551615)), "cfffffffffffffffff");
    checkEqual("msgpack negative fixint", msgpackHex(Value.Int(-32)), "e0");
    checkEqual("msgpack int8", msgpackHex(Value.Int(-33)), "d0df");
    checkEqual("msgpack int16", msgpackHex(Value.Int(-129)), "d1ff7f");
    checkEqual("msgpack int32", msgpackHex(Value.Int(-32769)), "d2ffff7fff");
    checkEqual("msgpack int64", msgpackHex(Value.Int(-9223372036854775807 - 1)), "d38000000000000000");
    checkEqual("msgpack float32", msgpackHex(Value.Float(1.5)), "ca3fc00000");
    checkEqual("msgpack float64", msgpackHex(Value.Float(0.1)), "cb3fb999999999999a");
    checkEqual("msgpack nil and bools", msgpackHex(Value.Arr([Value.Null, Value.Boolean(false), Value.Boolean(true)])), "93c0c2c3");
    checkEqual("msgpack fixstr and fixmap", msgpackHex(Value.Obj(["a": Value.Int(1)])), "81a16101");
    var long = String();
    for _ in 0..<32 { long.append("x") }
    checkEqual("msgpack str8", msgpackHex(Value.Str(long)).bytes.substring(0..<6), "d92078");
    var many: [Value] = [];
    for _ in 0..<16 { many.append(Value.Int(0)) }
    checkEqual("msgpack array16", msgpackHex(Value.Arr(many)).bytes.substring(0..<8), "dc001000");
    checkEqual("msgpack bin8", msgpackHex(Value.Bytes([1, 2])), "c4020102");

    checkEqual("msgpack decode widths", msgpackText("94ccffd080cfffffffffffffffffd1ff7f"), "[255,-128,18446744073709551615,-129]");
    checkEqual("msgpack decode str16 and map16", msgpackText("de0001da0001619100"), "{\"a\":[0]}");
    checkEqual("msgpack decode fixext as bytes", msgpackText("d6ff01020304"), "[1,2,3,4]");
    checkEqual("msgpack 0xC1", msgpackText("c1"), "MessagePack error at byte 0: 0xC1 is never used");
    checkEqual("msgpack truncated", msgpackText("cd01"), "MessagePack error at byte 2: unexpected end of input");
    checkEqual("msgpack trailing bytes", msgpackText("0000"), "MessagePack error at byte 1: trailing bytes after the object");
    checkEqual("msgpack non-string key", msgpackText("810101"), "MessagePack error at byte 1: map keys must be strings");
    checkEqual("msgpack string past the end", msgpackText("a361"), "MessagePack error at byte 1: 3 bytes run past the end of input");

    let doc = Value.Obj(["name": Value.Str("quill"), "n": Value.Int(-7), "big": Value.UInt(18446744073709551615), "f": Value.Float(0.1), "raw": Value.Bytes([0, 255]), "list": Value.Arr([Value.Null, Value.Boolean(true)])]);
    match MsgPack.decode(MsgPack.encode(doc).unwrap(or: [])) {
        .Ok(back) => checkEqual("msgpack round trip", emitJson(back), emitJson(doc)),
        .Err(e) => checkEqual("msgpack round trip", e.description(), "ok")
    };
}

struct Listing: Deserialize {
    var zip: String
    var price: Float64
    var beds: UInt8
    var sold: Bool
    var note: String?
    static func fromValue(value: Value) -> Listing throws DeserializeError {
        Listing(
            zip: try extract[String](from: value, "zip"),
            price: try extract[Float64](from: value, "price"),
            beds: try extract[UInt8](from: value, "beds"),
            sold: try extract[Bool](from: value, "sold"),
            note: try extractOptional[String](from: value, "note")
        )
    }
}

struct Settings: Deserialize {
    var port: UInt16
    var debug: Bool
    static func fromValue(value: Value) -> Settings throws DeserializeError {
        Settings(port: try extract[UInt16](from: value, "PORT"), debug: try extract[Bool](from: value, "DEBUG"))
    }
}

struct Page: Deserialize {
    var page: Int64
    var size: Int64?
    static func fromValue(value: Value) -> Page throws DeserializeError {
        Page(page: try extract[Int64](from: value, "page"), size: try extractOptional[Int64](from: value, "size"))
    }
}

/// Typeless formats decode to `.Text`, which typed fields parse.
func typedFieldChecks() {
    match fromCsv[Listing]("zip,price,beds,sold,note\n02134,450000.5,3,false,\n") {
        .Ok(rows) => checkEqual("csv typed fields", "\(rows(0).zip) \(rows(0).price) \(rows(0).beds) \(rows(0).sold) \(rows(0).note == null)", "02134 450000.5 3 false true"),
        .Err(e) => checkEqual("csv typed fields", e.description(), "ok")
    };
    match fromCsv[Listing]("zip,price,beds,sold,note\n1,2,many,true,x\n") {
        .Ok(_) => checkEqual("csv bad number names row and column", "ok", "error"),
        .Err(e) => checkEqual("csv bad number names row and column", e.description(), "deserialize error at 0.beds: invalid value: expected int, got 'many'")
    };
    match fromEnv[Settings]("PORT=8080\nDEBUG=true\n") {
        .Ok(s) => checkEqual("env typed fields", "\(s.port) \(s.debug)", "8080 true"),
        .Err(e) => checkEqual("env typed fields", e.description(), "ok")
    };
    match fromForm[Page]("page=2&size=") {
        .Ok(p) => checkEqual("form typed fields", "\(p.page) \(p.size == null)", "2 true"),
        .Err(e) => checkEqual("form typed fields", e.description(), "ok")
    };
}

@main
func main() -> Int64 {
    typedFieldChecks();
    formChecks();
    envChecks();
    cborChecks();
    csvChecks();
    msgpackChecks();
    0
}
