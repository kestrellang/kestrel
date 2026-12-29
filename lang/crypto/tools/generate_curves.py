#!/usr/bin/env python3
"""Writes src/ec/fields.ks: the NIST prime fields and curve parameters.

Curve operations spend their time in field multiplication, and holding an
element in a struct instead of an array makes that several times cheaper.
Kestrel has no fixed-size arrays to loop over, so the loops are unrolled
here. Run from lang/crypto: python3 tools/generate_curves.py
"""

CURVES = [
    dict(
        name="P256", title="P-256", field="P256Field", limbs=4, size=32, bits=256,
        aka="secp256r1, prime256v1",
        prime="2^256 - 2^224 + 2^192 + 2^96 - 1",
        p=2**256 - 2**224 + 2**192 + 2**96 - 1,
        n=0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551,
        b=0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b,
        gx=0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296,
        gy=0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5,
        oid=[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07], dotted="1.2.840.10045.3.1.7",
        kem=(0x10, "SHA256"),
    ),
    dict(
        name="P384", title="P-384", field="P384Field", limbs=6, size=48, bits=384,
        aka="secp384r1",
        prime="2^384 - 2^128 - 2^96 + 2^32 - 1",
        p=2**384 - 2**128 - 2**96 + 2**32 - 1,
        n=0xffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973,
        b=0xb3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef,
        gx=0xaa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7,
        gy=0x3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f,
        oid=[0x2b, 0x81, 0x04, 0x00, 0x22], dotted="1.3.132.0.34",
        kem=(0x11, "SHA384"),
    ),
    dict(
        name="P521", title="P-521", field="P521Field", limbs=9, size=66, bits=521,
        aka="secp521r1",
        prime="2^521 - 1",
        p=2**521 - 1,
        n=0x01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409,
        b=0x0051953eb9618e1c9a1f929a21a0b68540eea2da725b99b315f3b8b489918ef109e156193951ec7e937b1652c0bd3bb1bf073573df883d2c34f1ef451fd46b503f00,
        gx=0x00c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66,
        gy=0x011839296a789a3bc0045c8a5fb42c7d1bd998f54449579b446817afbd17273e662c97ee72995ef42640c550b9013fad0761353c7086a272c24088be94769fd16650,
        oid=[0x2b, 0x81, 0x04, 0x00, 0x23], dotted="1.3.132.0.35",
        kem=(0x12, "SHA512"),
    ),
]

W = 2**64


def limbs(value, count):
    return [(value >> (64 * i)) % W for i in range(count)]


def hexes(values):
    return [f"0x{v:016x}" for v in values]


def element(field, value, count):
    args = ", ".join(f"l{i}: {h}" for i, h in enumerate(hexes(limbs(value, count))))
    return f"{field}({args})"


def rows(items, per=3, indent=12):
    lines = [", ".join(items[i:i + per]) for i in range(0, len(items), per)]
    return (",\n" + " " * indent).join(lines)


def check(c):
    """Fails on a mistyped constant: G must be on the curve, and n·G = 0."""
    p, G = c["p"], (c["gx"], c["gy"])
    assert (G[1] ** 2 - G[0] ** 3 + 3 * G[0] - c["b"]) % p == 0, c["name"]

    def add(P, Q):
        if P is None or Q is None:
            return P or Q
        if P[0] == Q[0] and (P[1] + Q[1]) % p == 0:
            return None
        slope = (3 * P[0] ** 2 - 3) * pow(2 * P[1], -1, p) if P == Q else (Q[1] - P[1]) * pow(Q[0] - P[0], -1, p)
        x = (slope ** 2 - P[0] - Q[0]) % p
        return x, (slope * (P[0] - x) - P[1]) % p

    total = None
    for bit in bin(c["n"])[2:]:
        total = add(total, total)
        if bit == "1":
            total = add(total, G)
    assert total is None, c["name"]


