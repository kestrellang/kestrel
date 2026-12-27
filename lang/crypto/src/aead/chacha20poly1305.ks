module crypto.aead

import crypto.bytes.(ByteValue)
import crypto.key.(SymmetricKey)
import crypto.error.(CryptoError)

/// ChaCha20-Poly1305 authenticated encryption (RFC 8439).
///
/// # Examples
///
/// ```
/// let sealed = try ChaCha20Poly1305.seal(plaintext, using: key);
/// let plaintext = try ChaCha20Poly1305.open(sealed, using: key);
/// ```
public struct ChaCha20Poly1305: AEAD {
    public type Nonce = crypto.aead.Nonce

    /// The required key length in bytes.
    public static var keySize: Int64 { 32 }

    public static func encrypt(
        message: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError {
        try checkSizes(key, ChaCha20Poly1305.keySize, message.count, ChaCha20Poly1305.maximumCount);
        return .Ok(ChaCha20Poly1305.sealWith(message.asUnsafeSlice(), key.bytes, nonce.bytes, aad.asUnsafeSlice()));
    }

    public static func decrypt(
        ciphertext: &Slice[UInt8],
        tag tag: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        try checkSizes(key, ChaCha20Poly1305.keySize, ciphertext.count, ChaCha20Poly1305.maximumCount);
        return ChaCha20Poly1305.openWith(ciphertext.asUnsafeSlice(), tag, key.bytes, nonce.bytes, aad.asUnsafeSlice());
    }

    // --- internals, shared with XChaCha20Poly1305 ---

    /// The longest message in bytes: a 32-bit counter of 64-byte blocks,
    /// whose first block makes the Poly1305 key.
    static var maximumCount: Int64 { 274877906880 }

    /// RFC 8439 §2.8 with a 32-byte key and 12-byte nonce already
    /// checked: returns (ciphertext, tag).
    static func sealWith(
        plaintext: UnsafeSlice[UInt8],
        keyBytes: Array[UInt8],
        nonceBytes: Array[UInt8],
        aad: UnsafeSlice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) {
        let polyKey = ChaCha20Poly1305.polyKey(keyBytes, nonceBytes);
        // Encrypt starting at counter 1
        let ct = ChaCha20Poly1305.chachaEncrypt(keyBytes, nonceBytes, 1, plaintext);
        let tag = ChaCha20Poly1305.computeTag(polyKey, aad, ct.asUnsafeSlice());
        (ct, tag)
    }

    static func openWith(
        ciphertext: UnsafeSlice[UInt8],
        tag: &Slice[UInt8],
        keyBytes: Array[UInt8],
        nonceBytes: Array[UInt8],
        aad: UnsafeSlice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        let polyKey = ChaCha20Poly1305.polyKey(keyBytes, nonceBytes);
        // Verify the tag before releasing any plaintext.
        let expectedTag = ChaCha20Poly1305.computeTag(polyKey, aad, ciphertext);
        if not tagsMatch(tag, expectedTag) { throw CryptoError.AuthenticationFailure; }
        return .Ok(ChaCha20Poly1305.chachaEncrypt(keyBytes, nonceBytes, 1, ciphertext));
    }

    /// The Poly1305 one-time key: the first 32 bytes of block 0.
    static func polyKey(keyBytes: Array[UInt8], nonceBytes: Array[UInt8]) -> Array[UInt8] {
        var block = Array[UInt8](repeating: 0, count: 64);
        ChaCha20Poly1305.chachaBlock(keyBytes, nonceBytes, 0, block);
        var polyKey: [UInt8] = [];
        polyKey.append(contentsOf: block(0..<32));
        polyKey
    }

    // ========================================================================
    // ChaCha20 core
    // ========================================================================

    static func quarterRound(
        mutating state: Array[UInt32],
        a: Int64, b: Int64, c: Int64, d: Int64
    ) {
        state(a) = state(a).addWrapping(state(b)); state(d) = (state(d) ^ state(a)).rotateLeft(by: 16);
        state(c) = state(c).addWrapping(state(d)); state(b) = (state(b) ^ state(c)).rotateLeft(by: 12);
        state(a) = state(a).addWrapping(state(b)); state(d) = (state(d) ^ state(a)).rotateLeft(by: 8);
        state(c) = state(c).addWrapping(state(d)); state(b) = (state(b) ^ state(c)).rotateLeft(by: 7);
    }

    /// The initial state: constants, key, then four words of counter
    /// and nonce (`tail`).
    static func initialState(key: Array[UInt8], tail: Array[UInt32]) -> Array[UInt32] {
        var state: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574];
        for i in 0..<8 { state.append(loadLE32(key, i * 4)); }
        for i in 0..<4 { state.append(tail(i)); }
        state
    }

