module jwt

/// Why a token was rejected, or could not be made.
///
/// To the outside, answer all of these the same way: which check failed
/// helps an attacker more than a user.
@derive(Equatable)
public enum JWTError {
    /// Not three base64url parts, or a part isn't the JSON it should be.
    case Malformed

    /// The header names another algorithm than the key is for, or none.
    case AlgorithmMismatch

    /// The header marks an extension as critical (`crit`). None are
    /// supported, and a token must be refused then (RFC 7515 §4.1.11).
    case UnsupportedExtension

    /// The key set has no key with the token's `kid`, or none for its
    /// algorithm.
    case UnknownKey

    /// The signature doesn't match.
    case InvalidSignature

    /// The HMAC key is shorter than the hash (RFC 7518 §3.2).
    case KeyTooShort

    /// `exp` is in the past.
    case Expired

    /// `nbf` is in the future.
    case NotYetValid

    /// A claim that validation needs is missing or of the wrong type.
    /// Holds its name.
    case InvalidClaim(String)

    /// `iss` is not the expected issuer.
    case IssuerMismatch

    /// `aud` doesn't include the expected audience, or the token names one
    /// and validation wasn't told which to expect.
    case AudienceMismatch

    /// The `typ` header is not the expected type.
    case TypeMismatch

    /// A JWK or JWK set can't be read.
    case InvalidKey

    /// A short lowercase message, such as `"token expired"`.
    public func description() -> String {
        match self {
            .Malformed => "malformed token",
            .AlgorithmMismatch => "algorithm mismatch",
            .UnsupportedExtension => "unsupported critical extension",
            .UnknownKey => "unknown key",
            .InvalidSignature => "invalid signature",
            .KeyTooShort => "HMAC key too short",
            .Expired => "token expired",
            .NotYetValid => "token not valid yet",
            .InvalidClaim(name) => "missing or invalid claim '\(name)'",
            .IssuerMismatch => "issuer mismatch",
            .AudienceMismatch => "audience mismatch",
            .TypeMismatch => "token type mismatch",
            .InvalidKey => "invalid key"
        }
    }
}

extend JWTError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
