module crypto.aead

import crypto.bytes.(constantTimeEquals)
import crypto.digest.(SHA256)
import crypto.error.(CryptoError)
import crypto.kdf.(HKDF)
import crypto.key.(SymmetricKey)
import crypto.random.(randomBytes)

// Encrypting data that is too long to hold in memory.
//
// `seal` needs the whole message, and `open` can't release a byte before
// it has checked the tag at the very end. A stream instead cuts the data
// into chunks that are sealed one by one. What makes that more than a loop
// is that nobody may reorder, repeat, drop or cut off chunks unnoticed.
// This is the STREAM construction of Hoang, Reyhanitabar, Rogaway and
// Vizár (2015), as used by age and Tink: each chunk's nonce holds its
// number and whether it is the last one.
//
// The format, which is this package's own:
//
//     salt (16) ‖ commitment (32) ‖ chunk ‖ chunk ‖ … ‖ last chunk
//
// Each chunk is 65,536 bytes of ciphertext, fewer in the last, then its
// 16-byte tag. Chunk i has the nonce `00… ‖ i (8 bytes, big-endian) ‖
// 01 if last, else 00`. The chunk key and the commitment are
// HKDF-SHA256(key, salt, label ‖ key size ‖ nonce size ‖ associated data).
// Every stream has its own chunk key, so the counting nonces never repeat
// under one, whatever the cipher. The commitment pins the key down: the
// tags of these ciphers alone can be made to match under two keys.

/// The parts of a stream both directions share.
struct StreamKey[A] where A: AEAD {
    var key: SymmetricKey
    var commitment: Array[UInt8]
    /// The number of chunks processed.
    var counter: UInt64

    static var saltSize: Int64 { 16 }
    static var headerSize: Int64 { 48 }
    static var chunkSize: Int64 { 65536 }

    init(key key: SymmetricKey, commitment commitment: Array[UInt8]) {
        self.key = key;
        self.commitment = commitment;
        self.counter = 0;
    }

    static func deriving(key: SymmetricKey, salt: &Slice[UInt8], aad: &Slice[UInt8]) -> StreamKey[A] throws CryptoError {
        if key.count != A.keySize { throw CryptoError.InvalidKeySize; }
        var info = "kestrel crypto stream v1".toBytes();
        info.append(0);
        info.append(UInt8(truncating: A.keySize));
        info.append(UInt8(truncating: A.nonceSize));
        info.append(contentsOf: aad);
        let derived = try HKDF[SHA256].deriveKey(key, length: A.keySize + 32, salt: salt, info: info);
        let okm = derived.bytes;
        let chunkKey = SymmetricKey(bytes: okm(0..<A.keySize));
        return .Ok(StreamKey[A](key: chunkKey, commitment: okm(A.keySize..<okm.count).toOwned()));
    }

    /// The nonce of the next chunk, which this counts.
    mutating func nextNonce(isLast isLast: Bool) -> A.Nonce {
        var bytes = Array[UInt8](repeating: 0, count: A.nonceSize - 9);
        bytes.append(contentsOf: self.counter.toBytesBigEndian());
        bytes.append(if isLast { 1 } else { 0 });
        self.counter += 1;
        A.Nonce(bytes: bytes).expect("the nonce has the cipher's size")
    }
}

/// Encrypts a stream of any length with cipher `A`, a piece at a time.
///
/// The encrypted stream is everything `update` and `finish` return, in
/// order. It is 48 bytes longer than the plaintext, plus 16 for each
/// 64 KiB. A stream that never got its `finish` is rejected by
/// `OpeningStream`, so an interrupted write can't pass for a complete one.
///
/// Any number of streams can share a key. A stream can't be copied: two
/// copies would encrypt different data under the same nonces.
///
/// # Examples
///
/// ```
/// var stream = try SealingStream[ChaCha20Poly1305](key: key, authenticating: "backup.tar".bytes);
/// while let some piece = input.next() { output.write(try stream.update(piece)); }
/// output.write(try stream.finish());
/// ```
public struct SealingStream[A]: not Copyable where A: AEAD {
    private var state: StreamKey[A];
    /// Plaintext not yet sealed: at most one chunk between calls, because
    /// a full chunk could still turn out to be the last.
    private var pending: Array[UInt8];
    /// The header, until the first call returns it.
    private var header: Array[UInt8];

    /// Starts a stream under `key`. `aad` is authenticated but not
    /// included: the opening side must supply the same. Throws
    /// `.InvalidKeySize` unless the key is `A.keySize` bytes.
    public init(key key: SymmetricKey, authenticating aad: &Slice[UInt8] = Array[UInt8]()) throws CryptoError {
        let salt = randomBytes(count: 16);
        let derived = StreamKey[A].deriving(key, salt, aad);
        if let .Err(error) = derived { throw error; }
        guard let .Ok(state) = derived else { throw CryptoError.InvalidKeySize; }
        var header = salt;
        header.append(contentsOf: state.commitment);
        self.header = header;
        self.state = state;
        self.pending = Array[UInt8]();
    }

    /// Adds plaintext and returns the ciphertext that is ready, which may
    /// be empty.
    public mutating func update(bytes: &Slice[UInt8]) -> Array[UInt8] throws CryptoError {
        self.pending.append(contentsOf: bytes);
        var out = self.header;
        self.header = Array[UInt8]();
        let size = StreamKey[A].chunkSize;
        var start: Int64 = 0;
        while self.pending.count - start > size {
            try self.seal(self.pending(start..<(start + size)).toOwned(), false, out);
            start += size;
        }
        if start > 0 { self.pending = self.pending(start..<self.pending.count).toOwned(); }
        return .Ok(out);
    }

