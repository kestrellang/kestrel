// quill-yaml checks: block and flow structure, scalars and the core
// schema, block scalars, anchors, error positions, and the emitter.
// Prints one PASS/FAIL line per check.

module quill.tests.yaml

import quill.value.(Value)
import quill.error.(DeserializeError)
import quill.deserialize.(Deserialize, extract)
import quill.json.emitter.(emitJson)
import quill.yaml.(Yaml, fromYaml)
import quill.yaml.parser.(parseYaml, parseYamlDocuments)
import quill.yaml.emitter.(emitYaml)

func checkEqual(name: String, got: String, want: String) {
    if got == want {
        println("PASS \(name)")
    } else {
        println("FAIL \(name): got \(got), want \(want)")
    }
}

/// Parses YAML and renders it as JSON, or returns the error text.
func yamlText(source: String) -> String {
    match parseYaml(source) {
        .Ok(v) => emitJson(v),
        .Err(e) => e.description()
    }
}

struct Server: Deserialize {
    var host: String
    var ports: [UInt16]
    static func fromValue(value: Value) -> Server throws DeserializeError {
        Server(host: try extract[String](from: value, "host"), ports: try extract[[UInt16]](from: value, "ports"))
    }
}

func structureChecks() {
    checkEqual("nested block mappings", yamlText("a:\n  b:\n    c: d\n  e: f\ng: h\n"), "{\"a\":{\"b\":{\"c\":\"d\"},\"e\":\"f\"},\"g\":\"h\"}");
    checkEqual("sequence at its key's column", yamlText("a:\n- 1\n- 2\nb: 3\n"), "{\"a\":[1,2],\"b\":3}");
    checkEqual("compact mappings in a sequence", yamlText("- a: 1\n  b:\n    - x\n- c\n"), "[{\"a\":1,\"b\":[\"x\"]},\"c\"]");
    checkEqual("nested compact sequences", yamlText("- - - deep\n    - deeper\n  - mid\n- top\n"), "[[[\"deep\",\"deeper\"],\"mid\"],\"top\"]");
    checkEqual("empty entries are null", yamlText("- \n- x\n-\n"), "[null,\"x\",null]");
    checkEqual("a key can't follow a top-level sequence", yamlText("- a\nk: 1\n"), "line 2, column 1: unexpected content after the document");
    checkEqual("empty values are null", yamlText("a:\nb: ~\nc: null\n"), "{\"a\":null,\"b\":null,\"c\":null}");
    checkEqual("flow collections", yamlText("top: {a: [1, {b: c}], 'q': \"r\", e: }\n"), "{\"top\":{\"a\":[1,{\"b\":\"c\"}],\"q\":\"r\",\"e\":null}}");
    checkEqual("flow pairs and trailing commas", yamlText("[a, b: c, [d],\n  ]"), "[\"a\",{\"b\":\"c\"},[\"d\"]]");
    checkEqual("explicit keys", yamlText("? complex\n: value\n? no value\nplain: x\n"), "{\"complex\":\"value\",\"no value\":null,\"plain\":\"x\"}");
    checkEqual("comments", yamlText("# head\na: 'x' # trailing\n# between\nb: http://x.y/z#frag\n"), "{\"a\":\"x\",\"b\":\"http://x.y/z#frag\"}");
    checkEqual("document markers and directives", yamlText("%YAML 1.2\n---\na: 1\n...\n"), "{\"a\":1}");
    checkEqual("empty document", yamlText("# nothing\n"), "null");
    match parseYamlDocuments("--- 1\n--- [2]\n---\n") {
        .Ok(docs) => checkEqual("several documents", emitJson(Value.Arr(docs)), "[1,[2],null]"),
        .Err(e) => checkEqual("several documents", e.description(), "ok")
    };
    checkEqual("parseYaml wants one document", yamlText("a: 1\n---\nb: 2\n"), "line 2, column 1: expected one document, found 2; use parseYamlDocuments");
    checkEqual("anchors and aliases", yamlText("base: &b {x: 1}\nother: *b\nlist: [*b]\n"), "{\"base\":{\"x\":1},\"other\":{\"x\":1},\"list\":[{\"x\":1}]}");
}

func scalarChecks() {
    checkEqual("core schema", yamlText("[~, null, true, False, 12, -0, +7, 0o17, 0x1F, 1.5, .5, 1e3, -.inf, .NaN, 1_000, yes, on, 'true']"), "[null,null,true,false,12,0,7,15,31,1.5,0.5,1000.0,null,null,\"1_000\",\"yes\",\"on\",\"true\"]");
    checkEqual("big integers", yamlText("[9223372036854775807, 18446744073709551615]"), "[9223372036854775807,18446744073709551615]");
    checkEqual("!!str keeps text", yamlText("a: !!str 42\nb: !!int 7\n"), "{\"a\":\"42\",\"b\":7}");
    checkEqual("plain scalars fold", yamlText("multi: first\n  second\n\n  third\nnext: 1\n"), "{\"multi\":\"first second\\nthird\",\"next\":1}");
    checkEqual("single quotes", yamlText("k: 'it''s\n  folded\n\n  para'\n"), "{\"k\":\"it's folded\\npara\"}");
    checkEqual("double-quote escapes", yamlText("k: \"\\x41 \\u00e9 \\\"q\\\" \\t\\\\ \\U0001F600\""), "{\"k\":\"A é \\\"q\\\" \\t\\\\ 😀\"}");
    checkEqual("escaped line break", yamlText("k: \"joined \\\n   here\""), "{\"k\":\"joined here\"}");
    checkEqual("non-ASCII plain text", yamlText("emoji: 😀 ok\nuni: café\n"), "{\"emoji\":\"😀 ok\",\"uni\":\"café\"}");
}

