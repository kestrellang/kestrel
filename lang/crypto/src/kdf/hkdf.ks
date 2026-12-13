module crypto.kdf

import crypto.agreement.(SharedSecret)
import crypto.digest.(Digest)
import crypto.key.(SymmetricKey)
import crypto.error.(CryptoError)
import crypto.mac.(HMAC)

/// HKDF: HMAC-based key derivation function (RFC 5869).
///
/// All methods are static — HKDF has no accumulated state.
///
/// # Examples
///
/// ```
/// // Combined extract-and-expand (the common case); salt and info
/// // default to empty
/// let key = try HKDF[SHA256].deriveKey(inputKeyMaterial, length: 32, salt: salt, info: context);
///
/// // Two-phase (for protocols like TLS 1.3)
/// let prk = HKDF[SHA256].extract(inputKeyMaterial, salt: salt);
/// let key = try HKDF[SHA256].expand(prk, length: 32, info: context);
/// ```
public struct HKDF[H] where H: Digest {

    /// Extract: derives a fixed-length pseudorandom key from input key material.
    ///
    /// If salt is empty (the default), a string of zeros equal to the hash
    /// digest size is used.
    /// The result is key material, so it's a `SymmetricKey`, not a MAC tag.
    public static func extract(ikm: SymmetricKey, salt salt: &Slice[UInt8] = Array[UInt8]()) -> SymmetricKey {
        var effectiveSalt: [UInt8] = [];
        effectiveSalt.append(contentsOf: salt.asUnsafeSlice());
        if effectiveSalt.count == 0 {
            effectiveSalt = Array[UInt8](repeating: 0, count: H.digestSize);
        }
        let saltKey = SymmetricKey(bytes: effectiveSalt);
        var mac = HMAC[H](key: saltKey);
        mac.update(ikm.bytes);
        return SymmetricKey(bytes: mac.finalize().bytes);
    }

    /// Expand: derives output key material of the requested length from a PRK.
    ///
    /// Throws `.InvalidLength` if `length` is negative or exceeds
    /// 255 × digest size (RFC 5869 §2.3) — past that the one-byte block
    /// counter would wrap and repeat output.
    public static func expand(
        prk: SymmetricKey,
        length length: Int64,
        info info: &Slice[UInt8] = Array[UInt8]()
    ) -> SymmetricKey throws CryptoError {
        let hashLen = H.digestSize;
        if length < 0 or length > 255 * hashLen { throw CryptoError.InvalidLength; }
        let n = (length + hashLen - 1) / hashLen;

        var okm: [UInt8] = [];
        var prev: [UInt8] = [];

        for i in 1..=n {
            var mac = HMAC[H](key: prk);
            mac.update(prev);
            mac.update(info.asUnsafeSlice());
            let counter: UInt8 = UInt8(truncating: i);
            let counterBuf: Array[UInt8] = [counter];
            mac.update(counterBuf);
            let block = mac.finalize();
            prev = block.bytes;
            okm.append(contentsOf: prev.asUnsafeSlice());
        }

        var result: [UInt8] = [];
        for i in 0..<length {
            result.append(okm(i));
        }
        return .Ok(SymmetricKey(bytes: result));
    }

    /// Combined extract-and-expand in one call. Throws `.InvalidLength`
    /// under the same rule as `expand`.
    public static func deriveKey(
        ikm: SymmetricKey,
        length length: Int64,
        salt salt: &Slice[UInt8] = Array[UInt8](),
        info info: &Slice[UInt8] = Array[UInt8]()
    ) -> SymmetricKey throws CryptoError {
        let prk = HKDF[H].extract(ikm, salt: salt);
        return HKDF[H].expand(prk, length: length, info: info);
    }

    /// Derives a key from a key-agreement result: extract-and-expand
    /// with the shared secret as input key material. This is the normal
    /// way to turn a `SharedSecret` into something a cipher can use.
    /// Bind the key to its purpose with `info`, and derive one key per
    /// direction or use. Throws `.InvalidLength` under the same rule as
    /// `expand`.
    ///
    /// ```
    /// let secret = try mine.sharedSecret(with: theirs);
    /// let key = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: "chat v1 a->b".asByteSlice());
    /// ```
    public static func deriveKey(
        from secret: SharedSecret,
        length length: Int64,
        salt salt: &Slice[UInt8] = Array[UInt8](),
        info info: &Slice[UInt8] = Array[UInt8]()
    ) -> SymmetricKey throws CryptoError {
        return HKDF[H].deriveKey(SymmetricKey(bytes: secret.unsafeRawBytes), length: length, salt: salt, info: info);
    }
}
