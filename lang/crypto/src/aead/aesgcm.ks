module crypto.aead

import crypto.bytes.(bitMask)
import crypto.key.(SymmetricKey)
import crypto.error.(CryptoError)

/// AES-128 in Galois/Counter Mode (NIST SP 800-38D) with a 12-byte nonce
/// and a 16-byte tag.
///
/// AES-GCM is here for interoperability: JWE, TLS records, Web Crypto
/// and most cloud KMS formats use it. With no format to match, prefer
/// `XChaCha20Poly1305`: this implementation is constant-time but pure
/// software, so it is far slower than hardware AES, and a repeated
/// nonce under GCM leaks the authentication key.
///
/// # Examples
///
/// ```
/// let sealed = try AES128GCM.seal(plaintext, using: key);   // 16-byte key
/// let plaintext = try AES128GCM.open(sealed, using: key);
/// ```
public struct AES128GCM: AEAD {
    public type Nonce = crypto.aead.Nonce

    /// The required key length in bytes.
    public static var keySize: Int64 { 16 }

    public static func encrypt(
        message: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce, authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError {
        try checkSizes(key, AES128GCM.keySize, message.count, GCM.maximumCount);
        return .Ok(GCM.seal(message, AESKey(bytes: key.bytes), nonce.bytes, aad));
    }

    public static func decrypt(
        ciphertext: &Slice[UInt8], tag tag: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        try checkSizes(key, AES128GCM.keySize, ciphertext.count, GCM.maximumCount);
        return GCM.open(ciphertext, tag, AESKey(bytes: key.bytes), nonce.bytes, aad);
    }
}

/// AES-192 in Galois/Counter Mode. See `AES128GCM`; the key is 24 bytes.
public struct AES192GCM: AEAD {
    public type Nonce = crypto.aead.Nonce

    /// The required key length in bytes.
    public static var keySize: Int64 { 24 }

    public static func encrypt(
        message: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce, authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError {
        try checkSizes(key, AES192GCM.keySize, message.count, GCM.maximumCount);
        return .Ok(GCM.seal(message, AESKey(bytes: key.bytes), nonce.bytes, aad));
    }

    public static func decrypt(
        ciphertext: &Slice[UInt8], tag tag: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        try checkSizes(key, AES192GCM.keySize, ciphertext.count, GCM.maximumCount);
        return GCM.open(ciphertext, tag, AESKey(bytes: key.bytes), nonce.bytes, aad);
    }
}

/// AES-256 in Galois/Counter Mode. See `AES128GCM`; the key is 32 bytes,
/// so `SymmetricKey.random()` fits.
public struct AES256GCM: AEAD {
    public type Nonce = crypto.aead.Nonce

    /// The required key length in bytes.
    public static var keySize: Int64 { 32 }

    public static func encrypt(
        message: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce, authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError {
        try checkSizes(key, AES256GCM.keySize, message.count, GCM.maximumCount);
        return .Ok(GCM.seal(message, AESKey(bytes: key.bytes), nonce.bytes, aad));
    }

    public static func decrypt(
        ciphertext: &Slice[UInt8], tag tag: &Slice[UInt8], using key: SymmetricKey, nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        try checkSizes(key, AES256GCM.keySize, ciphertext.count, GCM.maximumCount);
        return GCM.open(ciphertext, tag, AESKey(bytes: key.bytes), nonce.bytes, aad);
    }
}

/// A 128-bit GHASH value as two big-endian halves.
struct Block128 {
    var high: UInt64
    var low: UInt64

    /// Loads up to 16 bytes from `bytes` at `offset`, zero-padded.
    static func loading(bytes: &Slice[UInt8], offset: Int64) -> Block128 {
        var high: UInt64 = 0;
        var low: UInt64 = 0;
        for i in 0..<16 {
            let byte: UInt64 = if offset + i < bytes.count { UInt64(from: bytes(offset + i)) } else { 0 };
            if i < 8 { high = (high << 8) | byte; } else { low = (low << 8) | byte; }
        }
        Block128(high: high, low: low)
    }

    func toBytes() -> Array[UInt8] {
        var out: [UInt8] = self.high.toBytesBigEndian();
        out.append(contentsOf: self.low.toBytesBigEndian());
        out
    }

