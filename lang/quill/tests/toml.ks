// quill-toml checks: the TOML 1.0 grammar, redefinition errors, and
// emit/parse round trips. Prints one PASS/FAIL line per check.

module quill.tests.toml

import quill.value.(Value)
import quill.json.emitter.(emitJson)
import quill.toml.parser.(parseToml)
import quill.toml.emitter.(emitToml)

/// Parses `source` and compares its JSON rendering with `want`.
func parses(name: String, source: String, want: String) {
    match parseToml(source) {
        .Ok(v) => {
            let got = emitJson(v);
            if got == want {
                println("PASS \(name)")
            } else {
                println("FAIL \(name): got \(got), want \(want)")
            }
        },
        .Err(e) => println("FAIL \(name): \(e.description())")
    }
}

/// Expects `source` to be rejected with `want` as the error text.
func rejects(name: String, source: String, want: String) {
    match parseToml(source) {
        .Ok(v) => println("FAIL \(name): parsed as \(emitJson(v))"),
        .Err(e) => {
            let got = e.description();
            if got == want {
                println("PASS \(name)")
            } else {
                println("FAIL \(name): got \(got), want \(want)")
            }
        }
    }
}

/// Parses, emits, re-parses, and expects the same tree both times.
func roundTrips(name: String, source: String) {
    guard let .Ok(first) = parseToml(source) else {
        println("FAIL \(name): first parse failed");
        return;
    }
    guard let .Ok(text) = emitToml(first) else {
        println("FAIL \(name): emit failed");
        return;
    }
    match parseToml(text) {
        .Ok(second) => {
            if emitJson(first) == emitJson(second) {
                println("PASS \(name)")
            } else {
                println("FAIL \(name): \(emitJson(first)) became \(emitJson(second)) via\n\(text)")
            }
        },
        .Err(e) => println("FAIL \(name): re-parse failed: \(e.description())\n\(text)")
    }
}

func keyChecks() {
    parses("bare, quoted and literal keys", "a = 1\n\"b c\" = 2\n'd.e' = 3\n", "{\"a\":1,\"b c\":2,\"d.e\":3}");
    parses("dotted keys nest", "a.b = 1\na.c = 2\n", "{\"a\":{\"b\":1,\"c\":2}}");
    parses("dotted keys allow spaces", "a . b = 1\n", "{\"a\":{\"b\":1}}");
    parses("keys keep document order", "z = 1\na = 2\nm = 3\n", "{\"z\":1,\"a\":2,\"m\":3}");
    rejects("duplicate key", "a = 1\na = 2\n", "line 2, column 1: duplicate key 'a'");
    rejects("dotted key into a value", "a = 1\na.b = 2\n", "line 2, column 1: 'a' is already a value and cannot hold keys");
    rejects("missing value", "a =\n", "line 1, column 4: expected a value");
    rejects("two pairs on one line", "a = 1 b = 2\n", "line 1, column 7: expected a newline after the value");
}

func tableChecks() {
    parses("nested headers", "[a.b]\nc = 1\n[a]\nd = 2\n", "{\"a\":{\"b\":{\"c\":1},\"d\":2}}");
    parses("quoted header keys", "[\"x y\".z]\nk = 1\n", "{\"x y\":{\"z\":{\"k\":1}}}");
    parses("array of tables", "[[p]]\nn = 1\n[[p]]\nn = 2\n", "{\"p\":[{\"n\":1},{\"n\":2}]}");
    parses("subtable of the last array element", "[[p]]\nn = 1\n[p.q]\nm = 2\n", "{\"p\":[{\"n\":1,\"q\":{\"m\":2}}]}");
    parses("empty table", "[a]\n", "{\"a\":{}}");
    rejects("table defined twice", "[a]\n[a]\n", "line 2, column 1: table 'a' is defined twice");
    rejects("header reopens a value", "a = 1\n[a]\n", "line 2, column 1: 'a' is already defined and is not a table");
    rejects("array header on a table", "[a]\n[[a]]\n", "line 2, column 1: 'a' is already defined and is not an array of tables");
    rejects("header reopens an inline table", "a = {b = 1}\n[a.c]\n", "line 2, column 1: 'a' is already a value and cannot hold keys");
}

func stringChecks() {
    parses("basic escapes", "s = \"a\\tb\\n\\\"q\\\" \\u00e9 \\U0001F600\"\n", "{\"s\":\"a\\tb\\n\\\"q\\\" é 😀\"}");
    parses("literal string keeps backslashes", "p = 'C:\\dir\\n'\n", "{\"p\":\"C:\\\\dir\\\\n\"}");
    parses("multiline basic trims the first newline", "s = \"\"\"\nline1\nline2\"\"\"\n", "{\"s\":\"line1\\nline2\"}");
    parses("line-ending backslash", "s = \"\"\"one \\\n    two\"\"\"\n", "{\"s\":\"one two\"}");
    parses("quotes before the closing delimiter", "s = \"\"\"a\"\"\"\"\"\n", "{\"s\":\"a\\\"\\\"\"}");
    parses("multiline literal", "s = '''\nraw \\n\n'''\n", "{\"s\":\"raw \\\\n\\n\"}");
    rejects("unterminated string", "s = \"abc\n", "line 1, column 5: unterminated string or control character in string");
    rejects("bad escape", "s = \"\\q\"\n", "line 1, column 6: invalid escape sequence");
}