    /// The 20-round ChaCha permutation, in place.
    static func permute(mutating w: Array[UInt32]) {
        for round in 0..<10 {
            ChaCha20Poly1305.quarterRound(w, 0, 4,  8, 12);
            ChaCha20Poly1305.quarterRound(w, 1, 5,  9, 13);
            ChaCha20Poly1305.quarterRound(w, 2, 6, 10, 14);
            ChaCha20Poly1305.quarterRound(w, 3, 7, 11, 15);
            ChaCha20Poly1305.quarterRound(w, 0, 5, 10, 15);
            ChaCha20Poly1305.quarterRound(w, 1, 6, 11, 12);
            ChaCha20Poly1305.quarterRound(w, 2, 7,  8, 13);
            ChaCha20Poly1305.quarterRound(w, 3, 4,  9, 14);
        }
    }

    static func chachaBlock(
        key: Array[UInt8],
        nonce: Array[UInt8],
        counter: UInt32,
        mutating out: Array[UInt8]
    ) {
        let state = ChaCha20Poly1305.initialState(key, [counter, loadLE32(nonce, 0), loadLE32(nonce, 4), loadLE32(nonce, 8)]);
        var w = state;
        ChaCha20Poly1305.permute(w);

        for i in 0..<16 {
            let val = w(i).addWrapping(state(i));
            let off = i * 4;
            out(off) = UInt8(truncating: val);
            out(off + 1) = UInt8(truncating: val >> 8);
            out(off + 2) = UInt8(truncating: val >> 16);
            out(off + 3) = UInt8(truncating: val >> 24);
        }
    }

    /// HChaCha20 (draft-irtf-cfrg-xchacha §2.2): derives a 32-byte subkey
    /// from the key and the first 16 nonce bytes. It is the ChaCha
    /// permutation without the final addition, keeping the first and
    /// last rows.
    static func hchacha(key: Array[UInt8], nonce16: Array[UInt8]) -> Array[UInt8] {
        var w = ChaCha20Poly1305.initialState(key, [loadLE32(nonce16, 0), loadLE32(nonce16, 4), loadLE32(nonce16, 8), loadLE32(nonce16, 12)]);
        ChaCha20Poly1305.permute(w);
        var out: [UInt8] = [];
        for i in [0, 1, 2, 3, 12, 13, 14, 15] {
            out.append(contentsOf: w(i).toBytesLittleEndian());
        }
        out
    }

    static func chachaEncrypt(
        key: Array[UInt8],
        nonce: Array[UInt8],
        startCounter: UInt32,
        data: UnsafeSlice[UInt8]
    ) -> Array[UInt8] {
        var result: [UInt8] = [];
        var block = Array[UInt8](repeating: 0, count: 64);
        var counter = startCounter;
        var offset: Int64 = 0;

        while offset < data.count {
            ChaCha20Poly1305.chachaBlock(key, nonce, counter, block);
            counter = counter.addWrapping(1);
            var j: Int64 = 0;
            while j < 64 and offset < data.count {
                result.append(data(offset) ^ block(j));
                offset = offset + 1;
                j = j + 1;
            }
        }
        return result;
    }

    // ========================================================================
    // Poly1305 MAC
    // ========================================================================

    /// RFC 8439 §2.8 tag: Poly1305 over `aad ‖ pad16 ‖ ciphertext ‖ pad16 ‖
    /// len(aad) ‖ len(ciphertext)`, as ONE message — the pads make every block
    /// full, so only the length-free spec construction is valid here.
    static func computeTag(
        key: Array[UInt8],
        aad: UnsafeSlice[UInt8],
        ciphertext: UnsafeSlice[UInt8]
    ) -> Array[UInt8] {
        var mac: [UInt8] = [];
        mac.append(contentsOf: aad);
        while mac.count % 16 != 0 { mac.append(0); }
        mac.append(contentsOf: ciphertext);
        while mac.count % 16 != 0 { mac.append(0); }
        mac.append(contentsOf: UInt64(truncating: aad.count).toBytesLittleEndian().asUnsafeSlice());
        mac.append(contentsOf: UInt64(truncating: ciphertext.count).toBytesLittleEndian().asUnsafeSlice());
        ChaCha20Poly1305.poly1305(key, mac.asUnsafeSlice())
    }

