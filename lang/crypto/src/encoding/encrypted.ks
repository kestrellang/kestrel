module crypto.der

import crypto.aead.(AESKey, CBC)
import crypto.digest.(Digest, SHA1, SHA224, SHA256, SHA384, SHA512)
import crypto.error.(CryptoError)
import crypto.kdf.(PBKDF2, Scrypt)
import crypto.key.(SymmetricKey)
import crypto.pem.(PEMDocument)
import crypto.random.(randomBytes)

// Private keys encrypted under a password: PKCS #8's
// EncryptedPrivateKeyInfo (RFC 5958 §3) with the PBES2 scheme of PKCS #5
// (RFC 8018), which is what `openssl genpkey -aes256` writes.

/// The PEM label of a PKCS #8 key encrypted under a password.
let encryptedPrivateKeyLabel: String = "ENCRYPTED PRIVATE KEY";

/// A private key that can be stored as PKCS #8, plain or encrypted under
/// a password.
///
/// # Examples
///
/// ```
/// let text = try key.encryptedPEMRepresentation(password: "correct horse");
/// let same = try Ed25519PrivateKey(pemRepresentation: text, password: "correct horse");
/// ```
public protocol PrivateKeyRepresentable: DERRepresentable {}

extend PrivateKeyRepresentable {
    /// Decodes a private key from PEM text encrypted under `password`
    /// (`ENCRYPTED PRIVATE KEY`). Reads PBES2 with AES-CBC and PBKDF2 or
    /// scrypt, which covers what OpenSSL has written by default since
    /// 1.1. Text that isn't encrypted loads as well, ignoring the
    /// password.
    ///
    /// Throws `.IncorrectPassword` if the password is wrong,
    /// `.UnsupportedAlgorithm` for any other encryption scheme.
    public init(pemRepresentation text: String, password password: String) throws CryptoError {
        var failure = CryptoError.InvalidEncoding;
        var decoded: Self? = null;
        match decryptedDocument(text, password) {
            .Ok(document) => match Self(pemDocument: document) {
                .Ok(key) => { decoded = key; },
                .Err(error) => { failure = error; }
            },
            .Err(error) => { failure = error; }
        };
        guard let some key = decoded else { throw failure; }
        self = key;
    }

    /// The key as PEM text encrypted under `password`: PBES2 with
    /// AES-256-CBC, and PBKDF2-HMAC-SHA256 with a random salt. OpenSSL
    /// and every PKCS #8 reader open it.
    ///
    /// `iterations` is the price of one password guess; the default
    /// follows OWASP's current advice. Throws `.InvalidIterationCount`
    /// outside 1 to 10,000,000, the most that loading accepts.
    public func encryptedPEMRepresentation(
        password password: String, iterations iterations: Int64 = 600000
    ) -> String throws CryptoError {
        let der = try PBES2.encrypt(self.derRepresentation, password, iterations);
        return .Ok(PEMDocument(label: encryptedPrivateKeyLabel, bytes: der).text);
    }
}

/// Parses `text` and, if it is encrypted, decrypts it into the plain
/// `PRIVATE KEY` block inside.
func decryptedDocument(text: String, password: String) -> PEMDocument throws CryptoError {
    let document = try PEMDocument(parsing: text);
    if document.label != encryptedPrivateKeyLabel { return .Ok(document); }
    return .Ok(PEMDocument(label: "PRIVATE KEY", bytes: try PBES2.decrypt(document.bytes, password)));
}

/// The PBES2 password-based encryption scheme (RFC 8018 §6.2).
struct PBES2 {
    /// Limits on the cost parameters a file can ask for, so that loading
    /// a hostile key can't hang the process or exhaust its memory.
    static var maximumIterations: Int64 { 2000000 }
    static var maximumScryptMemory: Int64 { 1 << 30 }