    /// Seals what is left as the last chunk and returns the end of the
    /// stream. The stream can't be used afterwards.
    public consuming func finish() -> Array[UInt8] throws CryptoError {
        var out = self.header;
        try self.seal(self.pending, true, out);
        return .Ok(out);
    }

    private mutating func seal(chunk: Array[UInt8], isLast: Bool, mutating out: Array[UInt8]) -> () throws CryptoError {
        let nonce = self.state.nextNonce(isLast: isLast);
        let (ciphertext, tag) = try A.encrypt(chunk, using: self.state.key, nonce: nonce, authenticating: Array[UInt8]());
        out.append(contentsOf: ciphertext);
        out.append(contentsOf: tag);
        return .Ok(());
    }
}

/// Decrypts a stream written by `SealingStream` with the same cipher, a
/// piece at a time.
///
/// `update` only ever returns plaintext that has been authenticated: it is
/// what the sender wrote, in order. Only `finish` can tell that nothing is
/// missing at the end, though, so don't act on a stream as complete before
/// `finish` has returned.
///
/// # Examples
///
/// ```
/// var stream = try OpeningStream[ChaCha20Poly1305](key: key, authenticating: "backup.tar".bytes);
/// while let some piece = input.next() { output.write(try stream.update(piece)); }
/// output.write(try stream.finish());   // throws if the stream was cut short
/// ```
public struct OpeningStream[A]: not Copyable where A: AEAD {
    private var key: SymmetricKey;
    private var aad: Array[UInt8];
    /// Null until the whole header has arrived.
    private var state: StreamKey[A]?;
    private var pending: Array[UInt8];
    private var hasFailed: Bool;

    /// Starts reading a stream sealed under `key` with the same `aad`.
    /// Throws `.InvalidKeySize` unless the key is `A.keySize` bytes.
    public init(key key: SymmetricKey, authenticating aad: &Slice[UInt8] = Array[UInt8]()) throws CryptoError {
        if key.count != A.keySize { throw CryptoError.InvalidKeySize; }
        self.key = key;
        self.aad = aad.toOwned();
        self.state = null;
        self.pending = Array[UInt8]();
        self.hasFailed = false;
    }

    /// Adds ciphertext and returns the plaintext that is ready, which may
    /// be empty. Throws `.AuthenticationFailure` for a wrong key, other
    /// associated data or a stream that was tampered with, and on every
    /// call after that.
    public mutating func update(bytes: &Slice[UInt8]) -> Array[UInt8] throws CryptoError {
        self.pending.append(contentsOf: bytes);
        self.opened(isEnd: false)
    }

    /// Opens the last chunk and returns the end of the plaintext. Throws
    /// `.AuthenticationFailure` if the stream was cut short.
    public consuming func finish() -> Array[UInt8] throws CryptoError {
        self.opened(isEnd: true)
    }

    private mutating func opened(isEnd isEnd: Bool) -> Array[UInt8] throws CryptoError {
        if self.hasFailed { throw CryptoError.AuthenticationFailure; }
        // Cleared only when everything below succeeds.
        self.hasFailed = true;
        var out: [UInt8] = [];
        var start: Int64 = 0;
        if not self.state.isSome and self.pending.count >= StreamKey[A].headerSize {
            self.state = .Some(try self.readHeader());
            start = StreamKey[A].headerSize;
        }
        guard let some opening = self.state else {
            if isEnd { throw CryptoError.AuthenticationFailure; }
            self.hasFailed = false;
            return .Ok(out);
        }
        var state = opening;

        let size = StreamKey[A].chunkSize + A.tagSize;
        while self.pending.count - start > size {
            out.append(contentsOf: try OpeningStream[A].open(self.pending(start..<(start + size)), false, state));
            start += size;
        }
        if isEnd {
            let last = self.pending(start..<self.pending.count).toOwned();
            // The writer only leaves the last chunk empty if there was
            // nothing to write at all.
            if last.count == A.tagSize and state.counter > 0 { throw CryptoError.AuthenticationFailure; }
            out.append(contentsOf: try OpeningStream[A].open(last, true, state));
        } else if start > 0 {
            self.pending = self.pending(start..<self.pending.count).toOwned();
        }
        self.state = .Some(state);
        self.hasFailed = false;
        return .Ok(out);
    }

    private func readHeader() -> StreamKey[A] throws CryptoError {
        let saltSize = StreamKey[A].saltSize;
        let state = try StreamKey[A].deriving(self.key, self.pending(0..<saltSize), self.aad);
        let commitment = self.pending(saltSize..<StreamKey[A].headerSize).toOwned();
        if not constantTimeEquals(commitment, state.commitment) { throw CryptoError.AuthenticationFailure; }
        return .Ok(state);
    }

    private static func open(chunk: &Slice[UInt8], isLast: Bool, mutating state: StreamKey[A]) -> Array[UInt8] throws CryptoError {
        if chunk.count < A.tagSize { throw CryptoError.AuthenticationFailure; }
        let end = chunk.count - A.tagSize;
        let nonce = state.nextNonce(isLast: isLast);
        return A.decrypt(chunk(0..<end), tag: chunk(end..<chunk.count), using: state.key, nonce: nonce, authenticating: Array[UInt8]());
    }
}
