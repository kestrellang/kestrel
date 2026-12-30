module jwt

import crypto.curve25519.(Ed25519PrivateKey, Ed25519PublicKey)
import crypto.digest.(SHA256, SHA384, SHA512)
import crypto.ec.(P256, P384, P521, NISTCurve, ECPrivateKey, ECPublicKey, ECDSASigningKey, ECDSAVerifyingKey)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)
import crypto.rsa.(RSAPrivateKey, RSAPublicKey, RSAPKCS1SigningKey, RSAPKCS1VerifyingKey, RSAPSSSigningKey, RSAPSSVerifyingKey)
import crypto.signature.(Signature)
import quill.object.(Object)
import quill.value.(Value)

/// A key that signs tokens, together with the algorithm it signs with
/// (RFC 7518 §3.1, RFC 8037).
///
/// Which to pick: `EdDSA` or `ES256` when others verify the tokens, `HS256`
/// when only the service that makes them does. The RSA ones are for
/// compatibility.
///
/// # Examples
///
/// ```
/// let key = JWTSigningKey.EdDSA(Ed25519PrivateKey.random());
/// let shared = JWTSigningKey.HS256(SymmetricKey.random());
/// ```
public enum JWTSigningKey {
    /// HMAC with SHA-2. The key must be at least as long as the hash: 32,
    /// 48 or 64 bytes. A password is not a key.
    case HS256(SymmetricKey)
    case HS384(SymmetricKey)
    case HS512(SymmetricKey)
    /// RSA with PKCS #1 v1.5 padding.
    case RS256(RSAPrivateKey)
    case RS384(RSAPrivateKey)
    case RS512(RSAPrivateKey)
    /// RSA with PSS padding.
    case PS256(RSAPrivateKey)
    case PS384(RSAPrivateKey)
    case PS512(RSAPrivateKey)
    /// ECDSA; each algorithm has its own curve.
    case ES256(ECPrivateKey[P256])
    case ES384(ECPrivateKey[P384])
    case ES512(ECPrivateKey[P521])
    /// Ed25519.
    case EdDSA(Ed25519PrivateKey)

    /// The key that verifies this one's tokens. For HMAC that is the same
    /// secret, so whoever can verify can also sign.
    public var verifyingKey: JWTVerifyingKey {
        match self {
            .HS256(key) => .HS256(key), .HS384(key) => .HS384(key), .HS512(key) => .HS512(key),
            .RS256(key) => .RS256(key.publicKey), .RS384(key) => .RS384(key.publicKey), .RS512(key) => .RS512(key.publicKey),
            .PS256(key) => .PS256(key.publicKey), .PS384(key) => .PS384(key.publicKey), .PS512(key) => .PS512(key.publicKey),
            .ES256(key) => .ES256(key.publicKey), .ES384(key) => .ES384(key.publicKey), .ES512(key) => .ES512(key.publicKey),
            .EdDSA(key) => .EdDSA(key.publicKey)
        }
    }

    /// The algorithm's name, as in the `alg` header.
    public var algorithm: String { self.verifyingKey.algorithm }

    func signature(for message: &Slice[UInt8]) -> Array[UInt8] throws JWTError {
        match self {
            .HS256(key) => {
                if key.count < 32 { throw JWTError.KeyTooShort; }
                .Ok(HMAC[SHA256].authenticate(message, using: key).bytes)
            },
            .HS384(key) => {
                if key.count < 48 { throw JWTError.KeyTooShort; }
                .Ok(HMAC[SHA384].authenticate(message, using: key).bytes)
            },
            .HS512(key) => {
                if key.count < 64 { throw JWTError.KeyTooShort; }
                .Ok(HMAC[SHA512].authenticate(message, using: key).bytes)
            },
            .RS256(key) => .Ok(RSAPKCS1SigningKey[SHA256](key: key).signature(for: message).bytes),
            .RS384(key) => .Ok(RSAPKCS1SigningKey[SHA384](key: key).signature(for: message).bytes),
            .RS512(key) => .Ok(RSAPKCS1SigningKey[SHA512](key: key).signature(for: message).bytes),
            .PS256(key) => .Ok(RSAPSSSigningKey[SHA256](key: key).signature(for: message).bytes),
            .PS384(key) => .Ok(RSAPSSSigningKey[SHA384](key: key).signature(for: message).bytes),
            .PS512(key) => .Ok(RSAPSSSigningKey[SHA512](key: key).signature(for: message).bytes),
            .ES256(key) => .Ok(ECDSASigningKey[P256, SHA256](key: key).signature(for: message).bytes),
            .ES384(key) => .Ok(ECDSASigningKey[P384, SHA384](key: key).signature(for: message).bytes),
            .ES512(key) => .Ok(ECDSASigningKey[P521, SHA512](key: key).signature(for: message).bytes),
            .EdDSA(key) => .Ok(key.signature(for: message).bytes)
        }
    }
}

