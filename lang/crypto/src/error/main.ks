module crypto.error

/// Errors from cryptographic operations.
public enum CryptoError {
    /// The authentication tag did not match: the ciphertext, AAD, nonce
    /// or key is wrong, or the data was tampered with.
    case AuthenticationFailure

    /// The key is not the size the algorithm requires (ChaCha20-Poly1305
    /// needs exactly 32 bytes).
    case InvalidKeySize

    /// A length is out of range: an output longer than the algorithm can
    /// produce (HKDF: 255 × digest size), a salt that is too short or too
    /// long, or a message too long to encrypt (RSA-OAEP, bcrypt).
    case InvalidLength

    /// An iteration count is less than 1.
    case InvalidIterationCount

    /// A cost parameter is out of range: scrypt's N, r or p, or Argon2's
    /// memory or parallelism.
    case InvalidParameter

    /// Encoded input is malformed: DER that isn't strictly canonical, a
    /// PEM block with bad base64, or a key or signature of the wrong
    /// length.
    case InvalidEncoding

    /// The PEM block holds something else, such as a public key where a
    /// private one was expected.
    case UnexpectedPEMLabel

    /// The private key is encrypted. Load it with
    /// `init(pemRepresentation:password:)`.
    case PasswordRequired

    /// The password doesn't decrypt the private key, or the encrypted key
    /// is damaged; the format can't tell the two apart.
    case IncorrectPassword

    /// The encoded key names an algorithm or curve other than the one
    /// the type implements.
    case UnsupportedAlgorithm

    /// The key is well-formed but not usable: a point that isn't on the
    /// curve, an RSA modulus that is too small or even, or a key
    /// agreement that produced the all-zero secret.
    case InvalidKey
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend CryptoError: Error {
    /// A short lowercase message, such as `"authentication failed"`.
    public func description() -> String {
        match self {
            .AuthenticationFailure => "authentication failed",
            .InvalidKeySize => "invalid key size",
            .InvalidLength => "invalid length",
            .InvalidIterationCount => "invalid iteration count",
            .InvalidParameter => "invalid cost parameter",
            .InvalidEncoding => "invalid encoding",
            .UnexpectedPEMLabel => "unexpected PEM label",
            .PasswordRequired => "password required",
            .IncorrectPassword => "incorrect password",
            .UnsupportedAlgorithm => "unsupported algorithm",
            .InvalidKey => "invalid key"
        }
    }

    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