func numberChecks() {
    parses("integers", "a = +99\nb = -17\nc = 1_000\nd = 0\n", "{\"a\":99,\"b\":-17,\"c\":1000,\"d\":0}");
    parses("hex, octal, binary", "h = 0xDEAD_beef\no = 0o755\nb = 0b1101\n", "{\"h\":3735928559,\"o\":493,\"b\":13}");
    parses("floats", "a = 3.14\nb = -0.01\nc = 5e+22\nd = 6.626e-34\n", "{\"a\":3.14,\"b\":-0.01,\"c\":5e22,\"d\":6.626e-34}");
    parses("inf and nan are floats", "a = inf\nb = -inf\nc = nan\n", "{\"a\":null,\"b\":null,\"c\":null}");
    rejects("leading zero", "a = 012\n", "line 1, column 5: invalid number '012'");
    rejects("misplaced underscore", "a = 1__2\n", "line 1, column 5: invalid number '1__2'");
    rejects("float without digits after the point", "a = 1.\n", "line 1, column 5: invalid number '1.'");
}

func dateChecks() {
    parses("offset date-time", "t = 1979-05-27T07:32:00Z\n", "{\"t\":\"1979-05-27T07:32:00Z\"}");
    parses("space separator becomes T", "t = 1979-05-27 00:32:00.999999-07:00\n", "{\"t\":\"1979-05-27T00:32:00.999999-07:00\"}");
    parses("local date and time", "d = 1979-05-27\nt = 07:32:00\n", "{\"d\":\"1979-05-27\",\"t\":\"07:32:00\"}");
    rejects("bad date", "d = 1979-5-27\n", "line 1, column 5: invalid date or time");
}

func arrayChecks() {
    parses("multiline array with comments and trailing comma", "a = [\n  1, # one\n  2,\n]\n", "{\"a\":[1,2]}");
    parses("nested and mixed arrays", "a = [[1, 2], [\"x\"], []]\n", "{\"a\":[[1,2],[\"x\"],[]]}");
    parses("inline tables", "p = { x = 1, y.z = 2 }\n", "{\"p\":{\"x\":1,\"y\":{\"z\":2}}}");
    parses("array of inline tables", "a = [{ n = 1 }, { n = 2 }]\n", "{\"a\":[{\"n\":1},{\"n\":2}]}");
    rejects("unclosed array", "a = [1, 2\n", "line 2, column 1: expected ',' or ']' in array");
}

func emitChecks() {
    let doc = Value.Obj([
        "name": Value.Str("pkg"),
        "missing": Value.Null,
        "deps": Value.Obj(["a b": Value.Obj(["path": Value.Str("..")])]),
        "bin": Value.Arr([Value.Obj(["name": Value.Str("x")]), Value.Obj(["name": Value.Str("y")])]),
    ]);
    match emitToml(doc) {
        .Ok(text) => {
            let want = "name = \"pkg\"\n\n[deps.\"a b\"]\npath = \"..\"\n\n[[bin]]\nname = \"x\"\n\n[[bin]]\nname = \"y\"\n";
            if text == want {
                println("PASS emit sections, quoted header keys, omitted null")
            } else {
                println("FAIL emit sections: got\n\(text)")
            }
        },
        .Err(e) => println("FAIL emit sections: \(e.description())")
    };
    match emitToml(Value.Obj(["s": Value.Str("a\u{01}b")])) {
        .Ok(text) => {
            if text == "s = \"a\\u0001b\"\n" { println("PASS emit escapes control characters") } else { println("FAIL emit escapes control characters: \(text)") }
        },
        .Err(e) => println("FAIL emit escapes control characters: \(e.description())")
    };
    if emitToml(Value.Obj(["n": Value.UInt(18446744073709551615)])).isErr {
        println("PASS emit rejects integers above Int64")
    } else {
        println("FAIL emit rejects integers above Int64")
    }

    roundTrips("round trip: manifest", "[package]\nname = \"flock\"\nversion = \"0.1.0\"\n\n[dependencies]\nquill = { path = \"../quill\" }\n\n[build]\nlink = [\"ssl\", \"crypto\"]\n");
    roundTrips("round trip: arrays of tables with subtables", "[[a]]\nx = 1\n[a.b]\ny = 2\n[[a]]\nx = 3\n");
    roundTrips("round trip: strings and floats", "s = \"tab\\there\"\nf = 1.0\ng = -inf\nh = 1e10\n");
}

@main
func main() -> Int64 {
    keyChecks();
    tableChecks();
    stringChecks();
    numberChecks();
    dateChecks();
    arrayChecks();
    emitChecks();
    0
}
