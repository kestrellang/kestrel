module crypto.mldsa

import crypto.bytes.(constantTimeEquals)
import crypto.digest.(SHAKE256)
import crypto.secret.(SecretBytes)

/// A parameter set of ML-DSA: `MLDSA44`, `MLDSA65` or `MLDSA87`.
///
/// Pick one by naming it as a type argument, as in
/// `MLDSAPrivateKey[MLDSA65].random()`. The set is closed: the arithmetic
/// behind the protocol is internal.
public protocol MLDSAParameters: Copyable {
    /// The number of rows and columns of the matrix, k and l.
    static var rowCount: Int64 { get }
    static var columnCount: Int64 { get }

    /// The largest secret coefficient, η, and the bits it is stored in.
    static var secretBound: UInt32 { get }
    static var secretBits: Int64 { get }

    /// The number of ±1 coefficients in a challenge, τ.
    static var challengeWeight: Int64 { get }

    /// The size of the challenge's hash, λ/4 bytes.
    static var challengeSize: Int64 { get }

    /// The bits a coefficient of the response takes: γ₁ is 2^(bits - 1).
    static var responseBits: Int64 { get }

    /// Whether γ₂ is (q - 1)/88 rather than (q - 1)/32.
    static var isCoarse: Bool { get }

    /// The most hints a signature may hold, ω.
    static var hintLimit: Int64 { get }

    /// The OID, DER-encoded without tag and length.
    static var objectIdentifier: Array[UInt8] { get }
}

/// ML-DSA-44: about as hard to break as AES-128, with 2,420-byte signatures.
public struct MLDSA44: MLDSAParameters {
    public static var rowCount: Int64 { 4 }
    public static var columnCount: Int64 { 4 }
    public static var secretBound: UInt32 { 2 }
    public static var secretBits: Int64 { 3 }
    public static var challengeWeight: Int64 { 39 }
    public static var challengeSize: Int64 { 32 }
    public static var responseBits: Int64 { 18 }
    public static var isCoarse: Bool { true }
    public static var hintLimit: Int64 { 80 }
    public static var objectIdentifier: Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11] }
}

/// ML-DSA-65: about as hard to break as AES-192, with 3,309-byte signatures.
/// The usual choice.
public struct MLDSA65: MLDSAParameters {
    public static var rowCount: Int64 { 6 }
    public static var columnCount: Int64 { 5 }
    public static var secretBound: UInt32 { 4 }
    public static var secretBits: Int64 { 4 }
    public static var challengeWeight: Int64 { 49 }
    public static var challengeSize: Int64 { 48 }
    public static var responseBits: Int64 { 20 }
    public static var isCoarse: Bool { false }
    public static var hintLimit: Int64 { 55 }
    public static var objectIdentifier: Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12] }
}

/// ML-DSA-87: about as hard to break as AES-256, with 4,627-byte signatures.
public struct MLDSA87: MLDSAParameters {
    public static var rowCount: Int64 { 8 }
    public static var columnCount: Int64 { 7 }
    public static var secretBound: UInt32 { 2 }
    public static var secretBits: Int64 { 3 }
    public static var challengeWeight: Int64 { 60 }
    public static var challengeSize: Int64 { 64 }
    public static var responseBits: Int64 { 20 }
    public static var isCoarse: Bool { false }
    public static var hintLimit: Int64 { 75 }
    public static var objectIdentifier: Array[UInt8] { [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x13] }
}

extend MLDSAParameters {
    static var publicKeySize: Int64 { 32 + 320 * Self.rowCount }
    static var signatureSize: Int64 {
        Self.challengeSize + 32 * Self.responseBits * Self.columnCount + Self.hintLimit + Self.rowCount
    }

    /// γ₁ and γ₂.
    static var responseBound: UInt32 { UInt32.one << (Self.responseBits - 1) }
    static var roundingBound: UInt32 { if Self.isCoarse { 95232 } else { 261888 } }

    /// β = τ · η: how far a challenge times a secret can reach.
    static var slack: UInt32 { UInt32(truncating: Self.challengeWeight) * Self.secretBound }

    /// The bits of a rounded coefficient, and how many values it has.
    static var roundedBits: Int64 { if Self.isCoarse { 6 } else { 4 } }
    static var roundedCount: UInt32 { if Self.isCoarse { 44 } else { 16 } }
}

