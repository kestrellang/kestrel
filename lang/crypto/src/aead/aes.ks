module crypto.aead

// The AES block cipher (FIPS 197). Counter modes such as GCM only need the
// encryption direction; decryption is here for CBC.
//
// The usual table-driven AES indexes a lookup table by secret bytes,
// and the cache then leaks the key through timing. This implementation
// is bitsliced instead: sixty-four state bytes (four blocks) are stored
// as eight 64-bit "planes", plane k holding bit k of every byte, and the
// S-box is computed as boolean algebra on whole planes: inversion in
// GF(2^8) by a fixed chain of multiplications, then the affine map. No
// memory access or branch depends on the key or the data.
//
// Where the CPU has instructions for AES, encryption uses those instead
// (`instructions.ks`).
//
// Byte i of block b sits at bit 16b + i of each plane, with the state in
// FIPS 197's column-major order (i = 4·column + row).

/// The expanded key.
struct AESKey {
    /// The round keys as the standard has them, 16 bytes each.
    var schedule: Array[UInt8]

    /// The round keys for the bitsliced code: one set of eight planes per
    /// round, each round key repeated across the four block positions. Empty
    /// if instructions do all the work this key is for.
    var roundKeys: Array[Array[UInt64]]

    /// The number of rounds: 10, 12 or 14.
    var rounds: Int64 { self.schedule.count / 16 - 1 }

    /// Expands a 16-, 24- or 32-byte key (FIPS 197 §5.2). The caller
    /// has checked the length. Set `forDecrypting` to use `decrypting`,
    /// which is always bitsliced.
    init(bytes key: Array[UInt8], forDecrypting forDecrypting: Bool = false) {
        let keyWords = key.count / 4;
        let rounds = keyWords + 6;
        var words: [UInt8] = [];
        words.append(contentsOf: key);
        var roundConstant: UInt8 = 1;
        var i = keyWords;
        while i < 4 * (rounds + 1) {
            var temp: [UInt8] = [];
            temp.append(contentsOf: words((4 * i - 4)..<(4 * i)));
            if i % keyWords == 0 {
                // RotWord, SubWord, then the round constant.
                temp = AES.substituted([temp(1), temp(2), temp(3), temp(0)]);
                temp(0) = temp(0) ^ roundConstant;
                // Doubling in GF(2^8); the constant is public.
                roundConstant = (roundConstant << 1) ^ (if roundConstant & 0x80 != 0 { 0x1b } else { 0x00 });
            } else if keyWords > 6 and i % keyWords == 4 {
                temp = AES.substituted(temp);
            }
            for j in 0..<4 {
                words.append(words(4 * (i - keyWords) + j) ^ temp(j));
            }
            i += 1;
        }

        self.schedule = words;
        self.roundKeys = [];
        if hasAESInstructions and not forDecrypting { return; }
        for round in 0..=rounds {
            var repeated: [UInt8] = [];
            for _ in 0..<4 {
                repeated.append(contentsOf: words((16 * round)..<(16 * round + 16)));
            }
            self.roundKeys.append(AES.packed(repeated));
        }
    }

    /// Encrypts four 16-byte blocks at once: `blocks` is 64 bytes in,
    /// and 64 bytes come back.
    func encrypting(blocks: Array[UInt8]) -> Array[UInt8] {
        if hasAESInstructions {
            // A copy of its own, because this writes through the pointer.
            var out = blocks(0..<64).toOwned();
            unsafe encryptBlocks(out.asUnsafeSlice().pointer.asRaw(), 4, self.schedule.asUnsafeSlice().pointer.asRaw(), self.rounds);
            return out;
        }
        var state = AES.packed(blocks);
        AES.addRoundKey(state, self.roundKeys(0));
        for round in 1..<self.rounds {
            state = AES.subBytes(state);
            AES.shiftRows(state);
            AES.mixColumns(state);
            AES.addRoundKey(state, self.roundKeys(round));
        }
        state = AES.subBytes(state);
        AES.shiftRows(state);
        AES.addRoundKey(state, self.roundKeys(self.rounds));
        AES.unpacked(state)
    }

