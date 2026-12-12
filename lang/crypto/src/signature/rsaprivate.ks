module crypto.signature

import crypto.bytes.(constantTimeEquals)
import crypto.der.(DERRepresentable, DERReader, DER, KeyEnvelope, bytesEqual)
import crypto.digest.(Digest, PKCS1Digest)
import crypto.error.(CryptoError)
import crypto.modular.(Modulus, limbsFromBytes, bytesFromLimbs, limbsAreEqual, limbsAreLess, multiplyAddLimbs)
import crypto.pem.(PEMDocument)
import crypto.random.(randomBytes)

/// `bytes` without leading zero bytes; zero itself is one `0x00`.
func withoutLeadingZeros(bytes: &Slice[UInt8]) -> Array[UInt8] {
    var start = 0;
    while start < bytes.count - 1 and bytes(start) == 0 { start += 1; }
    var out: [UInt8] = [];
    if bytes.count == 0 { out.append(0); }
    out.append(contentsOf: bytes(start..<bytes.count));
    out
}

/// The number of 64-bit limbs that hold `bytes`.
func limbCount(bytes: &Slice[UInt8]) -> Int64 { (bytes.count + 7) / 8 }

/// The private half of an RSA key, ready to compute with: the three
/// moduli with their Montgomery constants and the CRT values as limbs.
/// Everything here runs in constant time for a given key size; the
/// sizes of n, p and q are treated as public.
struct RSAPrivateCore {
    var n: Modulus
    var p: Modulus
    var q: Modulus
    /// The public exponent, which fits one limb.
    var e: UInt64
    /// d mod (p-1) and d mod (q-1), as wide as p and q.
    var dP: Array[UInt64]
    var dQ: Array[UInt64]
    /// q⁻¹ mod p, in Montgomery form mod p.
    var qInverse: Array[UInt64]
    /// The eight integers of PKCS #1's RSAPrivateKey as minimal
    /// big-endian bytes, in order: n, e, d, p, q, dP, dQ, qInv.
    var fields: Array[Array[UInt8]]

    /// `c^d mod n` for `c < n`, by the Chinese remainder theorem
    /// (RFC 8017 §5.1.2): two half-size exponentiations mod p and mod q,
    /// recombined with Garner's formula. About four times faster than
    /// one exponentiation mod n.
    ///
    /// The result is checked by raising it to e again before it is
    /// returned. A miscomputed half, whether from a hardware fault or an
    /// inconsistent key, would otherwise yield a value whose difference
    /// from the right one reveals a prime factor (Boneh, DeMillo and
    /// Lipton 1997). Returns null when the check fails.
    func privateOperation(c: Array[UInt64]) -> Array[UInt64]? {
        let m1 = self.p.power(self.p.reduced(wide: c), self.dP);
        let m2 = self.q.decoded(self.q.power(self.q.reduced(wide: c), self.dQ));
        // h = (m1 - m2) · q⁻¹ mod p, then s = m2 + h·q.
        let difference = self.p.subtracted(m1, self.p.reduced(wide: m2));
        let h = self.p.decoded(self.p.multiplied(difference, self.qInverse));
        let wide = multiplyAddLimbs(h, self.q.limbs, m2);
        // s is below n, so any limbs past n's width are zero.
        var s = Array[UInt64](repeating: 0, count: self.n.count);
        for i in 0..<self.n.count { s(i) = wide(i); }

        let check = self.n.decoded(self.n.publicPower(self.n.encoded(s), self.e));
        if limbsAreEqual(check, c) != 1 { return null; }
        s
    }

    /// The private operation on an encoded message of at most the
    /// modulus's length whose value is below n, giving a signature
    /// exactly as long as the modulus.
    func signed(encoded: &Slice[UInt8]) -> Array[UInt8]? {
        guard let some s = self.privateOperation(limbsFromBytes(encoded, self.n.count)) else { return null; }
        let padded = bytesFromLimbs(s);
        let length = self.fields(0).count;
        var out: [UInt8] = [];
        out.append(contentsOf: padded((padded.count - length)..<padded.count));
        out
    }

