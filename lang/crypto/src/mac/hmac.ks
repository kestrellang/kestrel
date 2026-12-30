module crypto.mac

import crypto.bytes.(ByteValue)
import crypto.digest.(Digest)
import crypto.key.(SymmetricKey)

/// The output of a message authentication code.
///
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`,
/// so `tag == expected` is the right way to verify.
public struct AuthenticationCode: ByteValue, Equatable, Hashable {
    private var storage: Array[UInt8];

    public init(bytes bytes: &Slice[UInt8]) {
        self.storage = bytes.toOwned();
    }

    /// The raw tag bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }
}

/// HMAC: Keyed-hash message authentication code (RFC 2104).
///
/// Generic over any `Digest` implementation.
///
/// # Examples
///
/// ```
/// // One-shot
/// let tag = HMAC[SHA256].authenticate(data, using: key);
///
/// // Incremental
/// var mac = HMAC[SHA256](key: key);
/// mac.update(chunk1);
/// mac.update(chunk2);
/// let tag = mac.finalize();
///
/// // Verify a tag that arrived with the message (constant-time)
/// if HMAC[SHA256].isValidAuthenticationCode(received, for: data, using: key) { ... }
/// ```
public struct HMAC[H] where H: Digest {
    /// Hashers already fed the inner and outer padded key, so a copy of a
    /// fresh HMAC starts a new message without processing the key again.
    private var inner: H;
    private var outer: H;

    /// Starts an HMAC under `key`.
    public init(key key: SymmetricKey) {
        // A key longer than one block is hashed first (RFC 2104 §2).
        var block = if key.count > H.blockSize { H.hash(key.bytes).bytes } else { key.bytes };
        while block.count < H.blockSize { block.append(0); }

        var inner = H();
        var outer = H();
        for i in 0..<block.count { block(i) = block(i) ^ 0x36; }
        inner.update(block);
        for i in 0..<block.count { block(i) = block(i) ^ 0x36 ^ 0x5c; }
        outer.update(block);
        self.inner = inner;
        self.outer = outer;
    }

    public mutating func update(bytes: &Slice[UInt8]) {
        self.inner.update(bytes);
    }

    /// Authenticates everything left in `reader`, without holding it in
    /// memory. After an error the state is no use any more.
    public mutating func update[R](mutating contentsOf reader: R) -> () throws IoError
        where R: Readable, R: not Copyable, R: not Static {
        self.inner.update(contentsOf: reader)
    }

    public func finalize() -> AuthenticationCode {
        var outer = self.outer;
        outer.update(self.inner.finalize().bytes);
        AuthenticationCode(bytes: outer.finalize().bytes)
    }

    /// One-shot authentication.
    public static func authenticate(message: &Slice[UInt8], using key: SymmetricKey) -> AuthenticationCode {
        var mac = HMAC[H](key: key);
        mac.update(message);
        return mac.finalize();
    }

    /// Whether `code` is the authentication code of `message` under
    /// `key`, compared in constant time. This is how to check a tag or
    /// webhook signature that arrived as bytes: `==` on raw arrays leaks
    /// how much of a forged tag was right. A code of the wrong length is
    /// just invalid.
    public static func isValidAuthenticationCode(
        code: &Slice[UInt8], for message: &Slice[UInt8], using key: SymmetricKey
    ) -> Bool {
        AuthenticationCode(bytes: code) == HMAC[H].authenticate(message, using: key)
    }
}