    /// Poly1305 (RFC 8439 §2.5) with five 26-bit limbs, after poly1305-donna-32.
    /// 26-bit limbs keep every product below 2^55 and each five-term sum below
    /// 2^58, so the 130-bit arithmetic never overflows a `UInt64`.
    static func poly1305(key: Array[UInt8], message: UnsafeSlice[UInt8]) -> Array[UInt8] {
        let mask: UInt64 = 0x3ffffff;
        // r, clamped, split into 26-bit limbs; s_i = 5 r_i folds 2^130 ≡ 5.
        let r0 = UInt64(from: loadLE32(key, 0)) & 0x3ffffff;
        let r1 = (UInt64(from: loadLE32(key, 3)) >> 2) & 0x3ffff03;
        let r2 = (UInt64(from: loadLE32(key, 6)) >> 4) & 0x3ffc0ff;
        let r3 = (UInt64(from: loadLE32(key, 9)) >> 6) & 0x3f03fff;
        let r4 = (UInt64(from: loadLE32(key, 12)) >> 8) & 0x00fffff;
        let s1 = r1.multiplyWrapping(5);
        let s2 = r2.multiplyWrapping(5);
        let s3 = r3.multiplyWrapping(5);
        let s4 = r4.multiplyWrapping(5);

        var h0: UInt64 = 0;
        var h1: UInt64 = 0;
        var h2: UInt64 = 0;
        var h3: UInt64 = 0;
        var h4: UInt64 = 0;

        var offset: Int64 = 0;
        while offset < message.count {
            // A full block gets the 2^128 bit (1 << 24 in limb 4); the final
            // partial block is padded with 0x01 then zeros instead.
            var block = Array[UInt8](repeating: 0, count: 16);
            var hibit: UInt64 = 1 << 24;
            let len = message.count - offset;
            if len >= 16 {
                for i in 0..<16 { block(i) = message(offset + i); }
            } else {
                for i in 0..<len { block(i) = message(offset + i); }
                block(len) = 1;
                hibit = 0;
            }

            h0 = h0.addWrapping((UInt64(from: loadLE32(block, 0)) & mask));
            h1 = h1.addWrapping(((UInt64(from: loadLE32(block, 3)) >> 2) & mask));
            h2 = h2.addWrapping(((UInt64(from: loadLE32(block, 6)) >> 4) & mask));
            h3 = h3.addWrapping(((UInt64(from: loadLE32(block, 9)) >> 6) & mask));
            h4 = h4.addWrapping(((UInt64(from: loadLE32(block, 12)) >> 8) | hibit));

            // h *= r (mod 2^130 - 5)
            let d0 = h0.multiplyWrapping(r0).addWrapping(h1.multiplyWrapping(s4)).addWrapping(h2.multiplyWrapping(s3)).addWrapping(h3.multiplyWrapping(s2)).addWrapping(h4.multiplyWrapping(s1));
            var d1 = h0.multiplyWrapping(r1).addWrapping(h1.multiplyWrapping(r0)).addWrapping(h2.multiplyWrapping(s4)).addWrapping(h3.multiplyWrapping(s3)).addWrapping(h4.multiplyWrapping(s2));
            var d2 = h0.multiplyWrapping(r2).addWrapping(h1.multiplyWrapping(r1)).addWrapping(h2.multiplyWrapping(r0)).addWrapping(h3.multiplyWrapping(s4)).addWrapping(h4.multiplyWrapping(s3));
            var d3 = h0.multiplyWrapping(r3).addWrapping(h1.multiplyWrapping(r2)).addWrapping(h2.multiplyWrapping(r1)).addWrapping(h3.multiplyWrapping(r0)).addWrapping(h4.multiplyWrapping(s4));
            var d4 = h0.multiplyWrapping(r4).addWrapping(h1.multiplyWrapping(r3)).addWrapping(h2.multiplyWrapping(r2)).addWrapping(h3.multiplyWrapping(r1)).addWrapping(h4.multiplyWrapping(r0));

            var c = d0 >> 26;
            h0 = d0 & mask;
            d1 = d1.addWrapping(c); c = d1 >> 26; h1 = d1 & mask;
            d2 = d2.addWrapping(c); c = d2 >> 26; h2 = d2 & mask;
            d3 = d3.addWrapping(c); c = d3 >> 26; h3 = d3 & mask;
            d4 = d4.addWrapping(c); c = d4 >> 26; h4 = d4 & mask;
            h0 = h0.addWrapping(c.multiplyWrapping(5)); c = h0 >> 26; h0 = h0 & mask;
            h1 = h1.addWrapping(c);

            offset = offset + 16;
        }

        // Fully carry h.
        var c = h1 >> 26; h1 = h1 & mask;
        h2 = h2.addWrapping(c); c = h2 >> 26; h2 = h2 & mask;
        h3 = h3.addWrapping(c); c = h3 >> 26; h3 = h3 & mask;
        h4 = h4.addWrapping(c); c = h4 >> 26; h4 = h4 & mask;
        h0 = h0.addWrapping(c.multiplyWrapping(5)); c = h0 >> 26; h0 = h0 & mask;
        h1 = h1.addWrapping(c);

        // g = h + 5 - 2^130; if it doesn't go negative, h >= p and g is h mod p.
        var g0 = h0.addWrapping(5); c = g0 >> 26; g0 = g0 & mask;
        var g1 = h1.addWrapping(c); c = g1 >> 26; g1 = g1 & mask;
        var g2 = h2.addWrapping(c); c = g2 >> 26; g2 = g2 & mask;
        var g3 = h3.addWrapping(c); c = g3 >> 26; g3 = g3 & mask;
        let top = h4.addWrapping(c);
        if top >= 1 << 26 {
            h0 = g0; h1 = g1; h2 = g2; h3 = g3; h4 = top.subtractWrapping((1 << 26));
        }

        // Repack into four 32-bit words and add s (mod 2^128).
        let w0 = (h0 | (h1 << 26)) & 0xffffffff;
        let w1 = ((h1 >> 6) | (h2 << 20)) & 0xffffffff;
        let w2 = ((h2 >> 12) | (h3 << 14)) & 0xffffffff;
        let w3 = ((h3 >> 18) | (h4 << 8)) & 0xffffffff;

        var f = w0.addWrapping(UInt64(from: loadLE32(key, 16)));
        let t0 = UInt32(truncating: f & 0xffffffff);
        f = (f >> 32).addWrapping(w1).addWrapping(UInt64(from: loadLE32(key, 20)));
        let t1 = UInt32(truncating: f & 0xffffffff);
        f = (f >> 32).addWrapping(w2).addWrapping(UInt64(from: loadLE32(key, 24)));
        let t2 = UInt32(truncating: f & 0xffffffff);
        f = (f >> 32).addWrapping(w3).addWrapping(UInt64(from: loadLE32(key, 28)));
        let t3 = UInt32(truncating: f & 0xffffffff);

        var tag: [UInt8] = [];
        tag.append(contentsOf: t0.toBytesLittleEndian().asUnsafeSlice());
        tag.append(contentsOf: t1.toBytesLittleEndian().asUnsafeSlice());
        tag.append(contentsOf: t2.toBytesLittleEndian().asUnsafeSlice());
        tag.append(contentsOf: t3.toBytesLittleEndian().asUnsafeSlice());
        tag
    }

