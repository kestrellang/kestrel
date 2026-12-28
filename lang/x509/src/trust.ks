module x509

import crypto.error.(CryptoError)
import crypto.pem.(PEMDocument)
import datetime.(Instant)

/// The authorities you trust to vouch for others, and the checks that find
/// out whether one of them vouches for a certificate.
///
/// A certificate is accepted if signatures lead from it to a trusted
/// authority, and if each certificate on the way is in date, may issue the
/// one before it, and may be used for the purpose. Whether an authority has
/// since revoked it isn't checked.
///
/// # Examples
///
/// ```
/// let store = try TrustStore.system();
///
/// // The certificates that a server sent, its own first
/// match store.verifyServer(chain, host: "example.com") {
///     .Ok(path) => println("vouched for by \(path.last!.subject)"),
///     .Err(error) => println("refused: \(error)")
/// }
/// ```
public struct TrustStore {
    /// By subject, since that is what a certificate names its issuer by.
    private var authorities: Dictionary[DistinguishedName, Array[Certificate]]
    private var total: Int64

    /// A store that trusts exactly `certificates`.
    public init(certificates certificates: Array[Certificate] = []) {
        self.authorities = [:];
        self.total = 0;
        for certificate in certificates { self.add(certificate); }
    }

    /// A store that trusts every certificate in PEM text.
    public init(pemRepresentation text: String) throws CryptoError {
        let decoded = Certificate.all(in: text);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(certificates) = decoded else { throw CryptoError.InvalidEncoding; }
        self.authorities = [:];
        self.total = 0;
        for certificate in certificates { self.add(certificate); }
    }

    /// The authorities that the operating system trusts, from the file that
    /// `SSL_CERT_FILE` names or else from where Linux, macOS and the BSDs
    /// keep them. Certificates in it that can't be read are left out.
    ///
    /// This reads and parses a file of about 150 certificates, so keep the
    /// store instead of loading it for each check.
    public static func system() -> TrustStore throws TrustStoreError {
        guard let some path = systemAuthoritiesPath() else { throw TrustStoreError.NotFound; }
        guard let .Ok(text) = File.readText(Path(path)) else { throw TrustStoreError.Unreadable(path); }
        guard let .Ok(documents) = PEMDocument.all(in: text) else { throw TrustStoreError.Unreadable(path); }
        var store = TrustStore();
        for document in documents {
            if let .Ok(certificate) = Certificate(pemDocument: document) { store.add(certificate); }
        }
        if store.count == 0 { throw TrustStoreError.Empty(path); }
        return .Ok(store);
    }

    /// Trusts `certificate` from now on. A server's own certificate works
    /// too, and then stands for that server alone.
    public mutating func add(certificate: Certificate) {
        var named = self.authorities(certificate.subject) ?? [];
        if named.contains(certificate) { return; }
        named.append(certificate);
        self.authorities(certificate.subject) = named;
        self.total += 1;
    }

    /// How many certificates it trusts.
    public var count: Int64 { self.total }

    /// Checks a TLS server's certificate: that a trusted authority vouches
    /// for it, and that it is for `host`, a name or an address.
    ///
    /// `chain` is what the server sent, with its own certificate first. The
    /// rest are only hints on how to reach an authority: they can be in any
    /// order, and extra ones do no harm.
    ///
    /// Returns the certificates that lead to the authority, from the
    /// server's own to the trusted one.
    public func verifyServer(
        chain: Array[Certificate],
        host host: String,
        at time: Instant = Instant.now()
    ) -> Array[Certificate] throws CertificateError {
        let path = try self.verify(chain, purpose: KeyPurpose.serverAuthentication, at: time);
        if not path(0).matches(host: host) { throw CertificateError.WrongHost; }
        return .Ok(path);
    }

    /// Checks a certificate that a TLS client sent, or one for any other
    /// `purpose`: that a trusted authority vouches for it.
    ///
    /// This says that the names in the certificate are real, not which ones
    /// to let in. Decide that from the first certificate returned.
    public func verify(
        chain: Array[Certificate],
        purpose purpose: ObjectIdentifier,
        at time: Instant = Instant.now()
    ) -> Array[Certificate] throws CertificateError {
        guard let some leaf = chain.first else { throw CertificateError.NoCertificate; }
        if leaf.hasUnknownCriticalExtension { throw CertificateError.UnsupportedExtension; }
        if let some problem = leaf.validity(at: time) { throw problem; }
        if not leaf.allows(purpose) { throw CertificateError.WrongPurpose; }
        if self.trusted(leaf.subject).contains(leaf) { return .Ok([leaf]); }

        var search = PathSearch(store: self, others: chain(1..).toOwned(), purpose: purpose, time: time);
        if let some path = search.completed([leaf]) { return .Ok(path); }
        throw search.failure;
    }

    /// The trusted certificates about `subject`.
    func trusted(subject: DistinguishedName) -> Array[Certificate] { self.authorities(subject) ?? [] }
}

