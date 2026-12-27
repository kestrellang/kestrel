module crypto.rsa

import crypto.bytes.(constantTimeEquals)
import crypto.der.(DERRepresentable, DERReader, DER, KeyEnvelope, bytesEqual, unexpectedLabel)
import crypto.digest.(Digest, SignatureDigest, PKCS1Digest)
import crypto.error.(CryptoError)
import crypto.modular.(Modulus, bitLength, limbsFromBytes, bytesFromLimbs, limbsAreEqual, limbsAreLess)
import crypto.pem.(PEMDocument)
import crypto.signature.(Signature, VerifyingKey)

/// The rsaEncryption OID 1.2.840.113549.1.1.1 (RFC 8017), DER-encoded.
func rsaEncryptionOID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01] }

/// `bytes` without leading zero bytes; zero itself is one `0x00`.
func withoutLeadingZeros(bytes: &Slice[UInt8]) -> Array[UInt8] {
    if bytes.count == 0 { return [0]; }
    var start = 0;
    while start < bytes.count - 1 and bytes(start) == 0 { start += 1; }
    bytes(start..<bytes.count).toOwned()
}

/// The number of 64-bit limbs that hold `bytes`.
func limbCount(bytes: &Slice[UInt8]) -> Int64 { (bytes.count + 7) / 8 }

/// An RSA public key: a modulus and a public exponent.
///
/// The key alone can't verify or encrypt anything: RSA comes with a
/// choice of padding and hash, and accepting whichever one a message
/// claims is how algorithm-confusion attacks work. Bind the key to one
/// scheme first, with `RSAPKCS1VerifyingKey[H]`, `RSAPSSVerifyingKey[H]`
/// or `RSAOAEPEncryptingKey[H]`.
///
/// Keys shorter than 2048 or longer than 16384 bits are rejected.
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
    private var n: Modulus;
    private var e: UInt64;

    /// The smallest modulus accepted, in bits.
    public static var minimumBitCount: Int64 { 2048 }

    /// The largest modulus accepted, in bits. Verification time grows with
    /// the square of the size, so an unbounded key would let whoever
    /// supplies it stall the process.
    public static var maximumBitCount: Int64 { 16384 }

    /// Creates a key from big-endian `modulus` and `exponent` bytes, the
    /// form JWK's `n` and `e` take. Throws `.InvalidKey` if the modulus
    /// is even or not 2048 to 16384 bits, or the exponent is even, below 3
    /// or over 64 bits.
    public init(modulus modulus: &Slice[UInt8], exponent exponent: &Slice[UInt8]) throws CryptoError {
        let n = withoutLeadingZeros(modulus);
        let e = withoutLeadingZeros(exponent);
        if n.count > RSAPublicKey.maximumBitCount / 8 or e.count > 8 { throw CryptoError.InvalidKey; }
        let nLimbs = limbsFromBytes(n, limbCount(n));
        let eLimb = limbsFromBytes(e, 1)(0);
        if bitLength(nLimbs) < RSAPublicKey.minimumBitCount or nLimbs(0) & 1 == 0 { throw CryptoError.InvalidKey; }
        if eLimb < 3 or eLimb & 1 == 0 { throw CryptoError.InvalidKey; }
        self.n = Modulus(limbs: nLimbs);
        self.e = eLimb;
    }

    /// The modulus as big-endian bytes with no leading zero.
    public var modulus: Array[UInt8] { withoutLeadingZeros(bytesFromLimbs(self.n.limbs)) }

    /// The public exponent as big-endian bytes with no leading zero.
    public var exponent: Array[UInt8] { withoutLeadingZeros(self.e.toBytesBigEndian()) }

    /// The size of the modulus in bits, such as 2048.
    public var bitCount: Int64 { bitLength(self.n.limbs) }

    /// The size of the modulus, and so of every signature, in bytes.
    public var byteCount: Int64 { (self.bitCount + 7) / 8 }

    public func isEqual(to other: RSAPublicKey) -> Bool {
        bytesEqual(self.modulus, other.modulus) and self.e == other.e
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.modulus.asSlice());
        hasher.write(self.exponent.asSlice());
    }

    /// The modulus and exponent, ready for arithmetic.
    var montgomeryModulus: Modulus { self.n }
    var publicExponent: UInt64 { self.e }

    /// The public operation (RFC 8017 §5.1.1, §5.2.2): `input^e mod n` as
    /// `byteCount` big-endian bytes. Null unless `input` is exactly one
    /// modulus long and below the modulus. Its time depends on e, and on
    /// nothing about the input.
    func publicOperation(input: &Slice[UInt8]) -> Array[UInt8]? {
        let length = self.byteCount;
        if input.count != length { return null; }
        let value = limbsFromBytes(input, self.n.count);
        if limbsAreLess(value, self.n.limbs) != 1 { return null; }
        let result = bytesFromLimbs(self.n.decoded(self.n.publicPower(self.n.encoded(value), self.e)));
        result((result.count - length)..<result.count).toOwned()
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
        var decoded: RSAPublicKey throws CryptoError = .Err(unexpectedLabel(document.label, "PUBLIC KEY"));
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
        var outer = DERReader(bytes: der);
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
        guard let some encoded = self.storage.publicOperation(signature.bytes) else { return false; }

        // Build the one valid encoding and compare, instead of parsing.
        guard let some expected = pkcs1Encoded[H](message, length) else { return false; }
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
public struct RSAPSSVerifyingKey[H]: VerifyingKey where H: SignatureDigest {
    private var storage: RSAPublicKey;
    private var saltCount: Int64;

    /// Binds `key` to PSS with a salt of `H.digestSize` bytes.
    public init(key key: RSAPublicKey) {
        self.storage = key;
        self.saltCount = H.digestSize;
    }

    /// Binds `key` to PSS with a salt of exactly `saltLength` bytes.
    /// Throws `.InvalidLength` if it is negative or more than the modulus
    /// has room for.
    public init(key key: RSAPublicKey, saltLength saltLength: Int64) throws CryptoError {
        if saltLength < 0 or saltLength > longestSalt[H](key.bitCount) { throw CryptoError.InvalidLength; }
        self.storage = key;
        self.saltCount = saltLength;
    }

    /// Binds `key` to a salt length already checked.
    init(key key: RSAPublicKey, validSaltLength saltLength: Int64) {
        self.storage = key;
        self.saltCount = saltLength;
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
        guard let some recovered = self.storage.publicOperation(signature.bytes) else { return false; }
        // One byte shorter when that bit starts a byte of its own, which
        // must then be zero.
        if recovered.count > length and recovered(0) != 0 { return false; }
        let encoded = recovered((recovered.count - length)..<recovered.count).toOwned();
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

/// The longest PSS salt a modulus of `modulusBits` bits has room for.
func longestSalt[H](modulusBits: Int64) -> Int64 where H: Digest {
    (modulusBits - 1 + 7) / 8 - H.digestSize - 2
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
    out(0..<length).toOwned()
}