    /// Checks the eight integers and prepares them. Throws `.InvalidKey`
    /// unless n = p·q with p and q odd and distinct, the CRT values are
    /// in range, and a trial private operation undoes under e.
    static func validated(values: Array[Array[UInt8]], publicKey: RSAPublicKey) -> RSAPrivateCore throws CryptoError {
        var fields: [Array[UInt8]] = [];
        for value in values { fields.append(withoutLeadingZeros(value)); }
        let n = fields(0);
        let d = fields(2);
        let p = fields(3);
        let q = fields(4);
        if p(p.count - 1) & 1 == 0 or q(q.count - 1) & 1 == 0 { throw CryptoError.InvalidKey; }
        if p.count < 2 or q.count < 2 or bytesEqual(p, q) { throw CryptoError.InvalidKey; }
        let pCount = limbCount(p);
        let qCount = limbCount(q);
        let nCount = limbCount(n);
        if pCount + qCount < nCount or d.count > n.count { throw CryptoError.InvalidKey; }
        if limbCount(fields(5)) > pCount or limbCount(fields(6)) > qCount or limbCount(fields(7)) > pCount { throw CryptoError.InvalidKey; }

        let pModulus = Modulus(limbs: limbsFromBytes(p, pCount));
        let qModulus = Modulus(limbs: limbsFromBytes(q, qCount));
        let product = multiplyAddLimbs(pModulus.limbs, qModulus.limbs, Array[UInt64]());
        if limbsAreEqual(product, limbsFromBytes(n, pCount + qCount)) != 1 { throw CryptoError.InvalidKey; }
        let dP = limbsFromBytes(fields(5), pCount);
        let dQ = limbsFromBytes(fields(6), qCount);
        let qInverse = limbsFromBytes(fields(7), pCount);
        if limbsAreLess(dP, pModulus.limbs) != 1 or limbsAreLess(dQ, qModulus.limbs) != 1 { throw CryptoError.InvalidKey; }
        if limbsAreLess(qInverse, pModulus.limbs) != 1 { throw CryptoError.InvalidKey; }

        let core = RSAPrivateCore(
            n: Modulus(limbs: limbsFromBytes(n, nCount)),
            p: pModulus,
            q: qModulus,
            e: limbsFromBytes(publicKey.exponent, 1)(0),
            dP: dP,
            dQ: dQ,
            qInverse: pModulus.encoded(qInverse),
            fields: fields
        );
        // dP, dQ and qInv are right exactly when the CRT result undoes
        // under e, which the private operation checks for itself.
        let two: [UInt8] = [2];
        if not core.privateOperation(limbsFromBytes(two, nCount)).isSome { throw CryptoError.InvalidKey; }
        return .Ok(core);
    }
}

/// An RSA private key (RFC 8017): the modulus, both exponents, the two
/// primes and the CRT values, as in PKCS #1's `RSAPrivateKey`.
///
/// The key alone can't sign, because RSA leaves the padding and hash
/// open. Bind it with `RSAPKCS1SigningKey[H]` or `RSAPSSSigningKey[H]`.
///
/// Keys are loaded, not generated: make one with
/// `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048`.
/// Loading validates the key and costs about one signature. Only
/// two-prime keys of at least 2048 bits are accepted.
///
/// The private exponentiation is constant-time for a given key size:
/// fixed-window Montgomery exponentiation with every table lookup done
/// by mask. There is no blinding. `d` itself is kept only to write the
/// key back out; signing uses the CRT values, whose result is verified
/// against the public key before it is released.
///
/// # Examples
///
/// ```
/// let key = try RSAPrivateKey(pemRepresentation: pem);   // PKCS #8 or "RSA PRIVATE KEY"
/// let rs256 = RSAPKCS1SigningKey[SHA256](key: key);
/// let signature = rs256.signature(for: signingInput);
/// ```
public struct RSAPrivateKey: DERRepresentable, Equatable {
    private var core: RSAPrivateCore;
    private var derived: RSAPublicKey;