/// A key that verifies tokens, together with the one algorithm it accepts.
///
/// The algorithm is part of the key, never taken from the token. A verifier
/// that lets the token choose can be handed an RSA public key as an HMAC
/// secret, or no signature at all.
///
/// # Examples
///
/// ```
/// let key = JWTVerifyingKey.RS256(try RSAPublicKey(pemRepresentation: pem));
/// ```
public enum JWTVerifyingKey {
    case HS256(SymmetricKey)
    case HS384(SymmetricKey)
    case HS512(SymmetricKey)
    case RS256(RSAPublicKey)
    case RS384(RSAPublicKey)
    case RS512(RSAPublicKey)
    case PS256(RSAPublicKey)
    case PS384(RSAPublicKey)
    case PS512(RSAPublicKey)
    case ES256(ECPublicKey[P256])
    case ES384(ECPublicKey[P384])
    case ES512(ECPublicKey[P521])
    case EdDSA(Ed25519PublicKey)

    /// The algorithm's name, as in the `alg` header.
    public var algorithm: String {
        match self {
            .HS256(_) => "HS256", .HS384(_) => "HS384", .HS512(_) => "HS512",
            .RS256(_) => "RS256", .RS384(_) => "RS384", .RS512(_) => "RS512",
            .PS256(_) => "PS256", .PS384(_) => "PS384", .PS512(_) => "PS512",
            .ES256(_) => "ES256", .ES384(_) => "ES384", .ES512(_) => "ES512",
            .EdDSA(_) => "EdDSA"
        }
    }

    /// Whether a token with this `alg` can be for this key. RFC 9864 renames
    /// `EdDSA` to `Ed25519` when the key is on that curve.
    func accepts(algorithm: String) -> Bool {
        algorithm == self.algorithm or (algorithm == "Ed25519" and self.algorithm == "EdDSA")
    }

    func check(bytes: Array[UInt8], for message: &Slice[UInt8]) -> () throws JWTError {
        let signature = Signature(bytes: bytes);
        let isValid = match self {
            .HS256(key) => {
                if key.count < 32 { throw JWTError.KeyTooShort; }
                HMAC[SHA256].isValidAuthenticationCode(bytes, for: message, using: key)
            },
            .HS384(key) => {
                if key.count < 48 { throw JWTError.KeyTooShort; }
                HMAC[SHA384].isValidAuthenticationCode(bytes, for: message, using: key)
            },
            .HS512(key) => {
                if key.count < 64 { throw JWTError.KeyTooShort; }
                HMAC[SHA512].isValidAuthenticationCode(bytes, for: message, using: key)
            },
            .RS256(key) => RSAPKCS1VerifyingKey[SHA256](key: key).isValidSignature(signature, for: message),
            .RS384(key) => RSAPKCS1VerifyingKey[SHA384](key: key).isValidSignature(signature, for: message),
            .RS512(key) => RSAPKCS1VerifyingKey[SHA512](key: key).isValidSignature(signature, for: message),
            .PS256(key) => RSAPSSVerifyingKey[SHA256](key: key).isValidSignature(signature, for: message),
            .PS384(key) => RSAPSSVerifyingKey[SHA384](key: key).isValidSignature(signature, for: message),
            .PS512(key) => RSAPSSVerifyingKey[SHA512](key: key).isValidSignature(signature, for: message),
            .ES256(key) => ECDSAVerifyingKey[P256, SHA256](key: key).isValidSignature(signature, for: message),
            .ES384(key) => ECDSAVerifyingKey[P384, SHA384](key: key).isValidSignature(signature, for: message),
            .ES512(key) => ECDSAVerifyingKey[P521, SHA512](key: key).isValidSignature(signature, for: message),
            .EdDSA(key) => key.isValidSignature(signature, for: message)
        };
        if not isValid { throw JWTError.InvalidSignature; }
        return .Ok(());
    }
}
