module crypto.signature

import bignum.(BigInt)
import crypto.der.(DERRepresentable, DERReader, DER, KeyEnvelope, bytesEqual)
import crypto.digest.(Digest)
import crypto.error.(CryptoError)

/// The id-ecPublicKey OID 1.2.840.10045.2.1 (RFC 5480), DER-encoded.
func ecPublicKeyOID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01] }

/// The prime256v1 (P-256) OID 1.2.840.10045.3.1.7, DER-encoded.
func p256OID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07] }

/// The NIST P-256 curve y² = x³ - 3x + b over GF(p) (FIPS 186-4 §D.1.2.3).
struct P256 {
    static var p: BigInt { "0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff" }
    static var b: BigInt { "0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b" }
    /// The order of the base point.
    static var n: BigInt { "0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551" }
    static var gx: BigInt { "0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296" }
    static var gy: BigInt { "0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5" }

    /// Whether the affine point (x, y) satisfies the curve equation.
    static func contains(x: BigInt, y: BigInt) -> Bool {
        let p = P256.p;
        if x >= p or y >= p { return false; }
        let left = (y * y).modulo(by: p);
        let right = (x * x * x - x * BigInt(from: 3) + P256.b).modulo(by: p);
        left == right
    }
}

/// A P-256 point in Jacobian coordinates: (X/Z², Y/Z³), with Z = 0 for
/// the point at infinity. The arithmetic branches on values and uses the
/// variable-time `BigInt`, so it must only ever see public data, which
/// is all that signature verification handles.
struct P256Point {
    var x: BigInt
    var y: BigInt
    var z: BigInt

    static var infinity: P256Point { P256Point(x: BigInt.one, y: BigInt.one, z: BigInt.zero) }

    static func affine(x: BigInt, y: BigInt) -> P256Point { P256Point(x: x, y: y, z: BigInt.one) }

    var isInfinity: Bool { self.z.isZero }

    /// The affine x coordinate, or null for the point at infinity.
    func affineX() -> BigInt? {
        if self.isInfinity { return null; }
        let p = P256.p;
        guard let some zInverse = self.z.modInverse(modulus: p) else { return null; }
        (self.x * zInverse * zInverse).modulo(by: p)
    }

    /// `2 · self` (dbl-2001-b, for a = -3).
    func doubled() -> P256Point {
        if self.isInfinity or self.y.isZero { return P256Point.infinity; }
        let p = P256.p;
        let delta = (self.z * self.z).modulo(by: p);
        let gamma = (self.y * self.y).modulo(by: p);
        let beta = (self.x * gamma).modulo(by: p);
        let alpha = ((self.x - delta) * (self.x + delta) * BigInt(from: 3)).modulo(by: p);
        let x3 = (alpha * alpha - beta * BigInt(from: 8)).modulo(by: p);
        let yz = self.y + self.z;
        let z3 = (yz * yz - gamma - delta).modulo(by: p);
        let y3 = (alpha * (beta * BigInt(from: 4) - x3) - gamma * gamma * BigInt(from: 8)).modulo(by: p);
        P256Point(x: x3, y: y3, z: z3)
    }

    /// `self + o` (add-2007-bl without the doubling shortcut folded in).
    func added(to o: P256Point) -> P256Point {
        if self.isInfinity { return o; }
        if o.isInfinity { return self; }
        let p = P256.p;
        let z1z1 = (self.z * self.z).modulo(by: p);
        let z2z2 = (o.z * o.z).modulo(by: p);
        let u1 = (self.x * z2z2).modulo(by: p);
        let u2 = (o.x * z1z1).modulo(by: p);
        let s1 = (self.y * o.z * z2z2).modulo(by: p);
        let s2 = (o.y * self.z * z1z1).modulo(by: p);
        if u1 == u2 {
            // Same x: either the same point or its negative.
            if s1 == s2 { return self.doubled(); }
            return P256Point.infinity;
        }
        let h = u2 - u1;
        let r = s2 - s1;
        let hh = (h * h).modulo(by: p);
        let hhh = (h * hh).modulo(by: p);
        let v = (u1 * hh).modulo(by: p);
        let x3 = (r * r - hhh - v * BigInt(from: 2)).modulo(by: p);
        let y3 = (r * (v - x3) - s1 * hhh).modulo(by: p);
        let z3 = (h * self.z * o.z).modulo(by: p);
        P256Point(x: x3, y: y3, z: z3)
    }

