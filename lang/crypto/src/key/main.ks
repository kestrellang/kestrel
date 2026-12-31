module crypto.key

import crypto.bytes.(ByteValue)
import crypto.random.(RandomlyGenerated, randomBytes)
import crypto.secret.(SecretBytes)

/// A symmetric cryptographic key.
///
/// Wraps raw key material for use with HMAC, HKDF, and ciphers. `==` is
/// constant-time and `hexString` / `init(hex:)?` exist for loading and
/// storing keys deliberately, but a key is not `Hashable` and not
/// formattable, so it can't end up in a dictionary or a log line by
/// accident. The bytes are overwritten when the last copy is dropped.
///
/// To make a key for a cipher, ask the cipher: `AES128GCM.randomKey()`
/// has the right size by construction.
public struct SymmetricKey: ByteValue, RandomlyGenerated, Equatable, Cloneable {
    private var storage: SecretBytes;

    public init(bytes bytes: &Slice[UInt8]) {
        self.storage = SecretBytes(copying: bytes);
    }

    /// A fresh 32-byte key, which suits HMAC-SHA256 and every cipher with
    /// a 256-bit key.
    public static func random() -> SymmetricKey { SymmetricKey(bytes: randomBytes(count: 32)) }

    /// A fresh key of `count` bytes, or null if `count` is less than 1.
    public static func random(count count: Int64) -> SymmetricKey? {
        if count < 1 { return null; }
        SymmetricKey(bytes: randomBytes(count: count))
    }

    /// The raw key bytes.
    public var bytes: Array[UInt8] { self.storage.bytes }

    /// The key length in bytes.
    public var count: Int64 { self.storage.count }

    public func clone() -> SymmetricKey { SymmetricKey(storage: self.storage.clone()) }

    init(storage storage: SecretBytes) { self.storage = storage; }
}