def field_source(c):
    F, N, S, p = c["field"], c["limbs"], c["size"], c["p"]
    R = 2 ** (64 * N)
    P = hexes(limbs(p, N))
    neg = (-pow(p, -1, W)) % W
    r = range(N)
    o = []
    A = o.append
    A(f"/// An element of GF(p) for {c['title']}, p = {c['prime']}, in Montgomery")
    A(f"/// form (x·2^{64 * N} mod p) and always below p.")
    A(f"struct {F}: PrimeFieldElement {{")
    for i in r:
        A(f"    var l{i}: UInt64")
    A("")
    A(f"    static var byteCount: Int64 {{ {S} }}")
    A(f"    static var zero: {F} {{ {element(F, 0, N)} }}".replace("0x0000000000000000", "0"))
    A(f"    static var one: {F} {{")
    A(f"        {element(F, R % p, N)}")
    A("    }")
    A(f"    /// 2^{128 * N} mod p: multiplying by it converts into Montgomery form.")
    A(f"    static var rSquared: {F} {{")
    A(f"        {element(F, R * R % p, N)}")
    A("    }")
    A("")
    A(f"    init({', '.join(f'l{i} l{i}: UInt64' for i in r)}) {{")
    A("        " + " ".join(f"self.l{i} = l{i};" for i in r))
    A("    }")
    A("")
    A("    init(bytes bytes: &Slice[UInt8]) {")
    A(f"        let limbs = limbsFromBytes(bytes, {N});")
    A(f"        let plain = {F}({', '.join(f'l{i}: limbs({i})' for i in r)});")
    A("        // The first operand may be any value of this width; the result")
    A("        // is reduced.")
    A(f"        let encoded = plain.multiplied(by: {F}.rSquared);")
    A("        " + " ".join(f"self.l{i} = encoded.l{i};" for i in r))
    A("    }")
    A("")
    A("    func toBytes() -> Array[UInt8] {")
    A(f"        let plain = self.multiplied(by: {element(F, 1, N).replace('0x0000000000000000', '0').replace('0x0000000000000001', '1')});")
    A(f"        let limbs: [UInt64] = [{', '.join(f'plain.l{i}' for i in r)}];")
    if 8 * N == S:
        A("        bytesFromLimbs(limbs)")
    else:
        A(f"        bytesFromLimbs(limbs)({8 * N - S}..<{8 * N}).toOwned()")
    A("    }")
    A("")

    def select(a, d, m="mask"):
        return rows([f"l{i}: {a}{i} ^ ({m} & ({a}{i} ^ {d}{i}))" for i in r], 2)

    def reduce_tail(src, top):
        for i in r:
            b = "0" if i == 0 else f"borrow{i-1}"
            A(f"        let (d{i}, borrow{i}) = subtractBorrow({src}{i}, {P[i]}, {b});")
        A("        // Keep the difference unless it went negative with no overflow bit")
        A("        // to cover it.")
        A(f"        let mask = bitMask({top} | (1 ^ borrow{N-1}));")
        A(f"        {F}(")
        A("            " + select(src, "d"))
        A("        )")

    A(f"    func added(to o: {F}) -> {F} {{")
    for i in r:
        b = "0" if i == 0 else f"carry{i-1}"
        A(f"        let (s{i}, carry{i}) = addCarry(self.l{i}, o.l{i}, {b});")
    reduce_tail("s", f"carry{N-1}")
    A("    }")
    A("")
    A(f"    func subtracting(o: {F}) -> {F} {{")
    for i in r:
        b = "0" if i == 0 else f"borrow{i-1}"
        A(f"        let (d{i}, borrow{i}) = subtractBorrow(self.l{i}, o.l{i}, {b});")
    A("        // Add p back if that went negative.")
    A(f"        let mask = bitMask(borrow{N-1});")
    for i in r:
        b = "0" if i == 0 else f"carry{i-1}"
        carry = "_" if i == N - 1 else f"carry{i}"
        A(f"        let (r{i}, {carry}) = addCarry(d{i}, {P[i]} & mask, {b});")
    A(f"        {F}({', '.join(f'l{i}: r{i}' for i in r)})")
    A("    }")
    A("")
    A(f"    /// Montgomery multiplication, `self · o · 2^-{64 * N} mod p`: the loop in")
    A("    /// `Modulus.multiplied`, unrolled.")
    A(f"    func multiplied(by o: {F}) -> {F} {{")
    for k in r:
        A(f"        // Round {k}: add self·o.l{k}, then add m·p and drop the low limb.")
        for i in r:
            prev = "0" if k == 0 else f"v{k-1}x{i}"
            c0 = "0" if i == 0 else f"c{k}x{i-1}"
            A(f"        let (u{k}x{i}, c{k}x{i}) = multiplyAdd({prev}, self.l{i}, o.l{k}, {c0});")
        top = "0" if k == 0 else f"top{k-1}"
        A(f"        let (upper{k}, over{k}) = addCarry({top}, c{k}x{N-1}, 0);")
        A(f"        let m{k} = " + (f"u{k}x0;" if neg == 1 else f"u{k}x0.multiplyWrapping(0x{neg:016x});"))
        for i in r:
            c0 = "0" if i == 0 else f"k{k}x{i-1}"
            low = "_" if i == 0 else f"v{k}x{i-1}"
            A(f"        let ({low}, k{k}x{i}) = multiplyAdd(u{k}x{i}, m{k}, {P[i]}, {c0});")
        A(f"        let (v{k}x{N-1}, carry{k}) = addCarry(upper{k}, k{k}x{N-1}, 0);")
        A(f"        let top{k} = over{k}.addWrapping(carry{k});")
    reduce_tail(f"v{N-1}x", f"top{N-1}")
    A("    }")
    A("")
    A("    func inverted() -> " + F + " {")
    A("        // p - 2, most significant limb first.")
    A(f"        let exponent: [UInt64] = [{', '.join(reversed(hexes(limbs(p - 2, N))))}];")
    A("        self.power(exponent)")
    A("    }")
    A("")
    A("    var isZero: UInt64 {")
    A(f"        wordsAreEqual({' | '.join(f'self.l{i}' for i in r)}, 0)")
    A("    }")
    A("")
    A(f"    func isEqual(to o: {F}) -> UInt64 {{")
    A(f"        let difference = {' | '.join(f'(self.l{i} ^ o.l{i})' for i in r)};")
    A("        wordsAreEqual(difference, 0)")
    A("    }")
    A("")
    A(f"    func selected(other: {F}, when choice: UInt64) -> {F} {{")
    A("        let mask = bitMask(choice);")
    A(f"        {F}(")
    A("            " + rows([f"l{i}: self.l{i} ^ (mask & (self.l{i} ^ other.l{i}))" for i in r], 2))
    A("        )")
    A("    }")
    A("}")
    return "\n".join(o)


