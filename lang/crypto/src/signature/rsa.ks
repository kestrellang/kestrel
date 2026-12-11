module crypto.signature

import bignum.(BigInt)
import crypto.bytes.(constantTimeEquals)
import crypto.der.(DERRepresentable, DERReader, DER, KeyEnvelope, bytesEqual)
import crypto.digest.(Digest, PKCS1Digest)
import crypto.error.(CryptoError)
import crypto.pem.(PEMDocument)

/// The rsaEncryption OID 1.2.840.113549.1.1.1 (RFC 8017), DER-encoded.
func rsaEncryptionOID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01] }

/// An RSA public key: a modulus and a public exponent.
///
/// The key alone can't verify anything: RSA signatures come in two
/// paddings and with a choice of hash, and accepting whichever one a
/// message claims is how algorithm-confusion attacks work. Bind the key
/// to one scheme first, with `RSAPKCS1VerifyingKey[H]` or
/// `RSAPSSVerifyingKey[H]`.
///
/// Keys shorter than 2048 bits are rejected.
///
/// Only verification is implemented. The arithmetic is variable-time,
/// which is safe for public-key operations and is the reason signing is
/// not offered.
///
/// # Examples
///
/// ```
/// let key = try RSAPublicKey(pemRepresentation: pem);
/// let rs256 = RSAPKCS1VerifyingKey[SHA256](key: key);
/// let ok = rs256.isValidSignature(signature, for: message);
///
/// // From JWK fields (big-endian bytes, base64url-decoded)
/// let key = try RSAPublicKey(modulus: n, exponent: e);
/// ```
public struct RSAPublicKey: DERRepresentable, Equatable, Hashable {
    private var n: BigInt;
    private var e: BigInt;

    /// The smallest modulus accepted, in bits.
    public static var minimumBitCount: Int64 { 2048 }

    /// Creates a key from big-endian `modulus` and `exponent` bytes, the
    /// form JWK's `n` and `e` take. Throws `.InvalidKey` if the modulus
    /// is under 2048 bits or even, or the exponent is even, below 3 or
    /// over 64 bits.
    public init(modulus modulus: &Slice[UInt8], exponent exponent: &Slice[UInt8]) throws CryptoError {
        let n = BigInt(fromBytesBigEndian: modulus);
        let e = BigInt(fromBytesBigEndian: exponent);
        if n.bitLength < RSAPublicKey.minimumBitCount or n.isEven { throw CryptoError.InvalidKey; }
        if e.isEven or e.bitLength < 2 or e.bitLength > 64 { throw CryptoError.InvalidKey; }
        self.n = n;
        self.e = e;
    }

    /// The modulus as big-endian bytes with no leading zero.
    public var modulus: Array[UInt8] { self.n.toBytesBigEndian() }

    /// The public exponent as big-endian bytes with no leading zero.
    public var exponent: Array[UInt8] { self.e.toBytesBigEndian() }

    /// The size of the modulus in bits, such as 2048.
    public var bitCount: Int64 { self.n.bitLength }

    /// The size of the modulus, and so of every signature, in bytes.
    public var byteCount: Int64 { (self.n.bitLength + 7) / 8 }

