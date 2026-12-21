// quill-json checks: the RFC 8259 grammar, error positions, the depth
// limit, the emitter, and JSON Lines. Prints one PASS/FAIL line per check.

module quill.tests.json

import quill.value.(Value)
import quill.error.(DeserializeError)
import quill.deserialize.(Deserialize, extract)
import quill.json.parser.(parseJson, parseJson5)
import quill.json.emitter.(emitJson, emitJsonPretty)
import quill.json.lines.(JsonLines, parseJsonLines, fromJsonLines, toJsonLines)

func checkEqual(name: String, got: String, want: String) {
    if got == want {
        println("PASS \(name)")
    } else {
        println("FAIL \(name): got \(got), want \(want)")
    }
}

/// Parses and re-emits compactly, or returns the error text.
func reparse(source: String) -> String {
    match parseJson(source) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

struct Row: Deserialize {
    var id: Int64
    static func fromValue(value: Value) -> Row throws DeserializeError {
        Row(id: try extract[Int64](from: value, "id"))
    }
}

func grammarChecks() {
    checkEqual("all value kinds", reparse(" {\"a\": [1, -2.5, 1e3, true, false, null, \"s\"], \"o\": {}} "), "{\"a\":[1,-2.5,1000.0,true,false,null,\"s\"],\"o\":{}}");
    checkEqual("escapes", reparse("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\""), "\"\\\"\\\\/\\b\\f\\n\\r\\té\"");
    checkEqual("surrogate pair", reparse("\"\\ud83d\\ude00\""), "\"😀\"");
    checkEqual("raw UTF-8 passes through", reparse("\"caf\u{e9} \u{1F600}\""), "\"café 😀\"");
    checkEqual("duplicate key keeps first position, last value", reparse("{\"a\":1,\"b\":2,\"a\":3}"), "{\"a\":3,\"b\":2}");
}

func errorChecks() {
    checkEqual("trailing comma", reparse("[1,\n 2,]"), "line 2, column 4: unexpected character ']'");
    checkEqual("missing colon", reparse("{\"a\" 1}"), "line 1, column 6: expected ':' after object key");
    checkEqual("unquoted key", reparse("{a: 1}"), "line 1, column 2: expected string key in object");
    checkEqual("lone high surrogate", reparse("\"\\ud83d\""), "line 1, column 2: unpaired surrogate in unicode escape");
    checkEqual("lone low surrogate", reparse("\"\\ude00\""), "line 1, column 2: invalid unicode escape");
    checkEqual("raw control character", reparse("\"a\tb\""), "line 1, column 3: unescaped control character in string");
    checkEqual("unterminated string", reparse("\"abc"), "line 1, column 1: unterminated string");
    checkEqual("leading zero", reparse("01"), "line 1, column 2: unexpected trailing content");
    checkEqual("bare minus", reparse("-"), "line 1, column 2: unexpected end of input in number");
    checkEqual("trailing content", reparse("[1] x"), "line 1, column 5: unexpected trailing content");
    checkEqual("column counts characters", reparse("[\"é\", x]"), "line 1, column 7: unexpected character 'x'");

    var deep = String();
    for _ in 0..<100000 { deep.append("[") }
    checkEqual("nesting is capped", reparse(deep), "line 1, column 513: nesting deeper than 512 levels");
    var ok = String();
    for _ in 0..<512 { ok.append("[") }
    for _ in 0..<512 { ok.append("]") }
    checkEqual("512 levels are allowed", if parseJson(ok).isOk { "ok" } else { "rejected" }, "ok");
}

func emitterChecks() {
    checkEqual("non-finite floats become null", emitJson(Value.Arr([Value.Float(0.0 / 0.0), Value.Float(1.0 / 0.0)])), "[null,null]");
    checkEqual("whole floats keep a .0", emitJson(Value.Float(3.0)), "3.0");
    checkEqual("control characters are escaped", emitJson(Value.Str("a\u{01}\u{1F}")), "\"a\\u0001\\u001f\"");
    let doc = Value.Obj(["a": Value.Arr([Value.Int(1), Value.Obj([:])]), "b": Value.Arr([])]);
    checkEqual("pretty layout", emitJsonPretty(doc), "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": []\n}\n");
}

func linesChecks() {
    match parseJsonLines("{\"id\":1}\n\n{\"id\":2}\r\n") {
        .Ok(rows) => checkEqual("JSON Lines skips blank lines", "\(rows.count)", "2"),
        .Err(e) => checkEqual("JSON Lines skips blank lines", e.description(), "2 rows")
    };
    match parseJsonLines("1\n2\n[3,\n") {
        .Ok(_) => checkEqual("JSON Lines errors carry the document line", "ok", "error"),
        .Err(e) => checkEqual("JSON Lines errors carry the document line", e.description(), "line 3, column 4: unexpected end of input")
    };
    match fromJsonLines[Row]("{\"id\":1}\n{\"id\":\"x\"}\n") {
        .Ok(_) => checkEqual("JSON Lines type errors carry the row", "ok", "error"),
        .Err(e) => checkEqual("JSON Lines type errors carry the row", e.description(), "deserialize error at 1.id: type mismatch: expected int, got string")
    };
    let ids: [Int64] = [1, 2];
    checkEqual("toJsonLines", toJsonLines(ids).unwrap(or: ""), "1\n2\n");
    checkEqual("JsonLines rejects a non-array", if JsonLines.encode(Value.Int(1)).isErr { "error" } else { "ok" }, "error");
}

/// Parses as JSON5 and re-emits compactly, or returns the error text.
func reparse5(source: String) -> String {
    match parseJson5(source) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

func json5Checks() {
    checkEqual("JSON5 comments", reparse5("// head\n{ /* a */ \"a\": 1 // tail\n}"), "{\"a\":1}");
    checkEqual("JSON5 trailing commas", reparse5("{\"a\": [1, 2,],}"), "{\"a\":[1,2]}");
    checkEqual("JSON5 identifier keys", reparse5("{ unquoted: 1, $dollar_1: 2, 'single': 3 }"), "{\"unquoted\":1,\"$dollar_1\":2,\"single\":3}");
    checkEqual("JSON5 single-quoted strings", reparse5("'it\\'s \"q\"'"), "\"it's \\\"q\\\"\"");
    checkEqual("JSON5 numbers", reparse5("[0x1F, -0xA, +1, .5, 5., -.25]"), "[31,-10,1,0.5,5.0,-0.25]");
    checkEqual("JSON5 Infinity and NaN", reparse5("[Infinity, -Infinity, NaN]"), "[null,null,null]");
    checkEqual("JSON5 extra escapes", reparse5("'\\x41\\v\\0\\q'"), "\"A\\u000b\\u0000q\"");
    checkEqual("JSON5 line continuation", reparse5("'a\\\nb'"), "\"ab\"");
    checkEqual("JSON5 unterminated comment", reparse5("[1 /* x"), "line 1, column 4: unterminated comment");
    checkEqual("JSON5 lone comma", reparse5("[,]"), "line 1, column 2: unexpected character ','");
    checkEqual("strict JSON still rejects comments", reparse("[1 // x\n]"), "line 1, column 4: expected ',' or ']' in array");
}

@main
func main() -> Int64 {
    grammarChecks();
    errorChecks();
    emitterChecks();
    linesChecks();
    json5Checks();
    0
}
