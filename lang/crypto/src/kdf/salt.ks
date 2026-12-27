module crypto.kdf

import crypto.bytes.(ByteValue)
import crypto.random.(RandomlyGenerated, randomBytes)

/// A random salt for password hashing and key derivation.
///
/// At least 8 bytes (RFC 8018 §4.1); `Salt.random()` makes 16, and
/// `Salt.random(count:)` returns null below 8.
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`.
public struct Salt: ByteValue, RandomlyGenerated, Equatable, Hashable {
    private var storage: Array[UInt8];

    /// The shortest salt accepted, in bytes.
    public static var minimumCount: Int64 { 8 }

    /// Creates a salt from existing bytes. Returns null if shorter than
    /// `minimumCount`.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count < Salt.minimumCount { return null; }
        self.storage = bytes.toOwned();
    }

    /// A fresh 16-byte salt.
    public static func random() -> Salt { Salt(valid: randomBytes(count: 16)) }

    /// A fresh salt of `count` bytes, or null below `minimumCount`.
    public static func random(count count: Int64) -> Salt? {
        if count < Salt.minimumCount { return null; }
        Salt(valid: randomBytes(count: count))
    }

    init(valid bytes: Array[UInt8]) { self.storage = bytes; }

    /// The raw salt bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }
}