    public func isEqual(to other: RSAPublicKey) -> Bool {
        self.n == other.n and self.e == other.e
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.modulus.asSlice());
        hasher.write(self.exponent.asSlice());
    }

    /// The RSA verification primitive (RFC 8017 §5.2.2): `signature^e
    /// mod n` as `length` big-endian bytes. Null if the signature is not
    /// exactly one modulus long, is not below the modulus, or the result
    /// doesn't fit `length` bytes.
    func recovered(from signature: &Slice[UInt8], length length: Int64) -> Array[UInt8]? {
        if signature.count != self.byteCount { return null; }
        let s = BigInt(fromBytesBigEndian: signature);
        if s >= self.n { return null; }
        let m = s.modPow(self.e, modulus: self.n).toBytesBigEndian();
        if m.count > length { return null; }
        var out = Array[UInt8](repeating: 0, count: length - m.count);
        out.append(contentsOf: m);
        out
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo RSA key (RFC 3279 §2.3.1).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = RSAPublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.n = key.n;
        self.e = key.e;
    }

    /// Decodes the bare PKCS #1 `RSAPublicKey` structure: a SEQUENCE of
    /// modulus and exponent, as found inside SubjectPublicKeyInfo and in
    /// `RSA PUBLIC KEY` PEM files.
    public init(pkcs1DERRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = RSAPublicKey.decodingPKCS1(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.n = key.n;
        self.e = key.e;
    }

    /// Accepts `PUBLIC KEY` and the older PKCS #1 `RSA PUBLIC KEY`.
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: RSAPublicKey throws CryptoError = .Err(CryptoError.InvalidEncoding);
        if document.label == "PUBLIC KEY" { decoded = RSAPublicKey.decoding(document.bytes); }
        if document.label == "RSA PUBLIC KEY" { decoded = RSAPublicKey.decodingPKCS1(document.bytes); }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.n = key.n;
        self.e = key.e;
    }

    static func decoding(der: &Slice[UInt8]) -> RSAPublicKey throws CryptoError {
        var (algorithm, key) = try KeyEnvelope.readPublicKeyInfo(der);
        let oid = try algorithm.readObjectIdentifier();
        if not bytesEqual(oid, rsaEncryptionOID()) { throw CryptoError.UnsupportedAlgorithm; }
        // The parameters are an explicit NULL (RFC 3279 §2.3.1).
        try algorithm.readNull();
        try algorithm.finish();
        return RSAPublicKey.decodingPKCS1(key);
    }

    static func decodingPKCS1(der: &Slice[UInt8]) -> RSAPublicKey throws CryptoError {
        var copy: [UInt8] = [];
        copy.append(contentsOf: der);
        var outer = DERReader(bytes: copy);
        var fields = try outer.readSequence();
        try outer.finish();
        let modulus = try fields.readUnsignedInteger();
        let exponent = try fields.readUnsignedInteger();
        try fields.finish();
        return RSAPublicKey(modulus: modulus, exponent: exponent);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        var algorithm = DER.objectIdentifier(rsaEncryptionOID());
        algorithm.append(contentsOf: DER.nullElement());
        KeyEnvelope.publicKeyInfo(DER.sequence(algorithm), self.pkcs1DERRepresentation)
    }

    /// The key as the bare PKCS #1 `RSAPublicKey` structure.
    public var pkcs1DERRepresentation: Array[UInt8] {
        var fields = DER.unsignedInteger(self.modulus);
        fields.append(contentsOf: DER.unsignedInteger(self.exponent));
        DER.sequence(fields)
    }
}

/// An RSA key bound to RSASSA-PKCS1-v1_5 with hash `H` (RFC 8017 §8.2):
/// JWT's RS256, RS384 and RS512.
///
/// Verification rebuilds the one valid encoding of the message digest
/// and compares it whole, instead of parsing what the signature decrypts
/// to. Lenient parsers of this padding have been forged against
/// repeatedly; there is nothing to be lenient about here.
///
/// # Examples
///
/// ```
/// let rs256 = RSAPKCS1VerifyingKey[SHA256](key: try RSAPublicKey(pemRepresentation: pem));
/// if rs256.isValidSignature(Signature(bytes: signatureBytes), for: signingInput) { accept(); }
/// ```
public struct RSAPKCS1VerifyingKey[H]: VerifyingKey where H: PKCS1Digest {
    private var storage: RSAPublicKey;

    public init(key key: RSAPublicKey) {
        self.storage = key;
    }

    /// The underlying RSA key.
    public var key: RSAPublicKey { self.storage }

    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        let length = self.storage.byteCount;
        guard let some encoded = self.storage.recovered(from: signature.bytes, length: length) else { return false; }