    /// Decrypts four 16-byte blocks at once (FIPS 197 §5.3): the rounds of
    /// `encrypting` undone in reverse order.
    func decrypting(blocks: Array[UInt8]) -> Array[UInt8] {
        var state = AES.packed(blocks);
        AES.addRoundKey(state, self.roundKeys(self.rounds));
        var round = self.rounds - 1;
        while round >= 0 {
            // Three more ShiftRows bring each row full circle.
            for _ in 0..<3 { AES.shiftRows(state); }
            state = AES.inverseSubBytes(state);
            AES.addRoundKey(state, self.roundKeys(round));
            if round > 0 {
                // MixColumns multiplies by a matrix whose fourth power is
                // the identity, so three more times inverts it.
                for _ in 0..<3 { AES.mixColumns(state); }
            }
            round -= 1;
        }
        AES.unpacked(state)
    }
}

/// The bitsliced round functions.
struct AES {
    /// Spreads up to 64 bytes into eight bit planes.
    static func packed(bytes: Array[UInt8]) -> Array[UInt64] {
        var planes = Array[UInt64](repeating: 0, count: 8);
        for i in 0..<bytes.count {
            let byte = UInt64(from: bytes(i));
            for k in 0..<8 {
                planes(k) = planes(k) | (((byte >> k) & 1) << i);
            }
        }
        planes
    }

    /// Gathers eight bit planes back into 64 bytes.
    static func unpacked(planes: Array[UInt64]) -> Array[UInt8] {
        var bytes: [UInt8] = [];
        for i in 0..<64 {
            var byte: UInt64 = 0;
            for k in 0..<8 {
                byte = byte | (((planes(k) >> i) & 1) << k);
            }
            bytes.append(UInt8(truncating: byte));
        }
        bytes
    }

    /// The S-box applied to a few bytes, for the key schedule.
    static func substituted(bytes: Array[UInt8]) -> Array[UInt8] {
        if hasAESInstructions { return substitutedByInstruction(bytes); }
        let all = AES.unpacked(AES.subBytes(AES.packed(bytes)));
        var out: [UInt8] = [];
        out.append(contentsOf: all(0..<bytes.count));
        out
    }

    /// Reduces a product of up to degree 14 modulo the AES polynomial
    /// x^8 + x^4 + x^3 + x + 1, leaving the result in planes 0–7.
    static func reduce(mutating c: Array[UInt64]) {
        var degree: Int64 = 14;
        while degree >= 8 {
            let t = c(degree);
            c(degree - 8) = c(degree - 8) ^ t;
            c(degree - 7) = c(degree - 7) ^ t;
            c(degree - 5) = c(degree - 5) ^ t;
            c(degree - 4) = c(degree - 4) ^ t;
            degree -= 1;
        }
    }

    /// Multiplies, byte by byte, in GF(2^8).
    static func multiplied(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
        var c = Array[UInt64](repeating: 0, count: 15);
        for i in 0..<8 {
            for j in 0..<8 {
                c(i + j) = c(i + j) ^ (a(i) & b(j));
            }
        }
        AES.reduce(c);
        c
    }

    /// Squares, byte by byte, in GF(2^8). Squaring is linear in
    /// characteristic 2: it just spreads the bits out.
    static func squared(a: Array[UInt64]) -> Array[UInt64] {
        var c = Array[UInt64](repeating: 0, count: 15);
        for i in 0..<8 { c(2 * i) = a(i); }
        AES.reduce(c);
        c
    }

    /// x → x^254, the inverse in GF(2^8), with 0 → 0.
    static func inverted(x: Array[UInt64]) -> Array[UInt64] {
        let x2 = AES.squared(x);
        let x3 = AES.multiplied(x2, x);
        let x6 = AES.squared(x3);
        let x12 = AES.squared(x6);
        let x15 = AES.multiplied(x12, x3);
        let x30 = AES.squared(x15);
        let x60 = AES.squared(x30);
        let x120 = AES.squared(x60);
        let x126 = AES.multiplied(x120, x6);
        let x127 = AES.multiplied(x126, x);
        AES.squared(x127)
    }

