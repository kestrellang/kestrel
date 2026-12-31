module crypto.mlkem

import crypto.digest.(SHA3_256, SHA3_512, SHAKE256)
import crypto.secret.(SecretBytes)

/// A parameter set of ML-KEM: `MLKEM768` or `MLKEM1024`.
///
/// Pick one by naming it as a type argument, as in
/// `MLKEMPrivateKey[MLKEM768].random()`. The set is closed: the arithmetic
/// behind the protocol is internal.
public protocol MLKEMParameters: Copyable {
    /// The number of polynomials in a vector, k.
    static var rank: Int64 { get }

    /// The bits kept of each coefficient in the two parts of a ciphertext,
    /// dᵤ and dᵥ.
    static var vectorBits: Int64 { get }
    static var scalarBits: Int64 { get }

    /// The OID, DER-encoded without tag and length.
    static var objectIdentifier: Array[UInt8] { get }

    /// The number of the mechanism in HPKE.
    static var kemIdentifier: UInt16 { get }
}

/// ML-KEM-768: about as hard to break as AES-192. The usual choice.
public struct MLKEM768: MLKEMParameters {
    public static var rank: Int64 { 3 }
    public static var vectorBits: Int64 { 10 }
    public static var scalarBits: Int64 { 4 }
    public static var objectIdentifier: Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, 0x02] }
    public static var kemIdentifier: UInt16 { 0x0041 }
}

/// ML-KEM-1024: about as hard to break as AES-256.
public struct MLKEM1024: MLKEMParameters {
    public static var rank: Int64 { 4 }
    public static var vectorBits: Int64 { 11 }
    public static var scalarBits: Int64 { 5 }
    public static var objectIdentifier: Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, 0x03] }
    public static var kemIdentifier: UInt16 { 0x0042 }
}

extend MLKEMParameters {
    static var publicKeySize: Int64 { 384 * Self.rank + 32 }
    static var ciphertextSize: Int64 { 32 * (Self.vectorBits * Self.rank + Self.scalarBits) }
}

/// SHA3-512 of `a ‖ b`, as two halves (the function G).
func hashHalves(a: &Slice[UInt8], b: &Slice[UInt8]) -> (SecretBytes, SecretBytes) {
    var hash = SHA3_512();
    hash.update(a);
    hash.update(b);
    let bytes = hash.finalize().bytes;
    (SecretBytes(copying: bytes(0..<32)), SecretBytes(copying: bytes(32..<64)))
}

/// The matrix Â for a seed ρ, row by row (FIPS 203 algorithm 13, steps 3
/// to 7).
func publicMatrix(seed: &Slice[UInt8], rank: Int64) -> Array[Polynomial] {
    var out: [Polynomial] = [];
    for row in 0..<rank {
        for column in 0..<rank { out.append(Polynomial.sampledUniformly(seed, column, row)); }
    }
    out
}

/// A public key, unpacked for encrypting with.
struct EncryptionKey[P] where P: MLKEMParameters {
    /// The encoding: t̂ and then ρ.
    var bytes: Array[UInt8]
    /// H(ek), which goes into every shared key.
    var digest: Array[UInt8]
    private var vector: Array[Polynomial]
    private var matrix: Array[Polynomial]

    /// Unpacks an encoded key. Null if it has the wrong size or holds a
    /// coefficient that isn't reduced (FIPS 203 §7.2).
    init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != P.publicKeySize { return null; }
        var vector: [Polynomial] = [];
        for i in 0..<P.rank {
            let polynomial = Polynomial.decoding(bytes((384 * i)..<(384 * (i + 1))), 12);
            for coefficient in polynomial.coefficients {
                if coefficient >= modulusQ { return null; }
            }
            vector.append(polynomial);
        }
        self.bytes = bytes.toOwned();
        self.digest = SHA3_256.hash(bytes).bytes;
        self.vector = vector;
        self.matrix = publicMatrix(bytes((384 * P.rank)..<bytes.count), P.rank);
    }

    init(bytes bytes: Array[UInt8], vector vector: Array[Polynomial], matrix matrix: Array[Polynomial]) {
        self.digest = SHA3_256.hash(bytes).bytes;
        self.bytes = bytes;
        self.vector = vector;
        self.matrix = matrix;
    }

    /// Encapsulates with the given 32 random bytes (algorithm 17). Returns
    /// the shared key and the ciphertext.
    func encapsulate(message: &Slice[UInt8]) -> (SecretBytes, Array[UInt8]) {
        let (key, randomness) = hashHalves(message, self.digest);
        (key, self.encrypt(message, randomness.bytes))
    }

    /// K-PKE.Encrypt (algorithm 14).
    func encrypt(message: &Slice[UInt8], randomness: &Slice[UInt8]) -> Array[UInt8] {
        let rank = P.rank;
        let zetas = zetaPowers();
        var y: [Polynomial] = [];
        for i in 0..<rank {
            var polynomial = Polynomial.sampledSmall(randomness, i);
            polynomial.transform(zetas);
            y.append(polynomial);
        }

        var out: [UInt8] = [];
        out.reserveCapacity(P.ciphertextSize);
        for i in 0..<rank {
            // uᵢ = NTT⁻¹(Âᵀ ∘ ŷ)ᵢ + e₁ᵢ
            var u = Polynomial();
            for j in 0..<rank { u.addProduct(self.matrix(j * rank + i), y(j), zetas); }
            u.invertTransform(zetas);
            u.add(Polynomial.sampledSmall(randomness, rank + i));
            u.compressed(P.vectorBits).encode(P.vectorBits, out);
        }

        // v = NTT⁻¹(t̂ᵀ ∘ ŷ) + e₂ + the message, one bit per coefficient
        var v = Polynomial();
        for j in 0..<rank { v.addProduct(self.vector(j), y(j), zetas); }
        v.invertTransform(zetas);
        v.add(Polynomial.sampledSmall(randomness, 2 * rank));
        v.add(Polynomial.decoding(message, 1).decompressed(1));
        v.compressed(P.scalarBits).encode(P.scalarBits, out);
        out
    }
}

