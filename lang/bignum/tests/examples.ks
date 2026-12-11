// Checks the bignum API as programs use it: literals, operators,
// interpolation, conversions and hashing. vectors.ks covers the arithmetic
// itself in bulk.
module bignum.tests.examples

import bignum.(BigInt, Decimal, RoundingMode)

struct Checker {
    var failures: Int64
    var total: Int64

    mutating func expect(label: String, got: String, want: String) {
        self.total = self.total + 1;
        if got != want {
            self.failures = self.failures + 1;
            println("FAIL \(label): got \(got), want \(want)");
        }
    }
}

func factorial(n: Int64) -> BigInt {
    var result: BigInt = 1;
    for i in 1..=n { result *= i; }
    result
}

@main
func main() -> Int64 {
    var c = Checker(failures: 0, total: 0);

    // BigInt literals and operators.
    c.expect("factorial", "\(factorial(30))", "265252859812191058636308480000000");
    let p: BigInt = "0xffffffffffffffffffffffff";
    c.expect("hex literal", "\(p + 1:#x)", "0x1000000000000000000000000");
    let big: BigInt = "-123_456_789_012_345_678_901_234_567_890";
    c.expect("underscores", "\(big)", "-123456789012345678901234567890");
    c.expect("width", "[\(BigInt(from: 42):>6)]", "[    42]");
    c.expect("zero fill", "\(BigInt(from: -42):06)", "-00042");
    c.expect("sign", "\(BigInt(from: 42):+)", "+42");
    c.expect("upper hex", "\(BigInt(from: 255):X)", "FF");
    c.expect("binary", "\(BigInt(from: 5):#b)", "0b101");
    c.expect("negate", "\(-big)", "123456789012345678901234567890");
    c.expect("trunc div", "\(BigInt(from: -7) / 2) \(BigInt(from: -7) % 2)", "-3 -1");
    c.expect("compare", "\(big < p) \(p == p) \(big != p)", "true true true");
    var x: BigInt = 5;
    x <<= 3;
    x |= 1;
    x -= 2;
    x %= 7;
    c.expect("compound", "\(x)", "4");
    c.expect("parse bad", "\(BigInt(parsing: "12a"))", "None");
    let i: Int64 = 7;
    c.expect("mixed int64", "\(p + i) \(p - i) \(p * i) \(p / i) \(p % i)", "79228162514264337593543950342 79228162514264337593543950328 554597137599850363154807652345 11318308930609191084791992905 0");
    c.expect("literal left", "\(2 * p) \(1 - p)", "158456325028528675187087900670 -79228162514264337593543950334");
    c.expect("parse prefix", "\(BigInt(parsing: "-0b1010"))", "Some(-10)");

    // Conversions.
    c.expect("int64 exact", "\(Int64(exactly: BigInt(from: Int64.minValue)))", "Some(-9223372036854775808)");
    c.expect("int64 overflow", "\(Int64(exactly: p))", "None");
    c.expect("int64 clamp", "\(Int64(clamping: big))", "-9223372036854775808");
    c.expect("uint64 trunc", "\(UInt64(truncating: BigInt(from: -1)))", "18446744073709551615");
    c.expect("from float", "\(BigInt(exactly: 1.0e20)) \(BigInt(exactly: 2.5)) \(BigInt(truncating: -2.5))", "Some(100000000000000000000) None -2");
    c.expect("bytes", "\(BigInt(fromBytesBigEndian: BigInt(from: 0x123456).toBytesBigEndian()))", "1193046");

    // Hashing: equal values share a dictionary key.
    var counts: [BigInt: Int64] = [:];
    counts(BigInt(from: 10)) = 1;
    counts(BigInt(parsing: "10")!) = 2;
    c.expect("hash", "\(counts.count) \(counts(BigInt(from: 10)))", "1 Some(2)");

    // Decimal: money-style use.
    let price: Decimal = "19.99";
    c.expect("price", "\(price)", "19.99");
    c.expect("times", "\(price * 3)", "59.97");
    c.expect("divide", "\(price * 3 / 7)", "8.567142857142857142857142857");
    c.expect("precision", "\(price * 3 / 7:.2)", "8.57");
    c.expect("pad", "[\(price:>8.1)]", "[    20.0]");
    let tax: Decimal = 0.0825;
    c.expect("float literal", "\(tax)", "0.0825");
    c.expect("tax", "\((price * tax).rounded(scale: 2, rounding: .HalfUp))", "1.65");
    let qty: Int64 = 3;
    c.expect("mixed qty", "\(price * qty) \(price + qty) \(price / qty:.2)", "59.97 22.99 6.66");
    c.expect("accessors", "\(price.coefficient) \(price.scale)", "1999 2");
    let int: Decimal = 3;
    c.expect("int literal", "\(int / 4)", "0.75");
    var total: Decimal = 0;
    for _ in 0..<10 { total += 0.1; }
    c.expect("no drift", "\(total) \(total == 1)", "1.0 true");
    c.expect("equal scales", "\(Decimal(parsing: "1.50")! == Decimal(parsing: "1.5")!)", "true");
    c.expect("keeps scale", "\(Decimal(parsing: "1.50")!)", "1.50");
    c.expect("exponent", "\(Decimal(parsing: "6.02e23")!) \(Decimal(parsing: "1.5E-3")!)", "602000000000000000000000 0.0015");
    c.expect("parse bad", "\(Decimal(parsing: "1.2.3")) \(Decimal(parsing: ".")) \(Decimal(parsing: "1e"))", "None None None");
    c.expect("exactly", "\(Decimal(exactly: 0.1)!)", "0.1000000000000000055511151231257827021181583404541015625");
    c.expect("to float", "\(Float64(rounding: price))", "19.99");
    c.expect("to bigint", "\(Decimal(parsing: "-2.7")!.toBigInt()) \(Decimal(parsing: "-2.7")!.toBigInt(rounding: .Floor))", "-2 -3");
    c.expect("remainder", "\(Decimal(parsing: "7.5")! % 2)", "1.5");
    c.expect("half even", "\(Decimal(parsing: "2.5")!.rounded(scale: 0)) \(Decimal(parsing: "3.5")!.rounded(scale: 0))", "2 4");
    c.expect("normalized", "\(Decimal(parsing: "1.500")!.normalized())", "1.5");

    var prices: [Decimal: String] = [:];
    prices(Decimal(parsing: "1.0")!) = "one";
    c.expect("decimal hash", "\(prices(Decimal(parsing: "1.00")!))", "Some(one)");

    println("\(c.total - c.failures)/\(c.total) examples passed");
    if c.failures == 0 { 0 } else { 1 }
}