    /// Creates a key from big-endian integers, the eight fields of a JWK
    /// private key: `n`, `e`, `d`, `p`, `q`, `dp`, `dq`, `qi`. Throws
    /// `.InvalidKey` if they don't form a consistent two-prime key of at
    /// least 2048 bits.
    public init(
        modulus modulus: &Slice[UInt8],
        exponent exponent: &Slice[UInt8],
        privateExponent privateExponent: &Slice[UInt8],
        prime1 prime1: &Slice[UInt8],
        prime2 prime2: &Slice[UInt8],
        exponent1 exponent1: &Slice[UInt8],
        exponent2 exponent2: &Slice[UInt8],
        coefficient coefficient: &Slice[UInt8]
    ) throws CryptoError {
        var values: [Array[UInt8]] = [];
        values.append(withoutLeadingZeros(modulus));
        values.append(withoutLeadingZeros(exponent));
        values.append(withoutLeadingZeros(privateExponent));
        values.append(withoutLeadingZeros(prime1));
        values.append(withoutLeadingZeros(prime2));
        values.append(withoutLeadingZeros(exponent1));
        values.append(withoutLeadingZeros(exponent2));
        values.append(withoutLeadingZeros(coefficient));
        let decoded = RSAPrivateKey.assembling(values);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidKey; }
        self.core = key.core;
        self.derived = key.derived;
    }

    init(core core: RSAPrivateCore, publicKey publicKey: RSAPublicKey) {
        self.core = core;
        self.derived = publicKey;
    }

    static func assembling(values: Array[Array[UInt8]]) -> RSAPrivateKey throws CryptoError {
        let publicKey = try RSAPublicKey(modulus: values(0), exponent: values(1));
        let core = try RSAPrivateCore.validated(values, publicKey);
        return .Ok(RSAPrivateKey(core: core, publicKey: publicKey));
    }

    /// The matching public key (n, e).
    public var publicKey: RSAPublicKey { self.derived }

    /// The size of the modulus in bits.
    public var bitCount: Int64 { self.derived.bitCount }

    /// The private operation on an encoded message, or a trap if its
    /// self-check fails. The key was validated when it was loaded, so
    /// that takes a hardware fault, and releasing nothing is the only
    /// safe response to one.
    func signed(encoded: &Slice[UInt8]) -> Array[UInt8] {
        self.core.signed(encoded).expect("RSA private operation failed its self-check")
    }

    /// Constant-time over the whole key.
    public func isEqual(to other: RSAPrivateKey) -> Bool {
        constantTimeEquals(self.pkcs1DERRepresentation, other.pkcs1DERRepresentation)
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 RSA private key. Throws `.UnsupportedAlgorithm`
    /// for any other kind of key.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = RSAPrivateKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.core = key.core;
        self.derived = key.derived;
    }

    /// Decodes a bare PKCS #1 `RSAPrivateKey`, the body of an
    /// `RSA PRIVATE KEY` PEM block.
    public init(pkcs1DERRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = RSAPrivateKey.decodingPKCS1(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.core = key.core;
        self.derived = key.derived;
    }

    /// Accepts `PRIVATE KEY` (PKCS #8) and `RSA PRIVATE KEY` (PKCS #1).
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: RSAPrivateKey throws CryptoError = .Err(CryptoError.InvalidEncoding);
        if document.label == "PRIVATE KEY" { decoded = RSAPrivateKey.decoding(document.bytes); }
        if document.label == "RSA PRIVATE KEY" { decoded = RSAPrivateKey.decodingPKCS1(document.bytes); }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.core = key.core;
        self.derived = key.derived;
    }

    static func decoding(der: &Slice[UInt8]) -> RSAPrivateKey throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        let oid = try algorithm.readObjectIdentifier();
        if not bytesEqual(oid, rsaEncryptionOID()) { throw CryptoError.UnsupportedAlgorithm; }
        try algorithm.readNull();
        try algorithm.finish();
        return RSAPrivateKey.decodingPKCS1(wrapped);
    }

    static func decodingPKCS1(der: &Slice[UInt8]) -> RSAPrivateKey throws CryptoError {
        var copy: [UInt8] = [];
        copy.append(contentsOf: der);
        var outer = DERReader(bytes: copy);
        var fields = try outer.readSequence();
        try outer.finish();
        // Version 0 is two primes; version 1 (multi-prime) is not supported.
        let version = try fields.readSmallInteger();
        if version != 0 { throw CryptoError.UnsupportedAlgorithm; }
        var values: [Array[UInt8]] = [];
        for _ in 0..<8 { values.append(try fields.readUnsignedInteger()); }
        try fields.finish();
        return RSAPrivateKey.assembling(values);
    }

    /// The key as PKCS #8 DER.
    public var derRepresentation: Array[UInt8] {
        var algorithm = DER.objectIdentifier(rsaEncryptionOID());
        algorithm.append(contentsOf: DER.nullElement());
        KeyEnvelope.privateKeyInfo(DER.sequence(algorithm), self.pkcs1DERRepresentation)
    }

    /// The key as a bare PKCS #1 `RSAPrivateKey`. Wrap it in
    /// `PEMDocument(label: "RSA PRIVATE KEY", bytes:)` for the PEM form
    /// older tools expect.
    public var pkcs1DERRepresentation: Array[UInt8] {
        var fields = DER.unsignedInteger(Array[UInt8](repeating: 0, count: 1));
        for value in self.core.fields { fields.append(contentsOf: DER.unsignedInteger(value)); }
        DER.sequence(fields)
    }
}