/// A private key, expanded for decapsulating with.
struct DecapsulationKey[P] where P: MLKEMParameters {
    var encryptionKey: EncryptionKey[P]
    /// ŝ, encoded.
    var vector: SecretBytes
    /// The value the key for a bad ciphertext is derived from.
    var rejection: SecretBytes

    /// Makes the key pair for a 64-byte seed `d ‖ z` (algorithm 16).
    static func generate(seed: &Slice[UInt8]) -> DecapsulationKey[P] {
        let rank = P.rank;
        let zetas = zetaPowers();
        let (publicSeed, noiseSeed) = hashHalves(seed(0..<32), [UInt8(truncating: rank)]);
        let matrix = publicMatrix(publicSeed.bytes, rank);

        var secret: [Polynomial] = [];
        var encodedSecret: [UInt8] = [];
        for i in 0..<rank {
            var polynomial = Polynomial.sampledSmall(noiseSeed.bytes, i);
            polynomial.transform(zetas);
            polynomial.encode(12, encodedSecret);
            secret.append(polynomial);
        }

        // t̂ = Â ∘ ŝ + ê
        var vector: [Polynomial] = [];
        var encoded: [UInt8] = [];
        for i in 0..<rank {
            var t = Polynomial.sampledSmall(noiseSeed.bytes, rank + i);
            t.transform(zetas);
            for j in 0..<rank { t.addProduct(matrix(i * rank + j), secret(j), zetas); }
            t.encode(12, encoded);
            vector.append(t);
        }
        encoded.append(contentsOf: publicSeed.bytes);

        DecapsulationKey[P](
            encryptionKey: EncryptionKey[P](bytes: encoded, vector: vector, matrix: matrix),
            vector: SecretBytes(copying: encodedSecret),
            rejection: SecretBytes(copying: seed(32..<64)))
    }

    /// The expanded key as FIPS 203 stores it: `ŝ ‖ ek ‖ H(ek) ‖ z`.
    func encoded() -> Array[UInt8] {
        var out = self.vector.bytes;
        out.append(contentsOf: self.encryptionKey.bytes);
        out.append(contentsOf: self.encryptionKey.digest);
        out.append(contentsOf: self.rejection.bytes);
        out
    }

    /// The shared key for a ciphertext of the right size (algorithm 18).
    ///
    /// The ciphertext is checked by encrypting the message again. If the
    /// result differs, the key comes from `rejection` instead, without
    /// anything here, the timing included, showing which it was: telling
    /// them apart lets an attacker recover the private key.
    func decapsulate(ciphertext: &Slice[UInt8]) -> SecretBytes {
        let message = self.decrypt(ciphertext);
        let (key, randomness) = hashHalves(message.bytes, self.encryptionKey.digest);

        var hash = SHAKE256();
        hash.update(self.rejection.bytes);
        hash.update(ciphertext);
        var stream = hash.reader();
        let rejected = stream.read(count: 32);

        let expected = self.encryptionKey.encrypt(message.bytes, randomness.bytes);
        var difference: UInt32 = 0;
        for i in 0..<expected.count { difference = difference | UInt32(from: expected(i) ^ ciphertext(i)); }
        // All ones if any byte differs. `difference` is below 256.
        let mask = UInt8(truncating: UInt32.zero.subtractWrapping(difference) >> 24);

        let accepted = key.bytes;
        var out: [UInt8] = [];
        for i in 0..<32 { out.append(accepted(i) ^ ((accepted(i) ^ rejected(i)) & mask)); }
        SecretBytes(copying: out)
    }

    /// K-PKE.Decrypt (algorithm 15).
    private func decrypt(ciphertext: &Slice[UInt8]) -> SecretBytes {
        let zetas = zetaPowers();
        let secret = self.vector.bytes;
        let partSize = 32 * P.vectorBits;
        var product = Polynomial();
        for i in 0..<P.rank {
            var u = Polynomial.decoding(ciphertext((partSize * i)..<(partSize * (i + 1))), P.vectorBits).decompressed(P.vectorBits);
            u.transform(zetas);
            product.addProduct(Polynomial.decoding(secret((384 * i)..<(384 * (i + 1))), 12), u, zetas);
        }
        product.invertTransform(zetas);

        var w = Polynomial.decoding(ciphertext((partSize * P.rank)..<ciphertext.count), P.scalarBits).decompressed(P.scalarBits);
        w.subtract(product);
        var message: [UInt8] = [];
        w.compressed(1).encode(1, message);
        SecretBytes(copying: message)
    }
}