    // Object identifiers, DER-encoded without tag and length.
    static var pbes2OID: Array[UInt8] { [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x0d] }
    static var pbkdf2OID: Array[UInt8] { [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x0c] }
    static var scryptOID: Array[UInt8] { [0x2b, 0x06, 0x01, 0x04, 0x01, 0xda, 0x47, 0x04, 0x0b] }
    /// 1.2.840.113549.2.x, where x selects the HMAC's hash.
    static func hmacOID(hash: UInt8) -> Array[UInt8] { [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x02, hash] }
    /// 2.16.840.1.101.3.4.1.x, where x selects the AES key size and mode.
    static func aesOID(mode: UInt8) -> Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, mode] }

    /// `EncryptedPrivateKeyInfo ::= SEQUENCE { encryptionAlgorithm,
    /// encryptedData OCTET STRING }`.
    static func encrypt(plaintext: &Slice[UInt8], password: String, iterations: Int64) -> Array[UInt8] throws CryptoError {
        if iterations < 1 or iterations > PBES2.maximumIterations { throw CryptoError.InvalidIterationCount; }
        let salt = randomBytes(count: 16);
        let iv = randomBytes(count: 16);
        let key = try PBKDF2[SHA256].deriveKey(password.toBytes(), salt: salt, iterations: iterations, length: 32);

        var prf = DER.objectIdentifier(PBES2.hmacOID(0x09));
        prf.append(contentsOf: DER.nullElement());
        var parameters = DER.octetString(salt);
        parameters.append(contentsOf: DER.unsignedInteger(iterations.toBytesBigEndian()));
        parameters.append(contentsOf: DER.sequence(prf));
        var kdf = DER.objectIdentifier(PBES2.pbkdf2OID);
        kdf.append(contentsOf: DER.sequence(parameters));
        var cipher = DER.objectIdentifier(PBES2.aesOID(0x2a));
        cipher.append(contentsOf: DER.octetString(iv));
        var scheme = DER.sequence(kdf);
        scheme.append(contentsOf: DER.sequence(cipher));
        var algorithm = DER.objectIdentifier(PBES2.pbes2OID);
        algorithm.append(contentsOf: DER.sequence(scheme));

        var info = DER.sequence(algorithm);
        info.append(contentsOf: DER.octetString(CBC.encrypt(plaintext, AESKey(bytes: key.bytes), iv)));
        return .Ok(DER.sequence(info));
    }

    static func decrypt(der: &Slice[UInt8], password: String) -> Array[UInt8] throws CryptoError {
        var outer = DERReader(bytes: der);
        var info = try outer.readSequence();
        try outer.finish();
        var algorithm = try info.readSequence();
        let ciphertext = try info.readOctetString();
        try info.finish();

        let scheme = try algorithm.readObjectIdentifier();
        if not bytesEqual(scheme, PBES2.pbes2OID) { throw CryptoError.UnsupportedAlgorithm; }
        var parameters = try algorithm.readSequence();
        try algorithm.finish();
        var kdf = try parameters.readSequence();
        var cipher = try parameters.readSequence();
        try parameters.finish();

        let keySize = try PBES2.keySize(try cipher.readObjectIdentifier());
        let iv = try cipher.readOctetString();
        try cipher.finish();
        if iv.count != 16 { throw CryptoError.InvalidEncoding; }

        let key = try PBES2.derivedKey(kdf, password, keySize);
        // A wrong password shows up as bad padding or, once in a few
        // hundred tries, as garbage that isn't a DER SEQUENCE spanning
        // the whole plaintext.
        guard let some plaintext = CBC.decrypt(ciphertext, AESKey(bytes: key.bytes, forDecrypting: true), iv) else { throw CryptoError.IncorrectPassword; }
        var check = DERReader(bytes: plaintext);
        if check.readSequence().isErr or not check.isAtEnd { throw CryptoError.IncorrectPassword; }
        return .Ok(plaintext);
    }

    /// The key length of an AES-CBC object identifier.
    static func keySize(oid: Array[UInt8]) -> Int64 throws CryptoError {
        if bytesEqual(oid, PBES2.aesOID(0x02)) { return .Ok(16); }
        if bytesEqual(oid, PBES2.aesOID(0x16)) { return .Ok(24); }
        if bytesEqual(oid, PBES2.aesOID(0x2a)) { return .Ok(32); }
        throw CryptoError.UnsupportedAlgorithm;
    }

    /// Runs the key derivation function the file names.
    static func derivedKey(mutating kdf: DERReader, password: String, keySize: Int64) -> SymmetricKey throws CryptoError {
        let oid = try kdf.readObjectIdentifier();
        var parameters = try kdf.readSequence();
        try kdf.finish();
        let salt = try parameters.readOctetString();
        let bytes = password.toBytes();

        if bytesEqual(oid, PBES2.scryptOID) {
            let n = try parameters.readSmallInteger();
            let r = try parameters.readSmallInteger();
            let p = try parameters.readSmallInteger();
            try PBES2.checkKeyLength(parameters, keySize);
            try parameters.finish();
            // scrypt takes 128·n·r bytes, and time in proportion to n·r·p.
            if r < 1 or p < 1 or r > 1024 or p > 1024 { throw CryptoError.InvalidParameter; }
            if n > PBES2.maximumScryptMemory / (128 * r * p) { throw CryptoError.InvalidParameter; }
            // n must be a power of two, at least 2.
            var logN: Int64 = 1;
            while (1 << logN) < n { logN += 1; }
            if (1 << logN) != n { throw CryptoError.InvalidParameter; }
            return Scrypt.deriveKey(bytes, salt: salt, logN: logN, blockSize: r, parallelism: p, length: keySize);
        }

        if not bytesEqual(oid, PBES2.pbkdf2OID) { throw CryptoError.UnsupportedAlgorithm; }
        let iterations = try parameters.readSmallInteger();
        if iterations < 1 or iterations > PBES2.maximumIterations { throw CryptoError.InvalidIterationCount; }
        try PBES2.checkKeyLength(parameters, keySize);
        // The PRF defaults to HMAC-SHA-1 when absent.
        var prf: UInt8 = 0x07;
        if not parameters.isAtEnd {
            var algorithm = try parameters.readSequence();
            let name = try algorithm.readObjectIdentifier();
            prf = name(name.count - 1);
            if not bytesEqual(name, PBES2.hmacOID(prf)) { throw CryptoError.UnsupportedAlgorithm; }
            if not algorithm.isAtEnd { try algorithm.readNull(); }
            try algorithm.finish();
        }
        try parameters.finish();
        match prf {
            0x07 => PBKDF2[SHA1].deriveKey(bytes, salt: salt, iterations: iterations, length: keySize),
            0x08 => PBKDF2[SHA224].deriveKey(bytes, salt: salt, iterations: iterations, length: keySize),
            0x09 => PBKDF2[SHA256].deriveKey(bytes, salt: salt, iterations: iterations, length: keySize),
            0x0a => PBKDF2[SHA384].deriveKey(bytes, salt: salt, iterations: iterations, length: keySize),
            0x0b => PBKDF2[SHA512].deriveKey(bytes, salt: salt, iterations: iterations, length: keySize),
            _ => .Err(CryptoError.UnsupportedAlgorithm)
        }
    }

    /// Reads the optional `keyLength` field, which must agree with the
    /// cipher's.
    static func checkKeyLength(mutating parameters: DERReader, keySize: Int64) -> () throws CryptoError {
        guard let some tag = parameters.nextTag else { return .Ok(()); }
        if tag != DERTag.integer { return .Ok(()); }
        let length = try parameters.readSmallInteger();
        if length != keySize { throw CryptoError.InvalidEncoding; }
        return .Ok(());
    }
}
