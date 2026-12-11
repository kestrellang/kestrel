module crypto.signature

import crypto.der.(DERReader, DER, bytesEqual)
import crypto.digest.(Digest)
import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)
import crypto.p256.(P256Point, P256Scalar, P256PrivateKey, P256PublicKey)

/// The digest as ECDSA uses it (FIPS 186-4 §6.4): its leftmost 256 bits
/// as an integer, reduced mod n. A shorter digest is used whole.
func ecdsaDigestScalar[H](message: &Slice[UInt8]) -> P256Scalar where H: Digest {
    let digest = H.hash(message).bytes;
    let used = if digest.count > 32 { 32 } else { digest.count };
    P256Scalar(reducing: digest(0..<used))
}

/// A P-256 public key bound to ECDSA with hash `H` (FIPS 186-4 §6.4).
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
        if not P256Scalar.isCanonical(bytes(0..<32)) { return false; }
        if not P256Scalar.isCanonical(bytes(32..<64)) { return false; }
        let r = P256Scalar(reducing: bytes(0..<32));
        let s = P256Scalar(reducing: bytes(32..<64));
        let e: P256Scalar = ecdsaDigestScalar[H](message);

        // R' = (e/s)·G + (r/s)·Q must have x ≡ r (mod n).
        let w = s.inverted();
        let u1 = e.multiplied(by: w).toBytes();
        let u2 = r.multiplied(by: w).toBytes();
        let sum = P256Point.generator.multiplied(by: u1).added(to: self.storage.point.multiplied(by: u2));
        if sum.isInfinity == 1 { return false; }
        let (x, _) = sum.affine();
        bytesEqual(P256Scalar(reducing: x).toBytes(), bytes(0..<32))
    }
}

/// The nonce generator of RFC 6979 §3.2: an HMAC-DRBG seeded with the
/// private key and the message digest. The same key and message always
/// produce the same nonce, and a different message an unrelated one, so
/// signing needs no random source at signing time. That removes the
/// classic ECDSA failure, where one repeated or biased nonce gives the
/// private key away.
struct DeterministicNonce[H] where H: Digest {
    var key: Array[UInt8]
    var value: Array[UInt8]

    /// Seeds the generator (steps b to g) from the 32-byte private
    /// scalar and the digest already reduced mod n to 32 bytes.
    init(secret secret: &Slice[UInt8], digest digest: &Slice[UInt8]) {
        self.value = Array[UInt8](repeating: 0x01, count: H.digestSize);
        self.key = Array[UInt8](repeating: 0x00, count: H.digestSize);
        for separator in [0x00, 0x01] {
            var seed = self.value;
            seed.append(separator);
            seed.append(contentsOf: secret);
            seed.append(contentsOf: digest);
            self.key = HMAC[H].authenticate(seed, using: SymmetricKey(bytes: self.key)).bytes;
            self.value = HMAC[H].authenticate(self.value, using: SymmetricKey(bytes: self.key)).bytes;
        }
    }

    /// The next 32-byte candidate (step h.2). The caller checks that it
    /// is in [1, n-1] and calls `reject` before asking again if not.
    mutating func next() -> Array[UInt8] {
        var candidate: [UInt8] = [];
        while candidate.count < 32 {
            self.value = HMAC[H].authenticate(self.value, using: SymmetricKey(bytes: self.key)).bytes;
            candidate.append(contentsOf: self.value);
        }
        var out: [UInt8] = [];
        out.append(contentsOf: candidate(0..<32));
        out
    }

    /// Moves past a candidate that was out of range (step h.3).
    mutating func reject() {
        var seed = self.value;
        seed.append(0x00);
        self.key = HMAC[H].authenticate(seed, using: SymmetricKey(bytes: self.key)).bytes;
        self.value = HMAC[H].authenticate(self.value, using: SymmetricKey(bytes: self.key)).bytes;
    }
}

/// A P-256 private key bound to ECDSA with hash `H` (FIPS 186-4 §6.3).
/// `ECDSASigningKey[SHA256]` is JWT's ES256.
///
/// Signatures are deterministic (RFC 6979): the nonce is derived from
/// the key and the message, never drawn at random, so signing the same
/// message twice gives the same 64 bytes `r ‖ s`. The nonce
/// multiplication, the inversion and the final arithmetic are all
/// constant-time in the key and the nonce.
///
/// `s` is not normalized to the low half, matching RFC 6979 and
/// OpenSSL. For the DER form, use `signature.ecdsaDERRepresentation`.
///
/// # Examples
///
/// ```
/// let signer = ECDSASigningKey[SHA256](key: P256PrivateKey.random());
/// let signature = signer.signature(for: message);
/// let ok = signer.publicKey.isValidSignature(signature, for: message);
/// ```
public struct ECDSASigningKey[H]: SigningKey where H: Digest {
    private var storage: P256PrivateKey;

    public type PublicKey = ECDSAVerifyingKey[H]

    public init(key key: P256PrivateKey) {
        self.storage = key;
    }

    /// The underlying private scalar.
    public var key: P256PrivateKey { self.storage }

    public var publicKey: ECDSAVerifyingKey[H] { ECDSAVerifyingKey[H](key: self.storage.publicKey) }

    public func signature(for message: &Slice[UInt8]) -> Signature {
        let secretBytes = self.storage.bytes;
        let secret = P256Scalar(reducing: secretBytes);
        let e: P256Scalar = ecdsaDigestScalar[H](message);
        var nonces = DeterministicNonce[H](secret: secretBytes, digest: e.toBytes());
        loop {
            // A candidate is out of range about once in 2³² tries, and r
            // or s is zero far less often, so this all but never repeats.
            let candidate = nonces.next();
            if P256Scalar.isCanonical(candidate) {
                // r = (k·G).x mod n, s = (e + r·d) / k mod n
                let (x, _) = P256Point.generator.multiplied(by: candidate).affine();
                let r = P256Scalar(reducing: x);
                let k = P256Scalar(reducing: candidate);
                let s = k.inverted().multiplied(by: e.added(to: r.multiplied(by: secret)));
                if not r.isZero and not s.isZero {
                    var out = r.toBytes();
                    out.append(contentsOf: s.toBytes());
                    return Signature(bytes: out);
                }
            }
            nonces.reject();
        }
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