        // EM = 0x00 0x01 FF…FF 0x00 DigestInfo, with at least 8 FF bytes.
        var digestInfo = H.digestInfoPrefix;
        digestInfo.append(contentsOf: H.hash(message).bytes);
        let padding = length - digestInfo.count - 3;
        if padding < 8 { return false; }
        var expected: [UInt8] = [0x00, 0x01];
        for _ in 0..<padding { expected.append(0xff); }
        expected.append(0x00);
        expected.append(contentsOf: digestInfo);
        constantTimeEquals(encoded, expected)
    }
}

/// An RSA key bound to RSASSA-PSS with hash `H` (RFC 8017 §8.1), using
/// `H` for MGF1 as well: JWT's PS256, PS384 and PS512.
///
/// The salt length defaults to the digest size, which is what JWT
/// requires and what nearly every signer uses.
///
/// # Examples
///
/// ```
/// let ps256 = RSAPSSVerifyingKey[SHA256](key: rsaKey);
/// let ok = ps256.isValidSignature(signature, for: message);
/// ```
public struct RSAPSSVerifyingKey[H]: VerifyingKey where H: Digest {
    private var storage: RSAPublicKey;
    private var saltCount: Int64;

    /// Binds `key` to PSS with a salt of `H.digestSize` bytes.
    public init(key key: RSAPublicKey) {
        self.storage = key;
        self.saltCount = H.digestSize;
    }

    /// Binds `key` to PSS with a salt of exactly `saltLength` bytes.
    public init(key key: RSAPublicKey, saltLength saltLength: Int64) {
        self.storage = key;
        self.saltCount = if saltLength < 0 { 0 } else { saltLength };
    }

    /// The underlying RSA key.
    public var key: RSAPublicKey { self.storage }

    /// The salt length signatures must use, in bytes.
    public var saltLength: Int64 { self.saltCount }

    /// EMSA-PSS-VERIFY (RFC 8017 §9.1.2).
    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        let hashCount = H.digestSize;
        // The encoded message is one bit shorter than the modulus.
        let encodedBits = self.storage.bitCount - 1;
        let length = (encodedBits + 7) / 8;
        guard let some encoded = self.storage.recovered(from: signature.bytes, length: length) else { return false; }
        if length < hashCount + self.saltCount + 2 { return false; }
        if encoded(length - 1) != 0xbc { return false; }

        // EM = maskedDB ‖ H ‖ 0xbc
        let dbCount = length - hashCount - 1;
        var digest: [UInt8] = [];
        digest.append(contentsOf: encoded(dbCount..<(length - 1)));
        // Bits of the first byte beyond `encodedBits` must be clear.
        let topMask: UInt8 = 0xff >> (8 * length - encodedBits);
        if encoded(0) & !topMask != 0 { return false; }

        // DB = maskedDB xor MGF1(H) = PS (zeros) ‖ 0x01 ‖ salt
        let mask = maskGeneration[H](digest, dbCount);
        var db: [UInt8] = [];
        for i in 0..<dbCount { db.append(encoded(i) ^ mask(i)); }
        db(0) = db(0) & topMask;
        let zeros = dbCount - self.saltCount - 1;
        for i in 0..<zeros {
            if db(i) != 0 { return false; }
        }
        if db(zeros) != 0x01 { return false; }

        // H' = Hash(eight zero bytes ‖ Hash(M) ‖ salt) must equal H.
        var hasher = H();
        hasher.update(Array[UInt8](repeating: 0, count: 8));
        hasher.update(H.hash(message).bytes);
        hasher.update(db(zeros + 1..<dbCount));
        constantTimeEquals(hasher.finalize().bytes, digest)
    }
}

/// MGF1 (RFC 8017 §B.2.1): `length` bytes of
/// `Hash(seed ‖ counter)` for counter = 0, 1, 2, …
func maskGeneration[H](seed: &Slice[UInt8], length: Int64) -> Array[UInt8] where H: Digest {
    var out: [UInt8] = [];
    var counter: UInt32 = 0;
    while out.count < length {
        var hasher = H();
        hasher.update(seed);
        hasher.update(counter.toBytesBigEndian());
        out.append(contentsOf: hasher.finalize().bytes);
        counter += 1;
    }
    var mask: [UInt8] = [];
    mask.append(contentsOf: out(0..<length));
    mask
}