/// The first file that exists of those that systems keep authorities in.
func systemAuthoritiesPath() -> String? {
    if let some path = Environment.variable("SSL_CERT_FILE") { return path; }
    for path in [
        "/etc/ssl/certs/ca-certificates.crt", // Debian, Ubuntu, Arch, Gentoo
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", // Fedora, RHEL
        "/etc/ssl/ca-bundle.pem", // openSUSE
        "/etc/ssl/cert.pem" // macOS, Alpine, FreeBSD, OpenBSD
    ] {
        if Path(path).exists() { return path; }
    }
    null
}

/// The longest path tried, the first and last certificates included.
let maximumPathLength: Int64 = 10

/// Looks for a path from a certificate to a trusted authority.
///
/// Several certificates can have the same subject, so this may have to back
/// up and try another. Someone could send a chain that makes for endless
/// combinations, so there is a limit on the slow steps.
struct PathSearch {
    var store: TrustStore
    var others: Array[Certificate]
    var purpose: ObjectIdentifier
    var time: Instant
    var signaturesLeft: Int64 = 100
    var nameChecksLeft: Int64 = 250000
    /// The problem met furthest along, and how far that was.
    var failure: CertificateError = CertificateError.UnknownIssuer
    var failureLength: Int64 = 0

    /// `path` continued to a trusted authority, or null.
    mutating func completed(path: Array[Certificate]) -> Array[Certificate]? {
        let last = path(path.count - 1);
        self.note(.UnknownIssuer, path.count);
        for issuer in self.store.trusted(last.issuer) {
            if self.accepts(issuer, path) { return .Some(extended(path, issuer)); }
        }
        for issuer in self.others {
            if issuer.subject != last.issuer or isInPath(issuer, path) { continue; }
            if not self.accepts(issuer, path) { continue; }
            if let some found = self.completed(extended(path, issuer)) { return .Some(found); }
        }
        null
    }

    /// Whether `issuer` may stand after `path` and signed its last
    /// certificate.
    private mutating func accepts(issuer: Certificate, path: Array[Certificate]) -> Bool {
        if self.failure == .TooComplex { return false; }
        // The signature last: it is slow, and the others are cheap.
        var problem = self.problem(issuer, path);
        if problem == null { problem = self.signatureProblem(issuer, path(path.count - 1)); }
        guard let some found = problem else { return true; }
        self.note(found, path.count + 1);
        false
    }

    private mutating func note(problem: CertificateError, length: Int64) {
        if self.failure == .TooComplex or length <= self.failureLength { return; }
        self.failure = problem;
        self.failureLength = length;
    }

    private mutating func signatureProblem(issuer: Certificate, last: Certificate) -> CertificateError? {
        if self.signaturesLeft == 0 { self.failureLength = 0; return .TooComplex; }
        self.signaturesLeft -= 1;
        last.signature(by: issuer)
    }

    /// What keeps `issuer` from having issued `path`, apart from the
    /// signature (RFC 5280 §6.1).
    private mutating func problem(issuer: Certificate, path: Array[Certificate]) -> CertificateError? {
        if path.count >= maximumPathLength { return .ChainTooLong; }
        if issuer.hasUnknownCriticalExtension { return .UnsupportedExtension; }
        if let some problem = issuer.validity(at: self.time) { return problem; }
        guard let some constraints = issuer.basicConstraints else { return .NotAnAuthority; }
        if not constraints.isAuthority { return .NotAnAuthority; }
        if let some usage = issuer.keyUsage, not usage.certificateSigning { return .NotAnAuthority; }
        if not issuer.allows(self.purpose) { return .WrongPurpose; }
        if let some limit = constraints.maximumDepth, authorityCount(path) > limit { return .ChainTooLong; }
        guard let some names = issuer.nameConstraints else { return null; }
        for i in 0..<path.count {
            // An authority reissuing itself isn't bound by its own rules.
            if i > 0 and path(i).isSelfIssued { continue; }
            if let some problem = self.nameProblem(names, path(i)) { return problem; }
        }
        null
    }

    private mutating func nameProblem(constraints: NameConstraints, certificate: Certificate) -> CertificateError? {
        var names = certificate.alternativeNames;
        if not certificate.subject.isEmpty { names.append(.Directory(certificate.subject)); }
        // Where mail addresses were before there were alternative names.
        for (attribute, value) in certificate.subject.attributes {
            if attribute == emailAttribute { names.append(.Email(value)); }
        }
        self.nameChecksLeft -= names.count * (constraints.permitted.count + constraints.excluded.count);
        if self.nameChecksLeft < 0 { self.failureLength = 0; return .TooComplex; }
        for name in names {
            if not constraints.permits(name) { return .NameNotPermitted; }
        }
        null
    }
}

func extended(path: Array[Certificate], issuer: Certificate) -> Array[Certificate] {
    var out = path;
    out.append(issuer);
    out
}

/// The authorities in `path` that count towards a length limit: not the
/// first certificate, and not one that an authority issued to itself.
func authorityCount(path: Array[Certificate]) -> Int64 {
    var count = 0;
    for i in 1..<path.count {
        if not path(i).isSelfIssued { count += 1; }
    }
    count
}

/// Whether `path` already goes through `certificate`'s name and key, even in
/// another certificate.
func isInPath(certificate: Certificate, path: Array[Certificate]) -> Bool {
    for other in path {
        if other.subject == certificate.subject and other.publicKeyBytes == certificate.publicKeyBytes { return true; }
    }
    false
}
