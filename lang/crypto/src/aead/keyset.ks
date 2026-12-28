module crypto.aead

import crypto.digest.(SHA256)
import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)

/// Several keys for one cipher, so that the key can be changed without
/// losing what was encrypted before.
///
/// New messages are sealed with the current key. Each starts with a short
/// identifier derived from its key, so `open` knows which of the keys to
/// use, the current one or an older one.
///
/// To change the key when several servers share it:
///
/// 1. Give every server the new key with `add(older:)`, so that all can
///    open what it seals.
/// 2. Then make it the current key everywhere with `rotate(to:)`.
/// 3. `remove` the old key once nothing sealed with it is left. `isCurrent`
///    tells which messages to seal again.
///
/// # Examples
///
/// ```
/// let keys = try AEADKeySet[XChaCha20Poly1305](current: key2026, older: [key2025]);
/// let sealed = try keys.seal(message);
/// let message = try keys.open(sealed);
///
/// if not keys.isCurrent(sealed) { store(try keys.seal(message)); }
/// ```
public struct AEADKeySet[A] where A: AEAD {
    /// The keys with their identifiers, the current one first.
    private var entries: Array[(Array[UInt8], SymmetricKey)];

    static var identifierSize: Int64 { 4 }

    /// Creates a set that seals with `current` and also opens what was
    /// sealed with one of `older`. Throws `.InvalidKeySize` unless every
    /// key is `A.keySize` bytes.
    public init(current current: SymmetricKey, older older: Array[SymmetricKey] = []) throws CryptoError {
        var entries = [(AEADKeySet[A].identifier(current), current)];
        var areRightSize = current.count == A.keySize;
        for key in older {
            areRightSize = areRightSize and key.count == A.keySize;
            entries.append((AEADKeySet[A].identifier(key), key));
        }
        if not areRightSize { throw CryptoError.InvalidKeySize; }
        self.entries = entries;
    }

    /// Makes `key` the current one and keeps the others for opening. Throws
    /// `.InvalidKeySize` unless it is `A.keySize` bytes.
    public mutating func rotate(to key: SymmetricKey) -> () throws CryptoError {
        if key.count != A.keySize { throw CryptoError.InvalidKeySize; }
        var entries = [(AEADKeySet[A].identifier(key), key)];
        for entry in self.entries {
            if not (entry.1 == key) { entries.append(entry); }
        }
        self.entries = entries;
        return .Ok(());
    }

    /// Adds a key that is only used to open, such as next year's key before
    /// every server has it. Does nothing if the set has it already. Throws
    /// `.InvalidKeySize` unless it is `A.keySize` bytes.
    public mutating func add(older key: SymmetricKey) -> () throws CryptoError {
        if key.count != A.keySize { throw CryptoError.InvalidKeySize; }
        for entry in self.entries {
            if entry.1 == key { return .Ok(()); }
        }
        self.entries.append((AEADKeySet[A].identifier(key), key));
        return .Ok(());
    }

    /// Drops an older key: what it sealed can't be opened any more. False,
    /// and nothing changes, if it is the current key or not in the set.
    public mutating func remove(key: SymmetricKey) -> Bool {
        for i in 1..<self.entries.count {
            if self.entries(i).1 == key {
                let _ = self.entries.remove(at: i);
                return true;
            }
        }
        false
    }

    /// Encrypts `message` with the current key and a random nonce, and
    /// authenticates `aad`, which is not included. The result is the key's
    /// identifier (4 bytes) followed by `SealedBox.combined`.
    public func seal(message: &Slice[UInt8], authenticating aad: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        let (identifier, key) = self.entries(0);
        var out = identifier;
        out.append(contentsOf: (try A.seal(message, using: key, authenticating: aad)).combined);
        return .Ok(out);
    }

    /// Decrypts what `seal` returned under any of the keys. Throws
    /// `.InvalidEncoding` if it is too short, and `.AuthenticationFailure`
    /// if none of the keys opens it.
    public func open(sealed: &Slice[UInt8], authenticating aad: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        let size = AEADKeySet[A].identifierSize;
        if sealed.count < size { throw CryptoError.InvalidEncoding; }
        guard let some box = SealedBox[A](combined: sealed(size..<sealed.count)) else { throw CryptoError.InvalidEncoding; }
        for (identifier, key) in self.entries {
            // Two keys can share an identifier, so a failure isn't final.
            if identifier != sealed(0..<size).toOwned() { continue; }
            if let .Ok(message) = A.open(box, using: key, authenticating: aad) { return .Ok(message); }
        }
        throw CryptoError.AuthenticationFailure;
    }

    /// Whether `sealed` names the current key, going by its identifier
    /// alone. False means that it is time to seal the message again.
    public func isCurrent(sealed: &Slice[UInt8]) -> Bool {
        let size = AEADKeySet[A].identifierSize;
        if sealed.count < size { return false; }
        sealed(0..<size).toOwned() == self.entries(0).0
    }

    /// Four bytes that tell keys apart and say nothing else about them.
    static func identifier(key: SymmetricKey) -> Array[UInt8] {
        let code = HMAC[SHA256].authenticate("kestrel crypto key identifier v1".bytes, using: key).bytes;
        code(0..<AEADKeySet[A].identifierSize).toOwned()
    }
}
