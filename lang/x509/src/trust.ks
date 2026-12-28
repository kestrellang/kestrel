module x509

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
    /// Certificates trusted for themselves alone.
    private var servers: Set[Certificate]
    private var total: Int64

    /// A store that trusts exactly these authorities.
    public init(certificates certificates: Array[Certificate] = []) {
        self.authorities = [:];
        self.servers = Set[Certificate]();
        self.total = 0;
        for certificate in certificates { self.add(certificate); }
    }

    /// A store that trusts every certificate in PEM text as an authority.
    /// Throws `.NoCertificates` if there are none.
    public init(pemRepresentation text: String) throws TrustStoreError {
        guard let .Ok(certificates) = Certificate.all(in: text) else { throw TrustStoreError.Malformed; }
        if certificates.isEmpty { throw TrustStoreError.NoCertificates; }
        self.authorities = [:];
        self.servers = Set[Certificate]();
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
        if store.count == 0 { throw TrustStoreError.NoCertificates; }
        return .Ok(store);
    }

    /// Trusts `certificate` as an authority: it vouches for any name in any
    /// certificate issued with its key, unless it says it doesn't issue.
    ///
    /// That includes most self-signed certificates, since `openssl req -x509`
    /// makes authorities. To trust one server and nobody else, use
    /// `add(server:)`.
    public mutating func add(certificate: Certificate) {
        var named = self.authorities(certificate.subject) ?? [];
        if named.contains(certificate) { return; }
        named.append(certificate);
        self.authorities(certificate.subject) = named;
        self.total += 1;
    }

    /// Trusts a server's or client's own `certificate`, such as a
    /// self-signed one, and nothing issued with its key. The other checks
    /// still apply: its dates, its purpose, and for a server its host.
    public mutating func add(server certificate: Certificate) {
        if self.servers.insert(certificate) { self.total += 1; }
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
        self.verify(chain, purpose: KeyPurpose.serverAuthentication, host: host, at: time)
    }

    /// Checks a certificate that a TLS client sent: that a trusted authority
    /// vouches for it. `chain` and the result are as for `verifyServer`.
    ///
    /// This says that the names in the certificate are real, not who to let
    /// in. Decide that by the names in the first certificate, such as its
    /// `uris` or `subject`.
    public func verifyClient(chain: Array[Certificate], at time: Instant = Instant.now()) -> Array[Certificate] throws CertificateError {
        self.verify(chain, purpose: KeyPurpose.clientAuthentication, host: null, at: time)
    }

    /// Checks a certificate for any `purpose`. Pass null for `host` if it
    /// isn't for one: the names in the certificate are then real, but it is
    /// up to you which ones to accept.
    public func verify(
        chain: Array[Certificate],
        purpose purpose: KeyPurpose,
        host host: String?,
        at time: Instant = Instant.now()
    ) -> Array[Certificate] throws CertificateError {
        guard let some leaf = chain.first else { throw CertificateError(reason: .NoCertificate, certificate: null); }
        if let some problem = leafProblem(leaf, purpose, time) { throw CertificateError(reason: problem, certificate: .Some(leaf)); }
        let path = try self.path(chain, leaf, purpose, time);
        if let some host = host, not leaf.matches(host: host) {
            throw CertificateError(reason: .WrongHost, certificate: .Some(leaf));
        }
        return .Ok(path);
    }

    private func path(chain: Array[Certificate], leaf: Certificate, purpose: KeyPurpose, time: Instant) -> Array[Certificate] throws CertificateError {
        if self.servers.contains(leaf) or self.trusted(leaf.subject).contains(leaf) { return .Ok([leaf]); }
        var search = PathSearch(store: self, others: chain(1..).toOwned(), purpose: purpose, time: time);
        if let some path = search.completed([leaf]) { return .Ok(path); }
        throw CertificateError(reason: search.failure, certificate: search.culprit);
    }

    /// The trusted certificates about `subject`.
    func trusted(subject: DistinguishedName) -> Array[Certificate] { self.authorities(subject) ?? [] }
}