/// The first `count` bytes of SHAKE256 of the parts joined (the function H).
func hashed(parts: Array[Array[UInt8]], count: Int64) -> Array[UInt8] {
    var shake = SHAKE256();
    for part in parts { shake.update(part); }
    var stream = shake.reader();
    stream.read(count: count)
}

/// The matrix Â for a seed ρ, row by row (ExpandA, algorithm 32).
func publicMatrix[P](seed: &Slice[UInt8]) -> Array[Polynomial] where P: MLDSAParameters {
    var out: [Polynomial] = [];
    for row in 0..<P.rowCount {
        for column in 0..<P.columnCount { out.append(Polynomial.sampledUniformly(seed, column, row)); }
    }
    out
}

/// One row of the matrix times a transformed vector, as an ordinary
/// polynomial.
func rowProduct(matrix: Array[Polynomial], row: Int64, vector: Array[Polynomial], zetas: &Slice[UInt32]) -> Polynomial {
    var out = Polynomial();
    for column in 0..<vector.count { out.addProduct(matrix(row * vector.count + column), vector(column)); }
    out.invertTransform(zetas);
    out
}

/// A public key, unpacked for verifying with.
struct VerificationKey[P] where P: MLDSAParameters {
    /// The encoding: ρ and then t₁.
    var bytes: Array[UInt8]
    /// H(pk), which goes into every message's hash.
    var digest: Array[UInt8]
    var matrix: Array[Polynomial]

    /// Unpacks an encoded key. Null if it has the wrong size; every string
    /// of the right size is a key.
    init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != P.publicKeySize { return null; }
        self.bytes = bytes.toOwned();
        self.digest = hashed([bytes.toOwned()], 64);
        self.matrix = publicMatrix[P](bytes(0..<32));
    }

    /// Wraps an encoded key whose matrix is known already.
    init(encoded bytes: Array[UInt8], matrix matrix: Array[Polynomial]) {
        self.digest = hashed([bytes], 64);
        self.bytes = bytes;
        self.matrix = matrix;
    }

    /// Checks a signature over a message hash μ (algorithm 8). Everything
    /// here is public, so the time may vary.
    func verify(signature: &Slice[UInt8], representative: Array[UInt8]) -> Bool {
        if signature.count != P.signatureSize { return false; }
        let zetas = zetaPowers();
        let challengeHash = signature(0..<P.challengeSize).toOwned();
        let partSize = 32 * P.responseBits;

        var response: [Polynomial] = [];
        for i in 0..<P.columnCount {
            let start = P.challengeSize + partSize * i;
            var z = Polynomial.decoding(signature(start..<(start + partSize)), P.responseBits, below: P.responseBound);
            if not z.isBelow(P.responseBound - P.slack) { return false; }
            z.transform(zetas);
            response.append(z);
        }
        guard let some hints = decodedHints[P](signature((P.challengeSize + partSize * P.columnCount)..<signature.count)) else { return false; }
        var challenge = Polynomial.sampledChallenge(challengeHash, P.challengeWeight);
        challenge.transform(zetas);

        var rounded: [UInt8] = [];
        for row in 0..<P.rowCount {
            // w = Az - c · t₁ · 2¹³
            var t = Polynomial.decoding(self.bytes((32 + 320 * row)..<(32 + 320 * (row + 1))), 10);
            for i in 0..<256 { t.coefficients(i) = t.coefficients(i) << 13; }
            t.transform(zetas);
            var w = rowProduct(self.matrix, row, response, zetas);
            w.subtract(Polynomial.product(challenge, t, zetas));

            // UseHint (algorithm 40): a hint moves the high part by one,
            // towards where the low part is.
            var (high, low) = w.split(coarse: P.isCoarse);
            for i in 0..<256 {
                if not hints(256 * row + i) { continue; }
                let x = low.coefficients(i);
                let step = if x > 0 and x <= P.roundingBound { 1 } else { P.roundedCount - 1 };
                high.coefficients(i) = (high.coefficients(i) + step) % P.roundedCount;
            }
            high.encode(P.roundedBits, rounded);
        }
        constantTimeEquals(hashed([representative, rounded], P.challengeSize), challengeHash)
    }
}