    /// SubBytes: the inverse, then the affine map.
    static func subBytes(x: Array[UInt64]) -> Array[UInt64] {
        let inverse = AES.inverted(x);
        // s_i = b_i ^ b_(i+4) ^ b_(i+5) ^ b_(i+6) ^ b_(i+7) ^ c_i, c = 0x63.
        var out = Array[UInt64](repeating: 0, count: 8);
        for i in 0..<8 {
            out(i) = inverse(i) ^ inverse((i + 4) % 8) ^ inverse((i + 5) % 8)
                ^ inverse((i + 6) % 8) ^ inverse((i + 7) % 8);
        }
        out(0) = !out(0);
        out(1) = !out(1);
        out(5) = !out(5);
        out(6) = !out(6);
        out
    }

    /// InvSubBytes: the inverse affine map, then the inverse.
    static func inverseSubBytes(x: Array[UInt64]) -> Array[UInt64] {
        // b_i = s_(i+2) ^ s_(i+5) ^ s_(i+7) ^ d_i, d = 0x05.
        var out = Array[UInt64](repeating: 0, count: 8);
        for i in 0..<8 {
            out(i) = x((i + 2) % 8) ^ x((i + 5) % 8) ^ x((i + 7) % 8);
        }
        out(0) = !out(0);
        out(2) = !out(2);
        AES.inverted(out)
    }

    /// ShiftRows: row r rotates left by r columns. Within each 16-bit
    /// block lane, row r occupies bits r, r+4, r+8, r+12, so the rotation
    /// is a shift by 4r with the wrapped columns shifted the other way.
    static func shiftRows(mutating q: Array[UInt64]) {
        for k in 0..<8 {
            let x = q(k);
            q(k) = (x & 0x1111111111111111)
                | ((x & 0x2220222022202220) >> 4) | ((x & 0x0002000200020002) << 12)
                | ((x & 0x4400440044004400) >> 8) | ((x & 0x0044004400440044) << 8)
                | ((x & 0x8000800080008000) >> 12) | ((x & 0x0888088808880888) << 4);
        }
    }

    /// MixColumns: each byte becomes 2·a_r ^ 3·a_(r+1) ^ a_(r+2) ^ a_(r+3)
    /// over its column, written as xtime(a_r ^ a_(r+1)) ^ a_(r+1) ^
    /// a_(r+2) ^ a_(r+3). Rows of a column are adjacent bits, so "the
    /// byte one row down" is a rotation within each 4-bit group.
    static func mixColumns(mutating q: Array[UInt64]) {
        var down1 = Array[UInt64](repeating: 0, count: 8);
        var rest = Array[UInt64](repeating: 0, count: 8);
        var t = Array[UInt64](repeating: 0, count: 8);
        for k in 0..<8 {
            let x = q(k);
            down1(k) = ((x >> 1) & 0x7777777777777777) | ((x << 3) & 0x8888888888888888);
            let down2 = ((x >> 2) & 0x3333333333333333) | ((x << 2) & 0xcccccccccccccccc);
            let down3 = ((x >> 3) & 0x1111111111111111) | ((x << 1) & 0xeeeeeeeeeeeeeeee);
            rest(k) = down1(k) ^ down2 ^ down3;
            t(k) = x ^ down1(k);
        }
        // xtime: shift the planes up one and fold plane 7 into 0, 1, 3, 4.
        q(0) = t(7) ^ rest(0);
        q(1) = t(0) ^ t(7) ^ rest(1);
        q(2) = t(1) ^ rest(2);
        q(3) = t(2) ^ t(7) ^ rest(3);
        q(4) = t(3) ^ t(7) ^ rest(4);
        q(5) = t(4) ^ rest(5);
        q(6) = t(5) ^ rest(6);
        q(7) = t(6) ^ rest(7);
    }

    static func addRoundKey(mutating q: Array[UInt64], roundKey: Array[UInt64]) {
        for k in 0..<8 { q(k) = q(k) ^ roundKey(k); }
    }
}
