// quill checks: the Value model, built-in conformances, error paths, and
// the JSON and TOML formats on top of them. Prints one PASS/FAIL line per
// check.

module quill.tests

import quill.value.(Value)
import quill.object.(Object)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize, extract, extractOptional)
import quill.error.(SerializeError, DeserializeError)
import quill.format.(Format)
import quill.json.(Json, fromJson, toJson)
import quill.json.emitter.(emitJson)
import quill.toml.(Toml, fromToml)

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

func check(name: String, ok: Bool) {
    if ok {
        println("PASS \(name)")
    } else {
        println("FAIL \(name)")
    }
}

func checkEqual(name: String, got: String, want: String) {
    if got == want {
        println("PASS \(name)")
    } else {
        println("FAIL \(name): got \(got), want \(want)")
    }
}

/// The error text from a failed decode, or "ok" when it succeeded.
func errorText[T](result: T throws DeserializeError) -> String {
    match result {
        .Ok(_) => "ok",
        .Err(e) => e.description()
    }
}

// ---------------------------------------------------------------------------
// Types under test
// ---------------------------------------------------------------------------

struct Server: Deserialize {
    var host: String
    var port: UInt16
    var weight: Float32?

    static func fromValue(value: Value) -> Server throws DeserializeError {
        let host = try extract[String](from: value, "host");
        let port = try extract[UInt16](from: value, "port");
        let weight = try extractOptional[Float32](from: value, "weight");
        Server(host: host, port: port, weight: weight)
    }
}

struct Config: Deserialize {
    var name: String
    var servers: [Server]

    static func fromValue(value: Value) -> Config throws DeserializeError {
        let name = try extract[String](from: value, "name");
        let servers = try extract[[Server]](from: value, "servers");
        Config(name: name, servers: servers)
    }
}

/// Encodes then decodes through any format, whatever its `Encoded` type.
func roundTrip[F](value: Value) -> Value throws DeserializeError where F: Format {
    guard let .Ok(encoded) = F.encode(value) else {
        throw DeserializeError.custom("encode failed")
    }
    F.decode(encoded)
}

// ---------------------------------------------------------------------------
// Checks
// ---------------------------------------------------------------------------

func objectChecks() {
    var obj: Object = ["zeta": Value.Int(1), "alpha": Value.Int(2)];
    let _ = obj.insert("mid", Value.Int(3));
    checkEqual("object keeps insertion order", "\(obj.keys)", "[zeta, alpha, mid]");

    let replaced = obj.insert("zeta", Value.Int(9));
    check("object insert returns the old value", replaced.isSome);
    checkEqual("object replace keeps position", "\(obj.keys)", "[zeta, alpha, mid]");

    let _ = obj.remove("zeta");
    checkEqual("object remove shifts later keys", "\(obj.keys)", "[alpha, mid]");
    check("object lookup after remove", obj("mid")?.asInt() == .Some(3) and not obj.contains("zeta"));
}

func jsonChecks() {
    let source = "{\"zeta\":1,\"alpha\":[true,null],\"mid\":{\"b\":2,\"a\":1}}";
    match Json.decode(source) {
        .Ok(v) => checkEqual("json round trip keeps key order", emitJson(v), source),
        .Err(e) => check("json round trip keeps key order: \(e.description())", false)
    };

    let big = "18446744073709551615";
    match Json.decode(big) {
        .Ok(v) => {
            check("json integer above Int64.max is .UInt", v.asUInt() == .Some(UInt64.maxValue) and v.asInt().isNone);
            checkEqual("json .UInt emits exactly", emitJson(v), big)
        },
        .Err(e) => check("json integer above Int64.max: \(e.description())", false)
    };
    check("json integer above UInt64.maxValue is rejected", Json.decode("18446744073709551616").isErr);

    let asUnsigned: UInt64 throws DeserializeError = fromJson(big);
    check("UInt64 decodes from .UInt", asUnsigned.ok() == .Some(UInt64.maxValue));
    let asSigned: Int64 throws DeserializeError = fromJson(big);
    checkEqual("Int64 rejects .UInt", errorText(asSigned), "deserialize error: invalid value: 18446744073709551615 is out of range for Int64");

    let bytes = Value.Bytes([0, 127, 255]);
    checkEqual("json writes bytes as an integer array", emitJson(bytes), "[0,127,255]");
    let back: [UInt8] throws DeserializeError = fromJson(emitJson(bytes));
    check("json bytes decode into [UInt8]", back.ok() == .Some([0, 127, 255]));

    match roundTrip[Json](Value.Obj(["k": Value.Str("v")])) {
        .Ok(v) => check("generic Format round trip", v.value(for: "k")?.asString() == .Some("v")),
        .Err(e) => check("generic Format round trip: \(e.description())", false)
    };
}

