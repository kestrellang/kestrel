# Bignum

Arbitrary-precision integers and decimals for Kestrel, in pure Kestrel. `BigInt` never overflows. `Decimal` does exact base-10 arithmetic for money and other values that must not pick up binary floating-point error.

## Installation

```toml
[dependencies]
bignum = { path = "../../lang/bignum" }
```

## Usage

```kestrel
import bignum.(BigInt, Decimal, RoundingMode)

var n: BigInt = 1;
for i in 1..=30 { n *= i; }
println("\(n)");                          // 265252859812191058636308480000000

let p: BigInt = "0xffffffffffffffffffffffff";   // past Int64? use a string literal
println("\(p + 1:#x)");                   // 0x1000000000000000000000000

let price: Decimal = "19.99";
let tax: Decimal = 0.0825;                // float literals convert to what you wrote
let taxed: Decimal = price * 3 * tax;   // annotated: inference can't pick the `*` overload yet
let total = price * 3 + taxed.rounded(scale: 2, rounding: .HalfUp);
println("\(total)");                      // 64.92
println("\(total / 7:.2)");               // 9.27
```

## API

| Type | What it is |
|---|---|
| **BigInt** | Signed integer of any size. Literals: `let n: BigInt = 42` or `= "123…"` / `"0xff…"` |
| **Decimal** | `coefficient · 10^-scale`, with any number of digits. Literals: `= 3`, `= 19.99`, `= "19.99"` |
| **RoundingMode** | `.HalfEven` (default), `.HalfUp`, `.HalfDown`, `.Down`, `.Up`, `.Floor`, `.Ceiling` |

Both types are `SignedNumeric`, `Comparable`, `Hashable`, `Formattable` and `Defaultable`, and support `+ - * / %`, unary `-`, and the compound assignments. An `Int64` works as the right-hand operand of the arithmetic operators (`n *= i`, `price * qty`). On the left it needs `BigInt(from:)` or `Decimal(from:)`, because conforming `Int64` itself would make std's own `x.add(1)` calls ambiguous. Integer literals work on either side.

### BigInt

- `/` and `%` truncate toward zero, like `Int64` and JavaScript. `modulo(by:)` always returns a value in `0..<|m|`.
- `& | ^ ! << >>` act on an infinitely sign-extended two's complement value, as in JavaScript and Python. `>>` rounds toward negative infinity.
- Conversions:
  - `BigInt(from:)` takes any fixed-width integer.
  - `Int64` and `UInt64` convert back with `exactly:`, `truncating:` or `clamping:`.
  - `Float64(rounding:)` is correctly rounded.
  - `BigInt(exactly:)` and `BigInt(truncating:)` take a `Float64`.
- Text:
  - `BigInt(parsing:)` reads decimal, `0x`, `0o` and `0b` values, with an optional sign and `_` separators.
  - `BigInt(parsing:radix:)` and `toString(radix:)` work for radix 2 through 36.
  - Interpolation honors `x`, `X`, `o`, `b`, `#`, width, fill and sign.
- Number theory: `pow`, `modPow` (not constant-time), `modInverse`, `gcd`, `lcm`, `isqrt`, `bitLength`, `testBit`, `asIntN` and `asUintN` (as in JavaScript), `toBytesBigEndian` and `init(fromBytesBigEndian:)`.

### Decimal

- `+`, `-` and `*` are exact. The result's scale is the larger of the two scales for addition and subtraction, and their sum for multiplication.
- `divided(by:scale:rounding:)` rounds to a scale you choose.
- `/` keeps 28 significant digits with half-even rounding, and drops trailing zeros from a quotient that fits. This matches Python's `decimal` at its default precision.
- `coefficient` and `scale` read the representation: `19.99` is `1999` and `2`.
- `rounded(scale:rounding:)`, `normalized()` and `toBigInt(rounding:)` round or reshape a value.
- Equality, ordering and hashing go by value, so `1.0 == 1.00`, but the scale is kept for printing (`19.90` prints as `19.90`).
- `\(x:.2)` rounds half to even, or pads, to 2 places. Width, fill, alignment and sign work as they do for integers.
- Text: `Decimal(parsing:)` reads `-12.340`, `6.02e23` and `1.5E-3`.
- Floats:
  - `Decimal(rounding: f)` gives the shortest decimal that reads back as `f`: 0.1 becomes `0.1`.
  - `Decimal(exactly: f)` gives every digit of the binary value.
  - `Float64(rounding: d)` converts back.

## Representation and performance

Magnitudes are base-2^32 limbs stored in `UInt64`s, so a limb product plus carries never overflows. Multiplication switches from schoolbook to Karatsuba at 32 limbs, and division uses Knuth's Algorithm D. With `-O 2`, a 2048-bit `modPow` takes well under a second. Printing is quadratic in the number of digits, which is fine for numbers of up to tens of thousands of digits.

## Tests

```sh
lang/bignum/tests/run.sh               # examples.ks, then 3,360 known-answer vectors
python3 lang/bignum/tests/gen_vectors.py > lang/bignum/tests/vectors.txt   # regenerate
```

The vectors come from Python's `int`, `fractions` and `decimal`. They cover every operator and both signs, operands up to 8,000 bits (enough to exercise Karatsuba and long division), every rounding mode on ties, and `Float64` conversion compared bit for bit.
