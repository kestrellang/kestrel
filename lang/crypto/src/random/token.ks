module crypto.random

import crypto.bytes.(ByteValue)

/// An unguessable random token: session tokens, API keys, reset links.
///
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`.
/// `Hashable`, so tokens can key a session table.
public struct Token: ByteValue, RandomlyGenerated, Equatable, Hashable {
    private var storage: Array[UInt8];

    public init(bytes bytes: &Slice[UInt8]) {
        self.storage = bytes.toOwned();
    }

    /// A fresh 32-byte token: 256 bits of entropy.
    public static func random() -> Token { Token(bytes: randomBytes(count: 32)) }

    /// A fresh token of `count` bytes. Returns null below 16, which would
    /// be short enough to guess.
    public static func random(count count: Int64) -> Token? {
        if count < 16 { return null; }
        Token(bytes: randomBytes(count: count))
    }

    /// The raw token bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }
}