/// What is wrong with the first certificate of a chain by itself, if
/// anything.
func leafProblem(leaf: Certificate, purpose: KeyPurpose, time: Instant) -> CertificateProblem? {
    if leaf.hasUnknownCriticalExtension { return .UnsupportedExtension; }
    if let some problem = leaf.validity(at: time) { return problem; }
    if not leaf.allows(purpose) { return .WrongPurpose; }
    // A key that can't be used is no use, and may be a weak one.
    if leaf.publicKey.isErr { return .UnsupportedAlgorithm; }
    let isHandshake = purpose == KeyPurpose.serverAuthentication or purpose == KeyPurpose.clientAuthentication;
    if let some usage = leaf.keyUsage, isHandshake and not usage.fitsHandshake { return .WrongPurpose; }
    null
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
    var purpose: KeyPurpose
    var time: Instant
    var signaturesLeft: Int64 = 100
    var nameChecksLeft: Int64 = 250000
    /// The problem met furthest along, and how far that was.
    var failure: CertificateProblem = CertificateProblem.UnknownIssuer
    var culprit: Certificate? = null
    var failureLength: Int64 = 0

    /// `path` continued to a trusted authority, or null.
    mutating func completed(path: Array[Certificate]) -> Array[Certificate]? {
        let last = path(path.count - 1);
        self.note(CertificateError(reason: .UnknownIssuer, certificate: .Some(last)), path.count);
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

    /// Keeps `error` if no other was met this far along.
    private mutating func note(error: CertificateError, length: Int64) {
        if self.failure == .TooComplex or length <= self.failureLength { return; }
        self.failure = error.reason;
        self.culprit = error.certificate;
        self.failureLength = length;
    }

    private mutating func signatureProblem(issuer: Certificate, last: Certificate) -> CertificateError? {
        if self.signaturesLeft == 0 { return self.tooComplex(last); }
        self.signaturesLeft -= 1;
        last.signature(by: issuer).map { CertificateError(reason: it, certificate: .Some(last)) }
    }

    /// Gives up. This error stays, however far others got.
    private mutating func tooComplex(certificate: Certificate) -> CertificateError? {
        self.failureLength = 0;
        .Some(CertificateError(reason: .TooComplex, certificate: .Some(certificate)))
    }

    /// What keeps `issuer` from having issued `path`, apart from the
    /// signature (RFC 5280 §6.1).
    private mutating func problem(issuer: Certificate, path: Array[Certificate]) -> CertificateError? {
        if let some reason = self.issuerProblem(issuer, path) { return .Some(CertificateError(reason: reason, certificate: .Some(issuer))); }
        guard let some names = issuer.nameConstraints else { return null; }
        for i in 0..<path.count {
            // An authority reissuing itself isn't bound by its own rules.
            if i > 0 and path(i).isSelfIssued { continue; }
            if let some problem = self.nameProblem(names, path(i)) { return problem; }
        }
        null
    }

    private func issuerProblem(issuer: Certificate, path: Array[Certificate]) -> CertificateProblem? {
        if path.count >= maximumPathLength { return .ChainTooLong; }
        if issuer.hasUnknownCriticalExtension { return .UnsupportedExtension; }
        if let some problem = issuer.validity(at: self.time) { return problem; }
        guard let some constraints = issuer.basicConstraints else { return .NotAnAuthority; }
        if not constraints.isAuthority { return .NotAnAuthority; }
        if let some usage = issuer.keyUsage, not usage.certificateSigning { return .NotAnAuthority; }
        if not issuer.allows(self.purpose) { return .WrongPurpose; }
        if let some limit = constraints.maximumDepth, authorityCount(path) > limit { return .ChainTooLong; }
        null
    }

    private mutating func nameProblem(constraints: NameConstraints, certificate: Certificate) -> CertificateError? {
        var names = certificate.alternativeNames;
        if not certificate.subject.isEmpty { names.append(.Directory(certificate.subject)); }
        // Where mail addresses were before there were alternative names.
        for (attribute, value) in certificate.subject.attributes {
            if attribute == emailAttribute { names.append(.Email(value)); }
        }
        // The attributes were read above, so they count as well.
        let rules = constraints.permitted.count + constraints.excluded.count;
        self.nameChecksLeft -= names.count * rules + certificate.subject.attributes.count;
        if self.nameChecksLeft < 0 { return self.tooComplex(certificate); }
        for name in names {
            if not constraints.permits(name) { return .Some(CertificateError(reason: .NameNotPermitted, certificate: .Some(certificate))); }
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
        if other.subject == certificate.subject and other.publicKeyInfo == certificate.publicKeyInfo { return true; }
    }
    false
}
