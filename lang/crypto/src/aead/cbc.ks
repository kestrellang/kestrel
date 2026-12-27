module crypto.aead

/// AES in cipher block chaining mode (NIST SP 800-38A §6.2) with PKCS #7
/// padding. Internal: CBC doesn't detect tampering, so it is only here
/// for the formats that prescribe it, which is encrypted private keys.
struct CBC {
    /// Pads `message` to whole blocks and encrypts it. `iv` is 16 bytes.
    static func encrypt(message: &Slice[UInt8], key: AESKey, iv: Array[UInt8]) -> Array[UInt8] {
        let padding = 16 - message.count % 16;
        var padded = message.toOwned();
        for _ in 0..<padding { padded.append(UInt8(truncating: padding)); }

        var out: [UInt8] = [];
        var previous = iv;
        var offset: Int64 = 0;
        while offset < padded.count {
            var block: [UInt8] = [];
            for i in 0..<16 { block.append(padded(offset + i) ^ previous(i)); }
            // Each block depends on the last, so the cipher's other three
            // lanes go unused.
            while block.count < 64 { block.append(0); }
            previous = key.encrypting(block)(0..<16).toOwned();
            out.append(contentsOf: previous);
            offset += 16;
        }
        out
    }

    /// Decrypts and removes the padding, or returns null if the length or
    /// the padding is wrong. Not for data an attacker can submit
    /// repeatedly: the null is a padding oracle.
    static func decrypt(ciphertext: &Slice[UInt8], key: AESKey, iv: Array[UInt8]) -> Array[UInt8]? {
        if ciphertext.count == 0 or ciphertext.count % 16 != 0 { return null; }
        // The value each decrypted byte is xored with: iv ‖ ciphertext.
        var chain = iv;
        chain.append(contentsOf: ciphertext);

        var out: [UInt8] = [];
        var offset: Int64 = 0;
        while offset < ciphertext.count {
            let count = if ciphertext.count - offset < 64 { ciphertext.count - offset } else { 64 };
            var blocks = ciphertext(offset..<(offset + count)).toOwned();
            while blocks.count < 64 { blocks.append(0); }
            let decrypted = key.decrypting(blocks);
            for i in 0..<count { out.append(decrypted(i) ^ chain(offset + i)); }
            offset += count;
        }

        let padding = Int64(from: out(out.count - 1));
        if padding < 1 or padding > 16 { return null; }
        for i in (out.count - padding)..<out.count {
            if Int64(from: out(i)) != padding { return null; }
        }
        out(0..<(out.count - padding)).toOwned()
    }
}