def curve_source(c):
    F, N, p, n = c["field"], c["limbs"], c["p"], c["n"]
    R = 2 ** (64 * N)
    mont = lambda v: element(F, v * R % p, N)
    arr = lambda v: ", ".join(hexes(limbs(v, N)))
    o = []
    A = o.append
    A(f"/// The NIST {c['title']} curve ({c['aka']}).")
    A("///")
    A(f"/// A marker for the type parameter of `ECPrivateKey[{c['name']}]` and the")
    A("/// other elliptic-curve types; it has no values of interest.")
    A(f"public struct {c['name']}: NISTCurve {{")
    A(f"    type Field = {F}")
    A("")
    A(f"    public static var coordinateSize: Int64 {{ {c['size']} }}")
    A(f"    static var orderBitCount: Int64 {{ {c['bits']} }}")
    A(f"    static var curveB: {F} {{")
    A(f"        {mont(c['b'])}")
    A("    }")
    A(f"    static var generatorX: {F} {{")
    A(f"        {mont(c['gx'])}")
    A("    }")
    A(f"    static var generatorY: {F} {{")
    A(f"        {mont(c['gy'])}")
    A("    }")
    A("    static var order: Modulus {")
    A(f"        let limbs: [UInt64] = [{arr(n)}];")
    A(f"        let one: [UInt64] = [{arr(R % n)}];")
    A(f"        let rSquared: [UInt64] = [{arr(R * R % n)}];")
    A(f"        Modulus(limbs: limbs, negativeInverse: 0x{(-pow(n, -1, W)) % W:016x}, one: one, rSquared: rSquared)")
    A("    }")
    A(f"    /// {c['dotted']}, DER-encoded.")
    A(f"    static var objectIdentifier: Array[UInt8] {{ [{', '.join(f'0x{b:02x}' for b in c['oid'])}] }}")
    A("")
    A(f"    type KEMDigest = {c['kem'][1]}")
    A(f"    static var kemIdentifier: UInt16 {{ 0x{c['kem'][0]:04x} }}")
    A("}")
    return "\n".join(o)


HEADER = """module crypto.ec

import crypto.bytes.(bitMask)
import crypto.digest.(SHA256, SHA384, SHA512)
import crypto.modular.(Modulus, addCarry, subtractBorrow, multiplyAdd, limbsFromBytes, bytesFromLimbs, wordsAreEqual)

// GENERATED by tools/generate_curves.py. Edit the generator, not this file.
//
// The prime fields under the NIST curves, and the curves' parameters
// (FIPS 186-5, SP 800-186 §3.2.1). This is the same Montgomery arithmetic
// as `crypto.modular.Modulus`, with the loops unrolled over limbs held in
// a struct. Constant-time: straight-line code, carries by bit arithmetic,
// selection by mask.
"""

if __name__ == "__main__":
    parts = [HEADER]
    for c in CURVES:
        check(c)
        parts += [field_source(c), "", curve_source(c), ""]
    with open("src/ec/fields.ks", "w") as out:
        out.write("\n".join(parts).rstrip() + "\n")