func blockScalarChecks() {
    checkEqual("literal", yamlText("a: |\n  one\n   two\n\nb: 1\n"), "{\"a\":\"one\\n two\\n\",\"b\":1}");
    checkEqual("literal keep", yamlText("a: |+\n  keep\n\n\nb: 1\n"), "{\"a\":\"keep\\n\\n\\n\",\"b\":1}");
    checkEqual("literal strip", yamlText("a: |-\n  strip\n\nb: 1\n"), "{\"a\":\"strip\",\"b\":1}");
    checkEqual("folded", yamlText("a: >\n  one\n  two\n\n    indented\n  three\n\n"), "{\"a\":\"one two\\n\\n  indented\\nthree\\n\"}");
    checkEqual("indentation indicator", yamlText("- >2\n   x\n  y\n"), "[\" x\\ny\\n\"]");
    checkEqual("top-level literal", yamlText("--- |\n  text\n"), "\"text\\n\"");
}

func errorChecks() {
    checkEqual("duplicate key", yamlText("a: 1\na: 2\n"), "line 2, column 1: duplicate key 'a'");
    checkEqual("tab indentation", yamlText("a:\n\tb: 1\n"), "line 2, column 1: tabs can't be used for indentation");
    checkEqual("mapping on a key's line", yamlText("a: b: c\n"), "line 1, column 5: mapping values are not allowed here");
    checkEqual("sequence on a key's line", yamlText("a: - b\n"), "line 1, column 4: a block sequence can't start on the same line as its key");
    checkEqual("bad indentation", yamlText("a:\n    b: 1\n  c: 2\n"), "line 3, column 3: bad indentation of a mapping entry");
    checkEqual("missing colon", yamlText("a: 1\nb\n"), "line 2, column 2: expected ':' after a mapping key");
    checkEqual("unknown alias", yamlText("a: *nope\n"), "line 1, column 4: unknown alias '*nope'");
    checkEqual("unsupported tag", yamlText("a: !custom x\n"), "line 1, column 4: unsupported tag '!custom'");
    checkEqual("unterminated quote", yamlText("a: \"abc\n"), "line 1, column 4: unterminated double-quoted string");
    checkEqual("unterminated flow", yamlText("a: [1, 2\n"), "line 2, column 1: unterminated flow collection");
    checkEqual("collection keys", yamlText("[a]: 1\n"), "line 1, column 1: only scalars can be mapping keys");

    // Each level copies the last twice: 2^40 values if expanded.
    var bomb: String = "a0: &a0 [x]\n";
    for i in 1..<40 { bomb.append("a\(i): &a\(i) [*a\(i - 1), *a\(i - 1)]\n") }
    checkEqual("alias expansion is capped", if parseYaml(bomb).isErr { "error" } else { "ok" }, "error");
    var deep = String();
    for _ in 0..<1000 { deep.append("[") }
    checkEqual("nesting is capped", yamlText(deep), "line 1, column 513: nesting deeper than 512 levels");
}

func emitterChecks() {
    let doc = Value.Obj([
        "name": Value.Str("app"),
        "ports": Value.Arr([Value.Int(80), Value.Int(443)]),
        "servers": Value.Arr([Value.Obj(["host": Value.Str("a"), "tags": Value.Arr([])]), Value.Arr([Value.Float(1.0)])]),
        "empty": Value.Obj([:]),
        "tricky": Value.Arr([Value.Str("true"), Value.Str("12"), Value.Str(""), Value.Str("- x"), Value.Str("a: b"), Value.Str("line\nbreak"), Value.Str("ok text")]),
        "floats": Value.Arr([Value.Float(0.0 / 0.0), Value.Float(-1.0 / 0.0)])
    ]);
    let text = emitYaml(doc);
    checkEqual("block layout", text, "name: app\nports:\n  - 80\n  - 443\nservers:\n  - host: a\n    tags: []\n  - - 1.0\nempty: {}\ntricky:\n  - \"true\"\n  - \"12\"\n  - \"\"\n  - \"- x\"\n  - \"a: b\"\n  - \"line\\nbreak\"\n  - ok text\nfloats:\n  - .nan\n  - -.inf\n");
    match parseYaml(text) {
        .Ok(back) => checkEqual("emitted YAML reads back", emitYaml(back), text),
        .Err(e) => checkEqual("emitted YAML reads back", e.description(), "ok")
    };
    checkEqual("scalar document", emitYaml(Value.Str("x")), "x\n");
    checkEqual("control characters are escaped", emitYaml(Value.Str("a\u{01}\u{2028}")), "\"a\\x01\\u2028\"\n");
    match fromYaml[Server]("host: example.com\nports: [80, 443]\n") {
        .Ok(server) => checkEqual("fromYaml", "\(server.host) \(server.ports.count)", "example.com 2"),
        .Err(e) => checkEqual("fromYaml", e.description(), "ok")
    };
}

@main
func main() -> Int64 {
    structureChecks();
    scalarChecks();
    blockScalarChecks();
    errorChecks();
    emitterChecks();
    0
}
