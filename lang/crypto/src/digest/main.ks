module crypto.digest

import crypto.bytes.(ByteValue)

/// The output of a cryptographic hash function.
///
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`.
public struct DigestOutput: ByteValue, Equatable, Hashable {
    private var storage: Array[UInt8];

    public init(bytes bytes: &Slice[UInt8]) {
        self.storage = bytes.toOwned();
    }

    /// The raw digest bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }
}

/// A cryptographic hash function that maps arbitrary data to a fixed-size digest.
public protocol Digest {
    /// The size of the digest output in bytes.
    static var digestSize: Int64 { get }

    /// The internal block size in bytes. Used by HMAC and other
    /// constructions built on top of hash functions.
    static var blockSize: Int64 { get }

    /// Creates a fresh hasher with initial state.
    init()

    /// Feeds data into the hash function.
    mutating func update(bytes: &Slice[UInt8])

    /// Computes the final digest. The hasher state is unchanged, so
    /// you can continue calling `update` and `finalize` again to get
    /// the digest of a longer message.
    func finalize() -> DigestOutput
}

extend Digest {
    /// One-shot hash: a fresh hasher, one `update`, `finalize`. Defined
    /// once here, so it also works in generic code (`H.hash(data)`).
    public static func hash(bytes: &Slice[UInt8]) -> DigestOutput {
        var hasher = Self();
        hasher.update(bytes);
        hasher.finalize()
    }

    /// Feeds everything left in `reader` into the hash function, without
    /// holding it in memory.
    ///
    /// # Errors
    ///
    /// Whatever reading fails with. The hasher has then seen part of the
    /// data and is no use any more.
    public mutating func update[R](mutating contentsOf reader: R) -> () throws IoError
        where R: Readable, R: not Copyable, R: not Static {
        var buffer = Array[UInt8](repeating: 0, count: 65536);
        loop {
            match reader.read(into: buffer.asMutableSlice()) {
                .Ok(0) => { return .Ok(()); },
                .Ok(count) => { self.update(buffer(0..<count)); },
                .Err(error) => { if error.kind != .Interrupted { throw error; } }
            };
        }
    }

    /// Hashes everything left in `reader`.
    ///
    /// # Examples
    ///
    /// ```
    /// var input = Stdin();
    /// let digest = try SHA256.hash(contentsOf: input);
    /// ```
    public static func hash[R](mutating contentsOf reader: R) -> DigestOutput throws IoError
        where R: Readable, R: not Copyable, R: not Static {
        var hasher = Self();
        try hasher.update(contentsOf: reader);
        return .Ok(hasher.finalize());
    }

    /// Hashes a file of any size.
    ///
    /// # Examples
    ///
    /// ```
    /// let checksum = try SHA256.hash(contentsOfFile: "release.tar.gz").hexString;
    /// ```
    public static func hash(contentsOfFile path: Path) -> DigestOutput throws IoError {
        var file = try File.open(path);
        Self.hash(contentsOf: file)
    }
}
