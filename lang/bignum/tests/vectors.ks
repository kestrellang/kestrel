// Checks bignum against the known answers in vectors.txt, which
// gen_vectors.py computes with Python's int, fractions and decimal.
// Usage: vectors <path/to/vectors.txt>
module bignum.tests.vectors

import bignum.(BigInt, Decimal, RoundingMode)

/// Parses a test operand that the generator wrote.
func big(text: String) -> BigInt {
    if let .Some(v) = BigInt(parsing: text) { v } else { fatalError("bad BigInt operand \(text)") }
}

func dec(text: String) -> Decimal {
    if let .Some(v) = Decimal(parsing: text) { v } else { fatalError("bad Decimal operand \(text)") }
}

func int(text: String) -> Int64 {
    if let .Some(v) = Int64(parsing: text) { v } else { fatalError("bad Int64 operand \(text)") }
}

func mode(name: String) -> RoundingMode {
    match name {
        "HalfEven" => .HalfEven,
        "HalfUp" => .HalfUp,
        "HalfDown" => .HalfDown,
        "Down" => .Down,
        "Up" => .Up,
        "Floor" => .Floor,
        "Ceiling" => .Ceiling,
        _ => fatalError("bad rounding mode \(name)")
    }
}

/// Runs one vector's operation on its operands `f(1)...` and returns the
/// result as text, in the generator's spelling.
func evaluate(f: Array[String]) -> String {
    match f(0) {
        "add" => (big(f(1)) + big(f(2))).toString(),
        "sub" => (big(f(1)) - big(f(2))).toString(),
        "mul" => (big(f(1)) * big(f(2))).toString(),
        "div" => (big(f(1)) / big(f(2))).toString(),
        "rem" => (big(f(1)) % big(f(2))).toString(),
        "mod" => big(f(1)).modulo(by: big(f(2))).toString(),
        "and" => (big(f(1)) & big(f(2))).toString(),
        "or" => (big(f(1)) | big(f(2))).toString(),
        "xor" => (big(f(1)) ^ big(f(2))).toString(),
        "not" => (!big(f(1))).toString(),
        "shl" => (big(f(1)) << int(f(2))).toString(),
        "shr" => (big(f(1)) >> int(f(2))).toString(),
        "lt" => (big(f(1)) < big(f(2))).formatted(),
        "radix" => big(f(1)).toString(radix: int(f(2))),
        "parse" => if let .Some(v) = BigInt(parsing: f(1), radix: int(f(2))) { v.toString() } else { "parse failed" },
        "pow" => big(f(1)).pow(int(f(2))).toString(),
        "modpow" => big(f(1)).modPow(big(f(2)), modulus: big(f(3))).toString(),
        "modinv" => if let .Some(v) = big(f(1)).modInverse(modulus: big(f(2))) { v.toString() } else { "none" },
        "gcd" => big(f(1)).gcd(big(f(2))).toString(),
        "isqrt" => big(f(1)).isqrt().toString(),
        "asuintn" => big(f(1)).asUintN(int(f(2))).toString(),
        "asintn" => big(f(1)).asIntN(int(f(2))).toString(),
        "float" => Float64(rounding: big(f(1))).bitPattern.formatted(),
        "dadd" => (dec(f(1)) + dec(f(2))).toString(),
        "dsub" => (dec(f(1)) - dec(f(2))).toString(),
        "dmul" => (dec(f(1)) * dec(f(2))).toString(),
        "ddiv" => (dec(f(1)) / dec(f(2))).toString(),
        "drem" => (dec(f(1)) % dec(f(2))).toString(),
        "dlt" => (dec(f(1)) < dec(f(2))).formatted(),
        "ddivscale" => dec(f(1)).divided(by: dec(f(2)), scale: int(f(3)), rounding: mode(f(4))).toString(),
        "dround" => dec(f(1)).rounded(scale: int(f(2)), rounding: mode(f(3))).toString(),
        "dfmt" => {
            var options = FormatOptions.default();
            options.precision = .Some(int(f(2)));
            dec(f(1)).formatted(options)
        },
        _ => "unknown op \(f(0))"
    }
}

@main
func main() -> Int64 {
    let args = Process.arguments();
    if args.count < 2 {
        println("usage: vectors <vectors.txt>");
        return 2;
    }
    guard let .Ok(text) = File.readText(Path(args(1))) else {
        println("cannot read \(args(1))");
        return 2;
    }
    var total: Int64 = 0;
    var failures: Int64 = 0;
    for line in text.split(by: "\n") {
        if line.isEmpty { continue; }
        let fields = line.split(by: "\t").collect();
        let want = fields(fields.count - 1);
        let got = evaluate(fields);
        total = total + 1;
        if got != want {
            failures = failures + 1;
            if failures <= 20 { println("FAIL \(fields(0)) line \(total): got \(got), want \(want)"); }
        }
    }
    println("\(total - failures)/\(total) vectors passed");
    if failures == 0 { 0 } else { 1 }
}
