#!/usr/bin/env python3
"""Generates vectors.txt: known-answer checks for bignum, computed with
Python's int, fractions and decimal modules. Each line is
`op<TAB>arg...<TAB>expected`; vectors.ks reads and checks them. Re-run
after changing the cases:

    python3 lang/bignum/tests/gen_vectors.py > lang/bignum/tests/vectors.txt
"""
import random
import struct
import sys
from decimal import Decimal, Context, getcontext, ROUND_HALF_EVEN, ROUND_HALF_UP, ROUND_HALF_DOWN, \
    ROUND_DOWN, ROUND_UP, ROUND_FLOOR, ROUND_CEILING, localcontext
from fractions import Fraction
from math import gcd, isqrt

sys.set_int_max_str_digits(100000)
rng = random.Random(20261211)
lines = []


def emit(op, *fields):
    lines.append("\t".join([op] + [str(f) for f in fields]))


def rand_int(max_bits):
    bits = rng.randint(1, max_bits)
    n = rng.getrandbits(bits)
    # Bias toward edge patterns: all-ones runs and limb boundaries.
    if rng.random() < 0.15:
        n = (1 << bits) - 1
    if rng.random() < 0.1:
        n = 1 << rng.choice([31, 32, 63, 64, 95, 96, 127, 128])
    return -n if rng.random() < 0.5 else n