    // ========================================================================
    // Helpers
    // ========================================================================

    static func loadLE32(bytes: Array[UInt8], offset: Int64) -> UInt32 {
        let b0 = UInt32(from: bytes(offset));
        let b1 = UInt32(from: bytes(offset + 1));
        let b2 = UInt32(from: bytes(offset + 2));
        let b3 = UInt32(from: bytes(offset + 3));
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
    }
}

/// XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha): ChaCha20-Poly1305 with a
/// 24-byte nonce.
///
/// The longer nonce can be chosen at random for any number of messages,
/// which makes this the cipher to reach for when nothing dictates
/// another. It is what libsodium's `secretbox`-style APIs use.
///
/// # Examples
///
/// ```
/// let sealed = try XChaCha20Poly1305.seal(plaintext, using: key);
/// let plaintext = try XChaCha20Poly1305.open(sealed, using: key);
/// ```
public struct XChaCha20Poly1305: AEAD {
    public type Nonce = XNonce

    /// The required key length in bytes.
    public static var keySize: Int64 { 32 }

    public static func encrypt(
        message: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: XNonce,
        authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError {
        try checkSizes(key, XChaCha20Poly1305.keySize, message.count, ChaCha20Poly1305.maximumCount);
        let (subkey, inner) = XChaCha20Poly1305.derive(key.bytes, nonce.bytes);
        return .Ok(ChaCha20Poly1305.sealWith(message.asUnsafeSlice(), subkey, inner, aad.asUnsafeSlice()));
    }

    public static func decrypt(
        ciphertext: &Slice[UInt8],
        tag tag: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: XNonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError {
        try checkSizes(key, XChaCha20Poly1305.keySize, ciphertext.count, ChaCha20Poly1305.maximumCount);
        let (subkey, inner) = XChaCha20Poly1305.derive(key.bytes, nonce.bytes);
        return ChaCha20Poly1305.openWith(ciphertext.asUnsafeSlice(), tag, subkey, inner, aad.asUnsafeSlice());
    }

    /// The HChaCha20 subkey from the first 16 nonce bytes, and the inner
    /// 12-byte nonce: four zero bytes then the last 8 nonce bytes.
    static func derive(key: Array[UInt8], nonce: Array[UInt8]) -> (Array[UInt8], Array[UInt8]) {
        var head: [UInt8] = [];
        head.append(contentsOf: nonce(0..<16));
        var inner: [UInt8] = [0, 0, 0, 0];
        inner.append(contentsOf: nonce(16..<24));
        (ChaCha20Poly1305.hchacha(key, head), inner)
    }
}
