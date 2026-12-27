module crypto.ec

import crypto.der.(DERReader, DER, bytesEqual)
import crypto.digest.(Digest, SignatureDigest)
import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)
import crypto.signature.(Signature, SigningKey, VerifyingKey)

/// The digest as ECDSA uses it (FIPS 186-5 §6.4): its leftmost bits, as
/// many as n has, as an integer reduced mod n. A shorter digest is used
/// whole. No digest here is longer than P-521's order, the only one that
/// isn't a whole number of bytes, so cutting at a byte is enough.
func ecdsaDigestScalar[C, H](message: &Slice[UInt8]) -> CurveScalar[C] where C: NISTCurve, H: Digest {
    let digest = H.hash(message).bytes;
    let used = if digest.count > C.coordinateSize { C.coordinateSize } else { digest.count };
    CurveScalar[C](reducing: digest(0..<used))
}

/// A public key on the NIST curve `C` bound to ECDSA with hash `H` (FIPS
/// 186-5 §6.4). `ECDSAVerifyingKey[P256, SHA256]` is JWT's ES256, and
/// `[P384, SHA384]` and `[P521, SHA512]` are ES384 and ES512.
///
/// The signature is the fixed-size form `r ‖ s` that JWT, Web Crypto and
/// most modern formats use. X.509, TLS and OpenSSL use DER instead: check
/// those with `isValidSignature(der:for:)`.
///
/// Both `s` and `n - s` are accepted, as the standard specifies; a
/// protocol that needs unique signatures should compare against a
/// low-`s` rule itself.
///
/// # Examples
///
/// ```
/// let es256 = ECDSAVerifyingKey[P256, SHA256](key: try ECPublicKey[P256](x: x, y: y));
/// if es256.isValidSignature(Signature(bytes: rawSignature), for: signingInput) { accept(); }
/// ```
public struct ECDSAVerifyingKey[C, H]: VerifyingKey where C: NISTCurve, H: SignatureDigest {
    private var storage: ECPublicKey[C];

    public init(key key: ECPublicKey[C]) {
        self.storage = key;
    }

    /// The underlying curve point.
    public var key: ECPublicKey[C] { self.storage }

    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        let bytes = signature.bytes;
        let size = C.coordinateSize;
        if bytes.count != 2 * size { return false; }
        let rBytes = bytes(0..<size).toOwned();
        let sBytes = bytes(size..<bytes.count).toOwned();
        if not CurveScalar[C].isCanonical(rBytes) or not CurveScalar[C].isCanonical(sBytes) { return false; }
        let r = CurveScalar[C](reducing: rBytes);
        let s = CurveScalar[C](reducing: sBytes);
        let e = ecdsaDigestScalar[C, H](message);

        // R' = (e/s)·G + (r/s)·Q must have x ≡ r (mod n).
        let w = s.inverted();
        let u1 = e.multiplied(by: w).toBytes();
        let u2 = r.multiplied(by: w).toBytes();
        let sum = CurvePoint[C].generator.multiplied(by: u1).added(to: self.storage.point.multiplied(by: u2));
        if sum.isInfinity == 1 { return false; }
        let (x, _) = sum.affine();
        bytesEqual(CurveScalar[C](reducing: x).toBytes(), rBytes)
    }

    /// Whether `der`, a DER `SEQUENCE { r, s }` as X.509, TLS and OpenSSL
    /// write it, is this key's signature over `message`. Malformed DER is
    /// just an invalid signature.
    public func isValidSignature(der der: &Slice[UInt8], for message: &Slice[UInt8]) -> Bool {
        guard let some signature = Signature(ecdsaDERRepresentation: der, coordinateSize: C.coordinateSize) else { return false; }
        self.isValidSignature(signature, for: message)
    }
}

/// The nonce generator of RFC 6979 §3.2: an HMAC-DRBG seeded with the
/// private key and the message digest. The same key and message always
/// produce the same nonce, and a different message an unrelated one, so
/// signing needs no random source at signing time. That removes the
/// classic ECDSA failure, where one repeated or biased nonce gives the
/// private key away.
struct DeterministicNonce[C, H] where C: NISTCurve, H: Digest {
    var key: Array[UInt8]
    var value: Array[UInt8]