/// HintBitUnpack (algorithm 21): which coefficients have a hint. Null unless
/// the bytes are the one encoding that `encodedHints` makes, so that a
/// signature can't be changed into another valid one.
func decodedHints[P](bytes: &Slice[UInt8]) -> Array[Bool]? where P: MLDSAParameters {
    var out = Array[Bool](repeating: false, count: 256 * P.rowCount);
    var index: Int64 = 0;
    for row in 0..<P.rowCount {
        let end = Int64(from: bytes(P.hintLimit + row));
        if end < index or end > P.hintLimit { return null; }
        let first = index;
        while index < end {
            if index > first and bytes(index - 1) >= bytes(index) { return null; }
            out(256 * row + Int64(from: bytes(index))) = true;
            index += 1;
        }
    }
    for i in index..<P.hintLimit {
        if bytes(i) != 0 { return null; }
    }
    out
}

/// A private key, expanded for signing with.
struct SigningMaterial[P] where P: MLDSAParameters {
    /// The key as FIPS 204 stores it: `ρ ‖ K ‖ tr ‖ s₁ ‖ s₂ ‖ t₀`.
    var bytes: SecretBytes
    var matrix: Array[Polynomial]

    /// Makes the key pair for a 32-byte seed (algorithm 6). Returns the
    /// encoded public key as well.
    static func generate(seed: &Slice[UInt8]) -> (SigningMaterial[P], Array[UInt8]) {
        let zetas = zetaPowers();
        let size: [UInt8] = [UInt8(truncating: P.rowCount), UInt8(truncating: P.columnCount)];
        let expanded = SecretBytes(copying: hashed([seed.toOwned(), size], 128));
        let publicSeed = expanded.bytes(0..<32).toOwned();
        let secretSeed = SecretBytes(copying: expanded.bytes(32..<96));
        let matrix = publicMatrix[P](publicSeed);

        var secrets: [UInt8] = [];
        var s: [Polynomial] = [];
        for i in 0..<P.columnCount {
            var polynomial = Polynomial.sampledSmall(secretSeed.bytes, i, P.secretBound);
            polynomial.encode(P.secretBits, below: P.secretBound, secrets);
            polynomial.transform(zetas);
            s.append(polynomial);
        }

        // t = A · s₁ + s₂, of which the top bits become public.
        var publicKey = publicSeed;
        var remainder: [UInt8] = [];
        for row in 0..<P.rowCount {
            let error = Polynomial.sampledSmall(secretSeed.bytes, P.columnCount + row, P.secretBound);
            error.encode(P.secretBits, below: P.secretBound, secrets);
            var t = rowProduct(matrix, row, s, zetas);
            t.add(error);
            let (high, low) = t.splitAtBit13();
            high.encode(10, publicKey);
            low.encode(13, below: 4096, remainder);
        }

        var out = publicSeed;
        out.append(contentsOf: expanded.bytes(96..<128));
        out.append(contentsOf: hashed([publicKey], 64));
        out.append(contentsOf: secrets);
        out.append(contentsOf: remainder);
        (SigningMaterial[P](bytes: SecretBytes(copying: out), matrix: matrix), publicKey)
    }

    init(bytes bytes: SecretBytes, matrix matrix: Array[Polynomial]) {
        self.bytes = bytes;
        self.matrix = matrix;
    }

    /// Reads `count` transformed polynomials, stored from `offset` on.
    private func vector(offset: Int64, count: Int64, width: Int64, upper: UInt32, zetas: &Slice[UInt32]) -> Array[Polynomial] {
        let bytes = self.bytes.bytes;
        var out: [Polynomial] = [];
        for i in 0..<count {
            let start = offset + 32 * width * i;
            var polynomial = Polynomial.decoding(bytes(start..<(start + 32 * width)), width, below: upper);
            polynomial.transform(zetas);
            out.append(polynomial);
        }
        out
    }