    /// `a · self + b · other` in one pass over the bits (Shamir's trick).
    func multiplied(by a: BigInt, adding other: P256Point, multipliedBy b: BigInt) -> P256Point {
        let both = self.added(to: other);
        var result = P256Point.infinity;
        var bit: Int64 = 255;
        while bit >= 0 {
            result = result.doubled();
            let useA = a.testBit(bit);
            let useB = b.testBit(bit);
            if useA and useB { result = result.added(to: both); }
            else if useA { result = result.added(to: self); }
            else if useB { result = result.added(to: other); }
            bit -= 1;
        }
        result
    }
}

/// A NIST P-256 (secp256r1, prime256v1) public key: a point on the curve.
///
/// The key alone can't verify anything, because ECDSA leaves the hash
/// open. Bind it to one with `ECDSAVerifyingKey[H]`.
///
/// # Examples
///
/// ```
/// let key = try P256PublicKey(pemRepresentation: pem);
/// let es256 = ECDSAVerifyingKey[SHA256](key: key);
/// let ok = es256.isValidSignature(signature, for: message);
///
/// // From JWK fields (32 big-endian bytes each, base64url-decoded)
/// let key = try P256PublicKey(x: x, y: y);
/// ```
public struct P256PublicKey: DERRepresentable, Equatable, Hashable {
    private var px: BigInt;
    private var py: BigInt;

    /// Creates a key from the 32-byte big-endian affine coordinates, the
    /// form JWK's `x` and `y` take. Throws `.InvalidEncoding` unless
    /// both are 32 bytes, and `.InvalidKey` if the point is not on the
    /// curve.
    public init(x x: &Slice[UInt8], y y: &Slice[UInt8]) throws CryptoError {
        if x.count != 32 or y.count != 32 { throw CryptoError.InvalidEncoding; }
        let px = BigInt(fromBytesBigEndian: x);
        let py = BigInt(fromBytesBigEndian: y);
        if not P256.contains(px, py) { throw CryptoError.InvalidKey; }
        self.px = px;
        self.py = py;
    }

    /// Creates a key from the 65-byte uncompressed point `04 ‖ x ‖ y`
    /// (SEC 1 §2.3.3, ANSI X9.63). Compressed points are not supported.
    public init(x963Representation bytes: &Slice[UInt8]) throws CryptoError {
        if bytes.count != 65 { throw CryptoError.InvalidEncoding; }
        if bytes(0) != 0x04 { throw CryptoError.InvalidEncoding; }
        let px = BigInt(fromBytesBigEndian: bytes(1..<33));
        let py = BigInt(fromBytesBigEndian: bytes(33..<65));
        if not P256.contains(px, py) { throw CryptoError.InvalidKey; }
        self.px = px;
        self.py = py;
    }

    /// The x coordinate as 32 big-endian bytes.
    public var x: Array[UInt8] { fixedWidth(self.px, 32) }

    /// The y coordinate as 32 big-endian bytes.
    public var y: Array[UInt8] { fixedWidth(self.py, 32) }

    /// The 65-byte uncompressed point `04 ‖ x ‖ y`.
    public var x963Representation: Array[UInt8] {
        var out: [UInt8] = [0x04];
        out.append(contentsOf: self.x);
        out.append(contentsOf: self.y);
        out
    }

    var point: P256Point { P256Point.affine(self.px, self.py) }

    public func isEqual(to other: P256PublicKey) -> Bool {
        self.px == other.px and self.py == other.py
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.x963Representation.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo P-256 key (RFC 5480 §2). Throws
    /// `.UnsupportedAlgorithm` for a key on any other curve.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = P256PublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.px = key.px;
        self.py = key.py;
    }

    static func decoding(der: &Slice[UInt8]) -> P256PublicKey throws CryptoError {
        var (algorithm, point) = try KeyEnvelope.readPublicKeyInfo(der);
        let oid = try algorithm.readObjectIdentifier();
        if not bytesEqual(oid, ecPublicKeyOID()) { throw CryptoError.UnsupportedAlgorithm; }
        let curve = try algorithm.readObjectIdentifier();
        if not bytesEqual(curve, p256OID()) { throw CryptoError.UnsupportedAlgorithm; }
        try algorithm.finish();
        return P256PublicKey(x963Representation: point);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        var algorithm = DER.objectIdentifier(ecPublicKeyOID());
        algorithm.append(contentsOf: DER.objectIdentifier(p256OID()));
        KeyEnvelope.publicKeyInfo(DER.sequence(algorithm), self.x963Representation)
    }
}