    /// Seeds the generator (steps b to g) from the private scalar and the
    /// digest already reduced mod n, both `C.coordinateSize` bytes.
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

    /// The next candidate (step h.2): the leftmost bits generated, as many
    /// as n has. The caller checks that it is in [1, n-1] and calls
    /// `reject` before asking again if not.
    mutating func next() -> Array[UInt8] {
        let size = C.coordinateSize;
        var candidate: [UInt8] = [];
        while candidate.count < size {
            self.value = HMAC[H].authenticate(self.value, using: SymmetricKey(bytes: self.key)).bytes;
            candidate.append(contentsOf: self.value);
        }
        // P-521 takes 521 of the 528 bits, so the value moves right by 7.
        let excess = 8 * size - C.orderBitCount;
        if excess == 0 { return candidate(0..<size).toOwned(); }
        var out: [UInt8] = [];
        var above: UInt8 = 0;
        for i in 0..<size {
            out.append((above << (8 - excess)) | (candidate(i) >> excess));
            above = candidate(i);
        }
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

/// A private key on the NIST curve `C` bound to ECDSA with hash `H` (FIPS
/// 186-5 §6.3). `ECDSASigningKey[P256, SHA256]` is JWT's ES256, and
/// `[P384, SHA384]` and `[P521, SHA512]` are ES384 and ES512.
///
/// Signatures are deterministic (RFC 6979): the nonce is derived from
/// the key and the message, never drawn at random, so signing the same
/// message twice gives the same bytes `r ‖ s`. The nonce multiplication,
/// the inversion and the final arithmetic are all constant-time in the
/// key and the nonce.
///
/// `s` is not normalized to the low half, matching RFC 6979 and
/// OpenSSL. For the DER form that X.509 and TLS use, call
/// `derSignature(for:)`.
///
/// # Examples
///
/// ```
/// let signer = ECDSASigningKey[P256, SHA256](key: ECPrivateKey[P256].random());
/// let signature = signer.signature(for: message);
/// let ok = signer.publicKey.isValidSignature(signature, for: message);
/// ```
public struct ECDSASigningKey[C, H]: SigningKey where C: NISTCurve, H: SignatureDigest {
    private var storage: ECPrivateKey[C];

    public type PublicKey = ECDSAVerifyingKey[C, H]

    public init(key key: ECPrivateKey[C]) {
        self.storage = key;
    }

    /// The underlying private scalar.
    public var key: ECPrivateKey[C] { self.storage }

    public var publicKey: ECDSAVerifyingKey[C, H] { ECDSAVerifyingKey[C, H](key: self.storage.publicKey) }

    public func signature(for message: &Slice[UInt8]) -> Signature {
        let secretBytes = self.storage.bytes;
        let secret = CurveScalar[C](reducing: secretBytes);
        let e = ecdsaDigestScalar[C, H](message);
        var nonces = DeterministicNonce[C, H](secret: secretBytes, digest: e.toBytes());
        loop {
            // A candidate is out of range about once in 2³² tries, and r
            // or s is zero far less often, so this all but never repeats.
            let candidate = nonces.next();
            if CurveScalar[C].isCanonical(candidate) {
                // r = (k·G).x mod n, s = (e + r·d) / k mod n
                let (x, _) = CurvePoint[C].generator.multiplied(by: candidate).affine();
                let r = CurveScalar[C](reducing: x);
                let k = CurveScalar[C](reducing: candidate);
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

    /// Signs `message` and returns the signature as DER
    /// `SEQUENCE { r, s }`.
    public func derSignature(for message: &Slice[UInt8]) -> Array[UInt8] {
        self.signature(for: message).ecdsaDERRepresentation.expect("an ECDSA signature has two halves")
    }
}

extend Signature {
    /// Converts an ECDSA signature from DER, `SEQUENCE { r, s }` as used
    /// by X.509, TLS and OpenSSL, to the fixed `r ‖ s` form. Returns null
    /// if the DER is malformed or a value doesn't fit `coordinateSize`
    /// bytes: `P256.coordinateSize` and so on. With a key at hand,
    /// `isValidSignature(der:for:)` does this for you.
    public init(ecdsaDERRepresentation der: &Slice[UInt8], coordinateSize size: Int64)? {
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
    var outer = DERReader(bytes: der);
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