    /// Multiplication in GF(2^128) as GCM defines it (SP 800-38D §6.3),
    /// bit by bit with masks instead of branches or tables, so the
    /// timing doesn't depend on the authentication key.
    func multiplied(by h: Block128) -> Block128 {
        var zHigh: UInt64 = 0;
        var zLow: UInt64 = 0;
        var vHigh = h.high;
        var vLow = h.low;
        for i in 0..<128 {
            let word = if i < 64 { self.high } else { self.low };
            let bit = (word >> (63 - (i % 64))) & 1;
            let take = bitMask(bit);
            zHigh = zHigh ^ (vHigh & take);
            zLow = zLow ^ (vLow & take);
            // V = V >> 1, folding the dropped bit back in as R = 0xe1 ‖ 0…
            let carry = bitMask(vLow & 1);
            vLow = (vLow >> 1) | (vHigh << 63);
            vHigh = (vHigh >> 1) ^ (0xe100000000000000 & carry);
        }
        Block128(high: zHigh, low: zLow)
    }
}

/// Galois/Counter Mode over an expanded AES key (SP 800-38D §7), for
/// 96-bit nonces.
struct GCM {
    /// The longest message in bytes: 2³² blocks, less the two that the
    /// counter block and the tag use.
    static var maximumCount: Int64 { 68719476704 }

    static func seal(
        plaintext: &Slice[UInt8], key: AESKey, nonce: Array[UInt8], aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) {
        let (hashKey, tagMask) = GCM.setup(key, nonce);
        let ciphertext = GCM.counterMode(plaintext, key, nonce);
        (ciphertext, GCM.tag(hashKey, tagMask, aad, ciphertext))
    }

    static func open(
        ciphertext: &Slice[UInt8], tag: &Slice[UInt8], key: AESKey, nonce: Array[UInt8], aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        let (hashKey, tagMask) = GCM.setup(key, nonce);
        // Verify the tag before releasing any plaintext.
        if not tagsMatch(tag, GCM.tag(hashKey, tagMask, aad, ciphertext)) {
            throw CryptoError.AuthenticationFailure;
        }
        return .Ok(GCM.counterMode(ciphertext, key, nonce));
    }

    /// The counter block for a 96-bit nonce: nonce ‖ 32-bit big-endian
    /// counter. Counter 1 masks the tag; data starts at 2.
    static func counterBlock(nonce: Array[UInt8], counter: UInt32) -> Array[UInt8] {
        var block: [UInt8] = [];
        block.append(contentsOf: nonce);
        block.append(contentsOf: counter.toBytesBigEndian());
        block
    }

    /// One AES call yields both the hash key H = E(0) and the tag mask
    /// E(J0).
    static func setup(key: AESKey, nonce: Array[UInt8]) -> (Block128, Array[UInt8]) {
        var blocks = Array[UInt8](repeating: 0, count: 16);
        blocks.append(contentsOf: GCM.counterBlock(nonce, 1));
        blocks.append(contentsOf: Array[UInt8](repeating: 0, count: 32));
        let out = key.encrypting(blocks);
        var tagMask: [UInt8] = [];
        tagMask.append(contentsOf: out(16..<32));
        (Block128.loading(out, 0), tagMask)
    }

    /// XORs `input` with the AES-CTR keystream, four blocks per AES call.
    static func counterMode(input: &Slice[UInt8], key: AESKey, nonce: Array[UInt8]) -> Array[UInt8] {
        var out: [UInt8] = [];
        var counter: UInt32 = 2;
        var offset: Int64 = 0;
        while offset < input.count {
            var blocks: [UInt8] = [];
            for i in 0..<4 {
                blocks.append(contentsOf: GCM.counterBlock(nonce, counter.addWrapping(UInt32(truncating: i))));
            }
            counter = counter.addWrapping(4);
            let stream = key.encrypting(blocks);
            let end = if offset + 64 < input.count { offset + 64 } else { input.count };
            for i in offset..<end { out.append(input(i) ^ stream(i - offset)); }
            offset = end;
        }
        out
    }

    /// GHASH over aad ‖ pad ‖ ciphertext ‖ pad ‖ lengths, masked with E(J0).
    static func tag(hashKey: Block128, tagMask: Array[UInt8], aad: &Slice[UInt8], ciphertext: &Slice[UInt8]) -> Array[UInt8] {
        var y = Block128(high: 0, low: 0);
        var offset: Int64 = 0;
        while offset < aad.count {
            let block = Block128.loading(aad, offset);
            y = Block128(high: y.high ^ block.high, low: y.low ^ block.low).multiplied(by: hashKey);
            offset += 16;
        }
        offset = 0;
        while offset < ciphertext.count {
            let block = Block128.loading(ciphertext, offset);
            y = Block128(high: y.high ^ block.high, low: y.low ^ block.low).multiplied(by: hashKey);
            offset += 16;
        }
        let aadBits = UInt64(truncating: aad.count) * 8;
        let ciphertextBits = UInt64(truncating: ciphertext.count) * 8;
        y = Block128(high: y.high ^ aadBits, low: y.low ^ ciphertextBits).multiplied(by: hashKey);
        var out = y.toBytes();
        for i in 0..<16 { out(i) = out(i) ^ tagMask(i); }
        out
    }
}