/// EMSA-PKCS1-v1_5 (RFC 8017 §9.2): `00 01 FF…FF 00 DigestInfo`, exactly
/// `length` bytes with at least eight `FF`. Null if `length` is too
/// short for the digest. Signing produces it and verification compares
/// against it, so there is nothing to parse.
func pkcs1Encoded[H](message: &Slice[UInt8], length: Int64) -> Array[UInt8]? where H: PKCS1Digest {
    var digestInfo = H.digestInfoPrefix;
    digestInfo.append(contentsOf: H.hash(message).bytes);
    let padding = length - digestInfo.count - 3;
    if padding < 8 { return null; }
    var encoded: [UInt8] = [0x00, 0x01];
    for _ in 0..<padding { encoded.append(0xff); }
    encoded.append(0x00);
    encoded.append(contentsOf: digestInfo);
    encoded
}

/// EMSA-PSS-ENCODE (RFC 8017 §9.1.1) with MGF1 over the same hash, for
/// a modulus of `modulusBits` bits. Null if the modulus is too short for
/// the hash and salt.
func pssEncoded[H](message: &Slice[UInt8], salt: &Slice[UInt8], modulusBits: Int64) -> Array[UInt8]? where H: Digest {
    let hashCount = H.digestSize;
    let encodedBits = modulusBits - 1;
    let length = (encodedBits + 7) / 8;
    if length < hashCount + salt.count + 2 { return null; }

    // H = Hash(eight zero bytes ‖ Hash(M) ‖ salt)
    var hasher = H();
    hasher.update(Array[UInt8](repeating: 0, count: 8));
    hasher.update(H.hash(message).bytes);
    hasher.update(salt);
    let digest = hasher.finalize().bytes;

    // DB = PS (zeros) ‖ 0x01 ‖ salt, masked with MGF1(H)
    let dbCount = length - hashCount - 1;
    var encoded = Array[UInt8](repeating: 0, count: dbCount - salt.count - 1);
    encoded.append(0x01);
    encoded.append(contentsOf: salt);
    let mask = maskGeneration[H](digest, dbCount);
    for i in 0..<dbCount { encoded(i) = encoded(i) ^ mask(i); }
    // Clear the bits beyond `encodedBits` so the value is below n.
    let topMask: UInt8 = 0xff >> (8 * length - encodedBits);
    encoded(0) = encoded(0) & topMask;

    encoded.append(contentsOf: digest);
    encoded.append(0xbc);
    encoded
}

