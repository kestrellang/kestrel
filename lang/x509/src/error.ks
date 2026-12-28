module x509

/// Why a certificate was not accepted, and which one in its chain is the
/// cause.
///
/// When several paths to an authority were tried, this is what stopped the
/// one that got furthest.
@derive(Equatable)
public struct CertificateError {
    /// What is wrong.
    public let reason: CertificateProblem

    /// The certificate it is wrong with, which may be one between the
    /// server's and the authority. Null if there was none to check.
    public let certificate: Certificate?

    /// What is wrong and with which certificate, such as `"certificate
    /// expired: CN=example.com"`.
    public func description() -> String {
        guard let some certificate = self.certificate else { return self.reason.description(); }
        "\(self.reason.description()): \(certificate.subject)"
    }
}

/// What can be wrong with a certificate.
@derive(Equatable)
public enum CertificateProblem {
    /// There was no certificate to check.
    case NoCertificate

    /// A certificate's validity has ended.
    case Expired

    /// A certificate's validity hasn't begun. The clock may be wrong.
    case NotYetValid

    /// No trusted authority leads to the certificate: it was issued by
    /// someone not in the trust store, or the server didn't send the
    /// certificates in between.
    case UnknownIssuer

    /// The signature doesn't match the issuer's key.
    case InvalidSignature

    /// A signature algorithm or key that this package doesn't support or
    /// that is too weak, such as SHA-1 or RSA below 2048 bits.
    case UnsupportedAlgorithm

    /// A certificate that isn't an authority's was used to issue another.
    case NotAnAuthority

    /// An authority issued a longer chain than it may, or the chain is
    /// longer than anything real.
    case ChainTooLong

    /// The certificate, or an authority above it, may not be used for this
    /// purpose.
    case WrongPurpose

    /// The certificate is for other hosts.
    case WrongHost

    /// An authority issued a certificate for a name it isn't allowed to.
    case NameNotPermitted

    /// A certificate has a rule marked as critical that this package
    /// doesn't know.
    case UnsupportedExtension

    /// Checking took too many steps. Only chains made for that need so many.
    case TooComplex

    /// A short message, such as `"certificate expired"`.
    public func description() -> String {
        match self {
            .NoCertificate => "no certificate",
            .Expired => "certificate expired",
            .NotYetValid => "certificate not yet valid",
            .UnknownIssuer => "certificate from an unknown issuer",
            .InvalidSignature => "invalid certificate signature",
            .UnsupportedAlgorithm => "unsupported certificate algorithm",
            .NotAnAuthority => "certificate issued by a non-authority",
            .ChainTooLong => "certificate chain too long",
            .WrongPurpose => "certificate not valid for this purpose",
            .WrongHost => "certificate not valid for this host",
            .NameNotPermitted => "certificate name not permitted by its issuer",
            .UnsupportedExtension => "unsupported critical certificate extension",
            .TooComplex => "certificate chain too complex"
        }
    }
}

extend CertificateError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// Why a trust store couldn't be loaded.
@derive(Equatable)
public enum TrustStoreError {
    /// None of the usual files exist. Name one in `SSL_CERT_FILE`, or load
    /// your own authorities.
    case NotFound

    /// The file at this path couldn't be read.
    case Unreadable(String)

    /// The PEM text or a certificate in it is malformed.
    case Malformed

    /// There are no certificates in the text: it may be another file, such
    /// as a private key.
    case NoCertificates

    /// A short message, such as `"no certificates found"`.
    public func description() -> String {
        match self {
            .NotFound => "no file of trusted authorities found",
            .Unreadable(path) => "can't read trusted authorities from \(path)",
            .Malformed => "malformed certificates",
            .NoCertificates => "no certificates found"
        }
    }
}

extend TrustStoreError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