/// A P-256 key bound to ECDSA with hash `H` (FIPS 186-4 §6.4).
/// `ECDSAVerifyingKey[SHA256]` is JWT's ES256.
///
/// The signature is the fixed 64-byte form `r ‖ s` that JWT and most
/// modern formats use. For the DER form that X.509 and TLS use, convert
/// with `Signature(ecdsaDERRepresentation:)`.
///
/// Both `s` and `n - s` are accepted, as the standard specifies; a
/// protocol that needs unique signatures should compare against a
/// low-`s` rule itself.
///
/// Only verification is implemented: the curve arithmetic here is
/// variable-time, which is safe for public data and not for signing.
///
/// # Examples
///
/// ```
/// let es256 = ECDSAVerifyingKey[SHA256](key: try P256PublicKey(x: x, y: y));
/// if es256.isValidSignature(Signature(bytes: rawSignature), for: signingInput) { accept(); }
/// ```
public struct ECDSAVerifyingKey[H]: VerifyingKey where H: Digest {
    private var storage: P256PublicKey;

    public init(key key: P256PublicKey) {
        self.storage = key;
    }

    /// The underlying curve point.
    public var key: P256PublicKey { self.storage }

    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        let bytes = signature.bytes;
        if bytes.count != 64 { return false; }
        let n = P256.n;
        let r = BigInt(fromBytesBigEndian: bytes(0..<32));
        let s = BigInt(fromBytesBigEndian: bytes(32..<64));
        if r.isZero or s.isZero or r >= n or s >= n { return false; }

        // e is the leftmost 256 bits of the digest.
        let digest = H.hash(message).bytes;
        let used = if digest.count > 32 { 32 } else { digest.count };
        let e = BigInt(fromBytesBigEndian: digest(0..<used));

        guard let some w = s.modInverse(modulus: n) else { return false; }
        let u1 = (e * w).modulo(by: n);
        let u2 = (r * w).modulo(by: n);
        let generator = P256Point.affine(P256.gx, P256.gy);
        let sum = generator.multiplied(by: u1, adding: self.storage.point, multipliedBy: u2);
        guard let some x = sum.affineX() else { return false; }
        x.modulo(by: n) == r
    }
}

extend Signature {
    /// Converts an ECDSA signature from DER, `SEQUENCE { r, s }` as used
    /// by X.509, TLS and OpenSSL, to the fixed `r ‖ s` form. Returns null
    /// if the DER is malformed or a value doesn't fit `coordinateSize`
    /// bytes (32 for P-256).
    public init(ecdsaDERRepresentation der: &Slice[UInt8], coordinateSize size: Int64 = 32)? {
        guard let .Ok(raw) = ecdsaRawFromDER(der, size) else { return null; }
        self = Signature(bytes: raw);
    }

    /// The fixed `r ‖ s` signature as DER `SEQUENCE { r, s }`, or null
    /// if its length is odd or zero.
    public var ecdsaDERRepresentation: Array[UInt8]? {
        let raw = self.bytes;
        if raw.count == 0 or raw.count % 2 != 0 { return null; }
        let half = raw.count / 2;
        var fields = DER.unsignedInteger(raw(0..<half));
        fields.append(contentsOf: DER.unsignedInteger(raw(half..<raw.count)));
        DER.sequence(fields)
    }
}

func ecdsaRawFromDER(der: &Slice[UInt8], size: Int64) -> Array[UInt8] throws CryptoError {
    var copy: [UInt8] = [];
    copy.append(contentsOf: der);
    var outer = DERReader(bytes: copy);
    var fields = try outer.readSequence();
    try outer.finish();
    let r = try fields.readUnsignedInteger();
    let s = try fields.readUnsignedInteger();
    try fields.finish();
    if r.count > size or s.count > size { throw CryptoError.InvalidEncoding; }
    var raw = Array[UInt8](repeating: 0, count: size - r.count);
    raw.append(contentsOf: r);
    raw.append(contentsOf: Array[UInt8](repeating: 0, count: size - s.count));
    raw.append(contentsOf: s);
    return .Ok(raw);
}

/// `value` as exactly `count` big-endian bytes, zero-padded on the left.
func fixedWidth(value: BigInt, count: Int64) -> Array[UInt8] {
    let bytes = value.toBytesBigEndian();
    var out = Array[UInt8](repeating: 0, count: count - bytes.count);
    out.append(contentsOf: bytes);
    out
}