    /// Signs a message hash μ (algorithm 7). `randomness` is 32 random
    /// bytes, or zeros for a signature that only depends on the message.
    ///
    /// Candidates are thrown away until one doesn't depend on the secrets.
    /// How many it takes is visible in the time, and is independent of the
    /// key as well.
    func sign(representative: Array[UInt8], randomness: &Slice[UInt8]) -> Array[UInt8] {
        let zetas = zetaPowers();
        let secretSize = 32 * P.secretBits;
        let secondOffset = 128 + secretSize * P.columnCount;
        let s1 = self.vector(128, P.columnCount, P.secretBits, P.secretBound, zetas);
        let s2 = self.vector(secondOffset, P.rowCount, P.secretBits, P.secretBound, zetas);
        let t0 = self.vector(secondOffset + secretSize * P.rowCount, P.rowCount, 13, 4096, zetas);
        let maskSeed = SecretBytes(copying: hashed([self.bytes.bytes(32..<64).toOwned(), randomness.toOwned(), representative], 64));

        var counter: Int64 = 0;
        loop {
            if let some signature = self.candidate(representative, maskSeed, counter, s1, s2, t0, zetas) { return signature; }
            counter += P.columnCount;
        }
    }

    /// One attempt at a signature, or null if it has to be thrown away.
    private func candidate(
        representative: Array[UInt8], maskSeed: SecretBytes, counter: Int64,
        s1: Array[Polynomial], s2: Array[Polynomial], t0: Array[Polynomial], zetas: &Slice[UInt32]
    ) -> Array[UInt8]? {
        var masks: [Polynomial] = [];
        var transformed: [Polynomial] = [];
        for i in 0..<P.columnCount {
            var y = Polynomial.sampledMask(maskSeed.bytes, counter + i, P.responseBits);
            masks.append(y);
            y.transform(zetas);
            transformed.append(y);
        }
        var commitment: [Polynomial] = [];
        var rounded: [UInt8] = [];
        for row in 0..<P.rowCount {
            let w = rowProduct(self.matrix, row, transformed, zetas);
            w.split(coarse: P.isCoarse).0.encode(P.roundedBits, rounded);
            commitment.append(w);
        }
        let challengeHash = hashed([representative, rounded], P.challengeSize);
        var challenge = Polynomial.sampledChallenge(challengeHash, P.challengeWeight);
        challenge.transform(zetas);

        // z = y + c · s₁
        var out = challengeHash;
        out.reserveCapacity(P.signatureSize);
        for i in 0..<P.columnCount {
            var z = Polynomial.product(challenge, s1(i), zetas);
            z.add(masks(i));
            if not z.isBelow(P.responseBound - P.slack) { return null; }
            z.encode(P.responseBits, below: P.responseBound, out);
        }

        // A hint marks where adding c · t₀, which the verifier can't, changes
        // the high part.
        var positions: [UInt8] = [];
        var ends: [UInt8] = [];
        for row in 0..<P.rowCount {
            var w = commitment(row);
            w.subtract(Polynomial.product(challenge, s2(row), zetas));
            let (high, low) = w.split(coarse: P.isCoarse);
            if not low.isBelow(P.roundingBound - P.slack) { return null; }
            let correction = Polynomial.product(challenge, t0(row), zetas);
            if not correction.isBelow(P.roundingBound) { return null; }
            w.add(correction);
            let (corrected, _) = w.split(coarse: P.isCoarse);
            for i in 0..<256 {
                if corrected.coefficients(i) != high.coefficients(i) { positions.append(UInt8(truncating: i)); }
            }
            if positions.count > P.hintLimit { return null; }
            ends.append(UInt8(truncating: positions.count));
        }
        while positions.count < P.hintLimit { positions.append(0); }
        out.append(contentsOf: positions);
        out.append(contentsOf: ends);
        out
    }
}