/// An RSA private key bound to PKCS #1 v1.5 signatures with hash `H`
/// (RFC 8017 §8.2). `RSAPKCS1SigningKey[SHA256]` is JWT's RS256.
///
/// Signatures are deterministic and as long as the modulus. Prefer PSS
/// (`RSAPSSSigningKey`) where the other side supports it.
///
/// # Examples
///
/// ```
/// let rs256 = RSAPKCS1SigningKey[SHA256](key: try RSAPrivateKey(pemRepresentation: pem));
/// let signature = rs256.signature(for: signingInput);
/// ```
public struct RSAPKCS1SigningKey[H]: SigningKey where H: PKCS1Digest {
    private var storage: RSAPrivateKey;

    public type PublicKey = RSAPKCS1VerifyingKey[H]

    public init(key key: RSAPrivateKey) {
        self.storage = key;
    }

    /// The underlying private key.
    public var key: RSAPrivateKey { self.storage }

    public var publicKey: RSAPKCS1VerifyingKey[H] { RSAPKCS1VerifyingKey[H](key: self.storage.publicKey) }

    public func signature(for message: &Slice[UInt8]) -> Signature {
        // A 2048-bit modulus has room for every SHA-2 DigestInfo.
        let encoded: Array[UInt8] = pkcs1Encoded[H](message, self.storage.publicKey.byteCount).expect("modulus holds the digest");
        Signature(bytes: self.storage.signed(encoded))
    }
}

/// An RSA private key bound to PSS signatures with hash `H`, MGF1 over
/// the same hash, and a fixed salt length (RFC 8017 §8.1).
/// `RSAPSSSigningKey[SHA256]` is JWT's PS256.
///
/// Each signature draws a fresh random salt, so signing the same
/// message twice gives different signatures. The salt length defaults
/// to the digest size, as JWT requires, and is capped at what the
/// modulus has room for.
///
/// # Examples
///
/// ```
/// let ps256 = RSAPSSSigningKey[SHA256](key: try RSAPrivateKey(pemRepresentation: pem));
/// let signature = ps256.signature(for: signingInput);
/// let ok = ps256.publicKey.isValidSignature(signature, for: signingInput);
/// ```
public struct RSAPSSSigningKey[H]: SigningKey where H: Digest {
    private var storage: RSAPrivateKey;
    private var saltCount: Int64;

    public type PublicKey = RSAPSSVerifyingKey[H]

    /// Signs with a salt as long as the digest.
    public init(key key: RSAPrivateKey) {
        self.storage = key;
        self.saltCount = H.digestSize;
    }

    /// Signs with a salt of `saltLength` bytes, capped at the longest
    /// the modulus allows; 0 makes signatures deterministic.
    public init(key key: RSAPrivateKey, saltLength saltLength: Int64) {
        let longest = (key.bitCount - 1 + 7) / 8 - H.digestSize - 2;
        self.storage = key;
        self.saltCount = if saltLength < 0 { 0 } else if saltLength > longest { longest } else { saltLength };
    }

    /// The underlying private key.
    public var key: RSAPrivateKey { self.storage }

    /// The salt length each signature uses, in bytes.
    public var saltLength: Int64 { self.saltCount }

    public var publicKey: RSAPSSVerifyingKey[H] {
        RSAPSSVerifyingKey[H](key: self.storage.publicKey, saltLength: self.saltCount)
    }

    public func signature(for message: &Slice[UInt8]) -> Signature {
        self.signature(for: message, salt: randomBytes(count: self.saltCount))
    }

    /// Signs with a caller-supplied salt. Internal: a known salt is for
    /// reproducing test vectors.
    func signature(for message: &Slice[UInt8], salt salt: &Slice[UInt8]) -> Signature {
        let encoded: Array[UInt8] = pssEncoded[H](message, salt, self.storage.bitCount).expect("modulus holds the hash and salt");
        Signature(bytes: self.storage.signed(encoded))
    }
}
