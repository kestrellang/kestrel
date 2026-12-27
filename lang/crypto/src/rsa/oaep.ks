module crypto.rsa

import crypto.bytes.(bitMask)
import crypto.digest.(Digest)
import crypto.error.(CryptoError)
import crypto.modular.(limbsFromBytes, limbsAreLess, wordsAreEqual)
import crypto.random.(randomBytes)

/// An RSA public key bound to OAEP encryption with hash `H`, which MGF1
/// uses as well (RFC 8017 §7.1). `RSAOAEPEncryptingKey[SHA256]` is JWE's
/// RSA-OAEP-256, and `[SHA1]` its RSA-OAEP: unlike in a signature, SHA-1
/// is not broken here, though SHA-256 is the better choice.
///
/// It encrypts a few hundred bytes at most, `maximumMessageCount`, so use
/// it to send a symmetric key and encrypt the data with that. For a new
/// protocol prefer `HPKE`, which does all of this.
///
/// # Examples
///
/// ```
/// let encryptor = RSAOAEPEncryptingKey[SHA256](key: try RSAPublicKey(pemRepresentation: pem));
/// let wrapped = try encryptor.encrypt(contentKey.bytes);
/// ```
public struct RSAOAEPEncryptingKey[H] where H: Digest {
    private var storage: RSAPublicKey;

    public init(key key: RSAPublicKey) {
        self.storage = key;
    }

    /// The underlying RSA key.
    public var key: RSAPublicKey { self.storage }

    /// The longest message that fits, in bytes: 190 for a 2048-bit key
    /// with SHA-256.
    public var maximumMessageCount: Int64 { self.storage.byteCount - 2 * H.digestSize - 2 }

    /// Encrypts `message`. The ciphertext is as long as the modulus and
    /// different every time. `label` is authenticated but not sent: the
    /// other side must decrypt with the same one. Throws `.InvalidLength`
    /// if the message is longer than `maximumMessageCount`.
    public func encrypt(message: &Slice[UInt8], label label: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        self.encrypt(message, label: label, seed: randomBytes(count: H.digestSize))
    }

    /// Encrypts with a caller-supplied seed. Internal: a known seed is for
    /// reproducing test vectors.
    func encrypt(message: &Slice[UInt8], label label: &Slice[UInt8], seed seed: Array[UInt8]) -> Array[UInt8] throws CryptoError {
        if message.count > self.maximumMessageCount { throw CryptoError.InvalidLength; }
        // DB = Hash(label) ‖ zeros ‖ 01 ‖ message
        let dbCount = self.storage.byteCount - H.digestSize - 1;
        var db = H.hash(label).bytes;
        while db.count < dbCount - message.count - 1 { db.append(0); }
        db.append(0x01);
        db.append(contentsOf: message);

        // EM = 00 ‖ seed ^ MGF1(maskedDB) ‖ DB ^ MGF1(seed)
        let maskedDB = masked[H](db, seed);
        var encoded: [UInt8] = [0x00];
        encoded.append(contentsOf: masked[H](seed, maskedDB));
        encoded.append(contentsOf: maskedDB);
        return .Ok(self.storage.publicOperation(encoded).expect("a leading zero byte keeps the value below n"));
    }
}

/// An RSA private key bound to OAEP decryption with hash `H` (RFC 8017
/// §7.1.2).
///
/// # Examples
///
/// ```
/// let decryptor = RSAOAEPDecryptingKey[SHA256](key: privateKey);
/// let contentKey = SymmetricKey(bytes: try decryptor.decrypt(wrapped));
/// ```
public struct RSAOAEPDecryptingKey[H] where H: Digest {
    private var storage: RSAPrivateKey;

    public init(key key: RSAPrivateKey) {
        self.storage = key;
    }

    /// The underlying private key.
    public var key: RSAPrivateKey { self.storage }

    /// The key to encrypt to this one with.
    public var publicKey: RSAOAEPEncryptingKey[H] { RSAOAEPEncryptingKey[H](key: self.storage.publicKey) }

    /// Decrypts a message encrypted with the same `label`. Every failure
    /// throws the same `.AuthenticationFailure`, after the same amount of
    /// work: an attacker who can tell the reasons apart can decrypt any
    /// message by sending variations of it (Manger 2001).
    public func decrypt(ciphertext: &Slice[UInt8], label label: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        let publicKey = self.storage.publicKey;
        let hashCount = H.digestSize;
        let dbCount = publicKey.byteCount - hashCount - 1;
        // Whether these hold is public: they are about the key and the
        // ciphertext, not about what is inside it.
        if ciphertext.count != publicKey.byteCount or dbCount < hashCount + 1 { throw CryptoError.AuthenticationFailure; }
        let n = publicKey.montgomeryModulus;
        if limbsAreLess(limbsFromBytes(ciphertext, n.count), n.limbs) != 1 { throw CryptoError.AuthenticationFailure; }

        let encoded = self.storage.privateOperation(ciphertext);
        let maskedDB = encoded((1 + hashCount)..<encoded.count).toOwned();
        let seed = masked[H](encoded(1..<(1 + hashCount)), maskedDB);
        let db = masked[H](maskedDB, seed);

        // Collect every deviation in `bad`: a nonzero first byte, a wrong
        // label hash, and anything but zeros before the first 01.
        var bad = UInt64(from: encoded(0));
        let expected = H.hash(label).bytes;
        for i in 0..<hashCount { bad = bad | UInt64(from: db(i) ^ expected(i)); }
        var searching: UInt64 = 1;
        var start: UInt64 = 0;
        for i in hashCount..<dbCount {
            let byte = UInt64(from: db(i));
            let found = searching & wordsAreEqual(byte, 1);
            start = start | (bitMask(found) & UInt64(truncating: i + 1));
            searching = searching & (1 ^ found);
            bad = bad | (bitMask(searching) & byte);
        }
        if (bad | searching) != 0 { throw CryptoError.AuthenticationFailure; }
        return .Ok(db(Int64(truncating: start)..<dbCount).toOwned());
    }
}

/// `data ^ MGF1(seed)`.
func masked[H](data: &Slice[UInt8], seed: Array[UInt8]) -> Array[UInt8] where H: Digest {
    var out = maskGeneration[H](seed, data.count);
    for i in 0..<data.count { out(i) = out(i) ^ data(i); }
    out
}