def trunc_div(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


def to_radix(a, radix):
    digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    n, out = abs(a), ""
    while n:
        out = digits[n % radix] + out
        n //= radix
    return ('-' if a < 0 else '') + (out or "0")


# --- BigInt arithmetic -------------------------------------------------------
sizes = [8, 40, 70, 130, 400, 1500]
for i in range(150):
    a = rand_int(rng.choice(sizes))
    b = rand_int(rng.choice(sizes))
    emit("add", a, b, a + b)
    emit("sub", a, b, a - b)
    emit("mul", a, b, a * b)
    if b != 0:
        q = trunc_div(a, b)
        emit("div", a, b, q)
        emit("rem", a, b, a - q * b)
        emit("mod", a, b, a % abs(b))
    emit("and", a, b, a & b)
    emit("or", a, b, a | b)
    emit("xor", a, b, a ^ b)
    emit("not", a, ~a)
    s = rng.randint(0, 200)
    emit("shl", a, s, a << s)
    emit("shr", a, s, a >> s)
    emit("lt", a, b, str(a < b).lower())

# Karatsuba-sized balanced products and the divisions that undo them.
for i in range(12):
    bits = rng.choice([1100, 2048, 3000, 8000])
    a = rng.getrandbits(bits) | (1 << (bits - 1))
    b = rng.getrandbits(bits) | (1 << (bits - 1))
    if i % 2:
        a = -a
    emit("mul", a, b, a * b)
    emit("div", a * b + 12345, b, trunc_div(a * b + 12345, b))

# Radix printing and parsing.
for radix in [2, 3, 7, 8, 10, 16, 36]:
    for _ in range(4):
        a = rand_int(400)
        emit("radix", a, radix, to_radix(a, radix))
        emit("parse", to_radix(a, radix), radix, a)

# Number theory.
for i in range(25):
    a = rand_int(300)
    e = rng.randint(0, 40)
    emit("pow", a, e, a ** e)
for i in range(20):
    m = abs(rand_int(rng.choice([64, 256, 1024, 2048]))) | 1
    base = rand_int(600)
    e = abs(rand_int(1024))
    emit("modpow", base, e, m, pow(base, e, m))
    try:
        emit("modinv", base, m, pow(base, -1, m))
    except ValueError:
        emit("modinv", base, m, "none")
for i in range(20):
    a = rand_int(800)
    b = rand_int(800)
    emit("gcd", a, b, gcd(a, b))
    emit("isqrt", abs(a), isqrt(abs(a)))
for i in range(25):
    a = rand_int(200)
    n = rng.randint(1, 130)
    u = a % (1 << n)
    emit("asuintn", a, n, u)
    emit("asintn", a, n, u - (1 << n) if u >> (n - 1) else u)

# Float64 rounding, compared bit for bit.
for i in range(40):
    a = rand_int(rng.choice([54, 60, 64, 100, 1030]))
    if i < 4:
        a = [2**53 + 1, 2**53 + 3, 2**54 + 2, -(2**64 - 1)][i]
    try:
        f = float(a)
    except OverflowError:
        f = float('-inf') if a < 0 else float('inf')
    emit("float", a, struct.unpack('<Q', struct.pack('<d', f))[0])

# --- Decimal -----------------------------------------------------------------
modes = {
    "HalfEven": ROUND_HALF_EVEN, "HalfUp": ROUND_HALF_UP, "HalfDown": ROUND_HALF_DOWN,
    "Down": ROUND_DOWN, "Up": ROUND_UP, "Floor": ROUND_FLOOR, "Ceiling": ROUND_CEILING,
}
exact = Context(prec=100000)
# Operands and rounding helpers must not round at the default 28 digits.
getcontext().prec = 100000


def rand_dec():
    digits = rng.randint(1, rng.choice([4, 12, 30, 60]))
    coeff = rng.randint(0, 10 ** digits)
    scale = rng.randint(0, min(digits + 3, 20))
    d = Decimal(coeff).scaleb(-scale)
    return -d if rng.random() < 0.5 else d


def plain(d):
    # Decimal has no negative zero; Python's quantize can produce one.
    text = format(d, 'f')
    return text[1:] if d == 0 and text.startswith('-') else text


def round_fraction(x, scale, mode):
    """`x` rounded to `scale` places by `mode`. Only the floor and how the
    leftover compares with 1/2 matter, so a stand-in fraction of 0.25, 0.5
    or 0.75 lets Decimal.quantize do the rounding exactly."""
    scaled = x * 10 ** scale
    q = scaled.numerator // scaled.denominator
    frac = scaled - q
    d = Decimal(q)
    if frac:
        half = Fraction(1, 2)
        d += Decimal("0.5") if frac == half else Decimal("0.25") if frac < half else Decimal("0.75")
    return d.quantize(Decimal(1), rounding=mode, context=exact).scaleb(-scale)


for i in range(120):
    a, b = rand_dec(), rand_dec()
    pa, pb = plain(a), plain(b)
    emit("dadd", pa, pb, plain(exact.add(a, b)))
    emit("dsub", pa, pb, plain(exact.subtract(a, b)))
    emit("dmul", pa, pb, plain(exact.multiply(a, b)))
    emit("dlt", pa, pb, str(a < b).lower())
    if b != 0:
        with localcontext() as c:
            c.prec = 28
            c.rounding = ROUND_HALF_EVEN
            emit("ddiv", pa, pb, plain(a / b))
        emit("drem", pa, pb, plain(exact.remainder(a, b)))
        name, mode = rng.choice(list(modes.items()))
        scale = rng.randint(0, 12)
        emit("ddivscale", pa, pb, scale, name, plain(round_fraction(Fraction(a) / Fraction(b), scale, mode)))
    name, mode = rng.choice(list(modes.items()))
    scale = rng.randint(0, 8)
    emit("dround", pa, scale, name, plain(a.quantize(Decimal(1).scaleb(-scale), rounding=mode, context=exact)))
    p = rng.randint(0, 6)
    emit("dfmt", pa, p, plain(a.quantize(Decimal(1).scaleb(-p), rounding=ROUND_HALF_EVEN, context=exact)))

# Ties: the cases that tell the rounding modes apart.
ties = [("2.5", 0), ("-2.5", 0), ("3.5", 0), ("-3.5", 0), ("2.51", 0), ("-2.49", 0),
        ("0.5", 0), ("-0.5", 0), ("0.05", 1), ("-1.005", 2)]
for value, scale in ties:
    for name, mode in modes.items():
        emit("dround", value, scale, name,
             plain(Decimal(value).quantize(Decimal(1).scaleb(-scale), rounding=mode)))

print("\n".join(lines))
