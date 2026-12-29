module crypto.password

import crypto.aead.(SealedBox, XChaCha20Poly1305)
import crypto.bytes.(constantTimeEquals)
import crypto.error.(CryptoError)
import crypto.kdf.(Argon2id)
import crypto.key.(SymmetricKey)
import crypto.random.(randomBytes)

// The format, which is this package's own, with big-endian numbers:
//
//     version = 1 (1) ‖ memory in KiB (4) ‖ iterations (4) ‖ parallelism (4)
//     ‖ salt (16) ‖ commitment (32) ‖ nonce (24) ‖ ciphertext ‖ tag (16)
//
// Argon2id derives 64 bytes: the key, then the commitment. The commitment
// ties the box to one password. Without it, someone could craft a box that
// opens with many passwords, and learn from one attempt which half of a
// list the right one is in. What precedes the nonce is authenticated.

/// Encrypts data with a password.
///
/// A password is much easier to guess than a key, so each guess is made
/// expensive: sealing and opening take about half a second and 64 MiB of
/// memory. That does not rescue a weak password. For data that only
/// programs read, use a random key and `XChaCha20Poly1305`.
///
/// # Examples
///
/// ```
/// let sealed = try PasswordBox.seal(document, password: password);
/// let document = try PasswordBox.open(sealed, password: password);
/// ```
public struct PasswordBox {
    static var versionedHeaderSize: Int64 { 13 }
    static var saltSize: Int64 { 16 }
    static var headerSize: Int64 { 61 }

    /// Encrypts `message` so that only `password` opens it. `aad` is
    /// authenticated but not included: `open` needs the same. The result
    /// is 101 bytes longer than the message.
    public static func seal(
        message: &Slice[UInt8], password password: String, authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> Array[UInt8] throws CryptoError {
        // RFC 9106 §4, the second recommended option.
        PasswordBox.seal(message, password, aad, 65536, 3, 4)
    }

    /// Seals with other costs, which `open` finds in the header.
    static func seal(
        message: &Slice[UInt8], password: String, aad: &Slice[UInt8], memory: Int64, iterations: Int64, parallelism: Int64
    ) -> Array[UInt8] throws CryptoError {
        var out: [UInt8] = [1];
        for cost in [memory, iterations, parallelism] {
            out.append(contentsOf: UInt32(truncating: cost).toBytesBigEndian());
        }
        let salt = randomBytes(count: PasswordBox.saltSize);
        out.append(contentsOf: salt);
        let (key, commitment) = try PasswordBox.derive(password, salt, memory, iterations, parallelism);
        out.append(contentsOf: commitment);
        var authenticated = out;
        authenticated.append(contentsOf: aad);
        let box = try XChaCha20Poly1305.seal(message, using: key, authenticating: authenticated);
        out.append(contentsOf: box.combined);
        return .Ok(out);
    }

    /// Decrypts what `seal` returned.
    ///
    /// # Errors
    ///
    /// `.IncorrectPassword` for a wrong password or a damaged header,
    /// `.AuthenticationFailure` if the rest was changed or `aad` differs,
    /// `.InvalidEncoding` if this isn't a box, and `.InvalidParameter` if
    /// opening it would take over 1 GiB of memory or about a minute.
    public static func open(
        sealed: &Slice[UInt8], password password: String, authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> Array[UInt8] throws CryptoError {
        let headerSize = PasswordBox.headerSize;
        if sealed.count < headerSize or sealed(0) != 1 { throw CryptoError.InvalidEncoding; }
        guard let some box = SealedBox[XChaCha20Poly1305](combined: sealed(headerSize..<sealed.count)) else {
            throw CryptoError.InvalidEncoding;
        }
        let memory = PasswordBox.number(sealed, 1);
        let iterations = PasswordBox.number(sealed, 5);
        let parallelism = PasswordBox.number(sealed, 9);
        let scheme = PasswordScheme.Argon2id(memory: memory, iterations: iterations, parallelism: parallelism);
        if not scheme.isAffordable { throw CryptoError.InvalidParameter; }

        let saltStart = PasswordBox.versionedHeaderSize;
        let saltEnd = saltStart + PasswordBox.saltSize;
        let (key, commitment) = try PasswordBox.derive(password, sealed(saltStart..<saltEnd), memory, iterations, parallelism);
        if not constantTimeEquals(commitment, sealed(saltEnd..<headerSize).toOwned()) { throw CryptoError.IncorrectPassword; }
        var authenticated = sealed(0..<headerSize).toOwned();
        authenticated.append(contentsOf: aad);
        XChaCha20Poly1305.open(box, using: key, authenticating: authenticated)
    }

    /// The key and the commitment.
    static func derive(
        password: String, salt: &Slice[UInt8], memory: Int64, iterations: Int64, parallelism: Int64
    ) -> (SymmetricKey, Array[UInt8]) throws CryptoError {
        let derived = try Argon2id.deriveKey(
            password.bytes, salt: salt, memory: memory, iterations: iterations, parallelism: parallelism, length: 64);
        let bytes = derived.bytes;
        return .Ok((SymmetricKey(bytes: bytes(0..<32)), bytes(32..<64).toOwned()));
    }

    static func number(bytes: &Slice[UInt8], offset: Int64) -> Int64 {
        var value: Int64 = 0;
        for i in 0..<4 { value = value << 8 | Int64(from: bytes(offset + i)); }
        value
    }
}