func conformanceChecks() {
    let small: Int8 throws DeserializeError = fromJson("-128");
    check("Int8 decodes in range", small.ok() == .Some(-128));
    let tooBig: Int8 throws DeserializeError = fromJson("128");
    checkEqual("Int8 rejects out of range", errorText(tooBig), "deserialize error: invalid value: 128 is out of range for Int8");
    let negative: UInt32 throws DeserializeError = fromJson("-1");
    checkEqual("UInt32 rejects negative", errorText(negative), "deserialize error: invalid value: -1 is out of range for UInt64");

    let narrow: [Int32] = [1, -2];
    check("Int32 serializes to .Int", toJson(narrow).ok() == .Some("[1,-2]"));
    let unsigned: UInt64 = UInt64.maxValue;
    check("UInt64 above Int64.max serializes to .UInt", unsigned.toValue().ok().map { it.asUInt() } == .Some(.Some(UInt64.maxValue)));
    let half: Float32 = 0.5;
    check("Float32 serializes exactly", toJson(half).ok() == .Some("0.5"));

    let dict: [String: Int64] throws DeserializeError = fromJson("{\"a\":1,\"b\":2}");
    match dict {
        .Ok(d) => check("Dictionary deserializes", d("a") == .Some(1) and d("b") == .Some(2) and d.count == 2),
        .Err(e) => check("Dictionary deserializes: \(e.description())", false)
    };
}

func pathChecks() {
    let nested: [[Int64]] throws DeserializeError = fromJson("[[1],[2,\"x\"]]");
    checkEqual("array errors carry the index path", errorText(nested), "deserialize error at 1.1: type mismatch: expected int, got string");

    let dict: [String: Bool] throws DeserializeError = fromJson("{\"on\":true,\"off\":0}");
    checkEqual("dictionary errors carry the key path", errorText(dict), "deserialize error at off: type mismatch: expected bool, got int");

    let source = "{\"name\":\"prod\",\"servers\":[{\"host\":\"a\",\"port\":80},{\"host\":\"b\",\"port\":70000}]}";
    let config: Config throws DeserializeError = fromJson(source);
    checkEqual("struct errors carry the field path", errorText(config), "deserialize error at servers.1.port: invalid value: 70000 is out of range for UInt16");

    let good = "{\"name\":\"prod\",\"servers\":[{\"host\":\"a\",\"port\":80,\"weight\":0.5}]}";
    match fromJson[Config](good) {
        .Ok(c) => check("struct decodes with optional field", c.servers(0).port == 80 and c.servers(0).weight == .Some(0.5)),
        .Err(e) => check("struct decodes with optional field: \(e.description())", false)
    };
}

func tomlChecks() {
    let source = "zeta = 1\nalpha = \"x\"\n\n[table]\nb = 2\na = 1\n";
    match Toml.decode(source) {
        .Ok(v) => {
            checkEqual("toml keeps key order", "\(v.asObject()?.keys)", "Some([zeta, alpha, table])");
            match Toml.encode(v) {
                .Ok(text) => checkEqual("toml round trip keeps key order", text, source),
                .Err(e) => check("toml round trip: \(e.description())", false)
            }
        },
        .Err(e) => check("toml keeps key order: \(e.description())", false)
    };

    let server: Server throws DeserializeError = fromToml("host = \"h\"\nport = 8080\n");
    check("fromToml decodes a struct", server.ok().map { it.port } == .Some(8080));
}

// `.Text` parses into whatever the target asks for; `.Str` stays strict.
func textChecks() {
    check("Text into Int64", Int64.fromValue(Value.Text("-42")).ok() == .Some(-42));
    check("Text into UInt16", UInt16.fromValue(Value.Text("8080")).ok() == .Some(8080));
    check("Text into Float64", Float64.fromValue(Value.Text("2.5")).ok() == .Some(2.5));
    check("Text into Bool", Bool.fromValue(Value.Text("true")).ok() == .Some(true));
    check("Text into String keeps leading zeros", String.fromValue(Value.Text("02134")).ok() == .Some("02134"));
    let blank: Int64? throws DeserializeError = Optional[Int64].fromValue(Value.Text(""));
    check("empty Text is null for an Optional", blank.ok() == .Some(null));
    let blankString: String? throws DeserializeError = Optional[String].fromValue(Value.Text(""));
    check("empty Text is null for an Optional String", blankString.ok() == .Some(null));
    checkEqual("bad Text names the text", errorText(Int64.fromValue(Value.Text("12a"))), "deserialize error: invalid value: expected int, got '12a'");
    checkEqual("Text out of range", errorText(Int8.fromValue(Value.Text("300"))), "deserialize error: invalid value: 300 is out of range for Int8");
    checkEqual("negative Text into unsigned", errorText(UInt64.fromValue(Value.Text("-1"))), "deserialize error: invalid value: -1 is out of range for UInt64");
    checkEqual("huge Text into Int64", errorText(Int64.fromValue(Value.Text("18446744073709551615"))), "deserialize error: invalid value: 18446744073709551615 is out of range for Int64");
    checkEqual("Bool Text is exact", errorText(Bool.fromValue(Value.Text("yes"))), "deserialize error: invalid value: expected bool, got 'yes'");
    checkEqual("Str stays strict", errorText(Int64.fromValue(Value.Str("42"))), "deserialize error: type mismatch: expected int, got string");
    let fromObject: Int64? throws DeserializeError = extractOptional[Int64](from: Value.Obj(["n": Value.Text("")]), "n");
    check("extractOptional treats empty Text as null", fromObject.ok() == .Some(null));
    checkEqual("Text encodes as a string", toJson(Value.Text("7")).unwrap(or: "error"), "\"7\"");
}

@main
func main() -> Int64 {
    textChecks();
    objectChecks();
    jsonChecks();
    conformanceChecks();
    pathChecks();
    tomlChecks();
    0
}
