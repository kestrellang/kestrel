// Checks for x509: what a certificate says, which chains are accepted and
// why others aren't, host names, and malformed input. The certificates are
// made by generate.py.

module x509.tests.checks

import crypto.der.(DER)
import crypto.digest.(DigestOutput)
import datetime.(Instant)
import x509.(AlternativeName, Certificate, CertificateError, ObjectIdentifier, TrustStore, TrustStoreError, matchesPattern, ServerName)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

func check(name: String, holds: Bool) { check(name, "\(holds)", "true"); }

struct Fixtures {
    var encoded: Dictionary[String, String] = encodedCertificates()

    func der(label: String) -> Array[UInt8] {
        DigestOutput(base64: self.encoded(label).expect(label)).expect("base64").bytes
    }

    func named(label: String) -> Certificate { Certificate(derRepresentation: self.der(label)).expect(label) }

    func chain(labels: Array[String]) -> Array[Certificate] { labels.map { self.named(it) } }
}

/// 2026-06-01.
let now: Instant = Instant(secondsSinceEpoch: 1780272000)

/// The subjects of the path found, or why there is none.
func outcome(result: Array[Certificate] throws CertificateError) -> String {
    match result {
        .Ok(path) => path.map { it.subject.commonName ?? "?" }.joined(by: " < "),
        .Err(error) => error.reason.description()
    }
}

/// Checks `labels` as a server's chain for example.com.
func server(fixtures: Fixtures, trusting roots: Array[String], chain labels: Array[String], gives want: String) {
    let store = TrustStore(certificates: fixtures.chain(roots));
    let got = outcome(store.verifyServer(fixtures.chain(labels), host: "example.com", at: now));
    check(labels.joined(by: ", "), got, want);
}

func contents(fixtures: Fixtures) {
    let certificate = fixtures.named("server");
    check("subject", certificate.subject.description(), "CN=Server,O=Example\\, Inc.");
    check("organization", certificate.subject.organization ?? "", "Example, Inc.");
    check("issuer", certificate.issuer.description(), "CN=Test Middle");
    check("version", "\(certificate.version)", "3");
    check("notBefore", "\(certificate.notBefore)", "2020-01-01T00:00:00Z");
    check("notAfter", "\(certificate.notAfter)", "2040-01-01T00:00:00Z");
    check("dnsNames", certificate.dnsNames.joined(by: " "), "example.com *.wild.example.com");
    check("ipAddresses", certificate.ipAddresses.map { "\(it)" }.joined(by: " "), "192.0.2.1 2001:db8::1");
    check("algorithm", certificate.signatureAlgorithm == .Some(.ECDSASHA256));
    check("no constraints", certificate.basicConstraints == null and not certificate.isAuthority);
    check("no key usage", certificate.keyUsage == null);
    check("purposes", certificate.purposes!.map { "\(it)" }.joined(by: " "), "1.3.6.1.5.5.7.3.1 1.3.6.1.5.5.7.3.2");
    check("purpose by name", certificate.purposes!.contains(.clientAuthentication) and not certificate.purposes!.contains(.codeSigning));
    check("names print", certificate.alternativeNames.map { "\(it)" }.joined(by: " "), "DNS:example.com DNS:*.wild.example.com IP:192.0.2.1 IP:2001:db8::1");
    check("names compare", certificate.alternativeNames.contains(.DNS("Example.com")) and not certificate.alternativeNames.contains(.URI("example.com")));
    check("URIs", fixtures.named("insideURILeaf").uris == ["spiffe://a.example.com/x"]);
    check("mail addresses", fixtures.named("insideMailLeaf").emailAddresses == ["ann@example.com"]);
    let sibling = fixtures.named("expired");
    check("same key", certificate.publicKey.expect("key") == sibling.publicKey.expect("key"));
    check("another key", not (certificate.publicKey.expect("key") == fixtures.named("middle").publicKey.expect("key")));
    check("fingerprints", certificate.publicKeyFingerprint == sibling.publicKeyFingerprint and certificate.fingerprint != sibling.fingerprint);
    check("not self-issued", not certificate.isSelfIssued);
    check("round trip", Certificate(pemRepresentation: certificate.pemRepresentation).expect("pem") == certificate);

    let middle = fixtures.named("middle");
    check("authority", middle.isAuthority and middle.basicConstraints!.maximumDepth == .Some(0));
    check("key usage", middle.keyUsage!.certificateSigning and middle.keyUsage!.digitalSignature and not middle.keyUsage!.keyAgreement);
    check("signed by", certificate.isSigned(by: middle) and not certificate.isSigned(by: fixtures.named("root")));
    check("self-issued", fixtures.named("root").isSelfIssued);

    let bundle = "A comment\n\(middle.pemRepresentation)\nAnother\n\(certificate.pemRepresentation)";
    check("all in PEM", Certificate.all(in: bundle).expect("all") == [middle, certificate]);
    check("none in other text", Certificate.all(in: "nothing").expect("all").isEmpty);
    check("cut-off PEM", Certificate.all(in: "-----BEGIN CERTIFICATE-----\nAAAA").isErr);
}

func ordinary(fixtures: Fixtures) {
    let root = ["root"];
    server(fixtures, trusting: root, chain: ["server", "middle"], gives: "Server < Test Middle < Test Root");
    server(fixtures, trusting: root, chain: ["server", "loopOne", "root", "middle"], gives: "Server < Test Middle < Test Root");
    server(fixtures, trusting: root, chain: ["server"], gives: "certificate from an unknown issuer");
    server(fixtures, trusting: ["p384Root"], chain: ["server", "middle", "root"], gives: "certificate from an unknown issuer");
    server(fixtures, trusting: [], chain: ["server", "middle", "root"], gives: "certificate from an unknown issuer");
    server(fixtures, trusting: root, chain: [], gives: "no certificate");
    server(fixtures, trusting: ["middle"], chain: ["server"], gives: "Server < Test Middle");
    server(fixtures, trusting: ["server"], chain: ["server"], gives: "Server");
    server(fixtures, trusting: root, chain: ["noNames", "middle"], gives: "certificate not valid for this host");
    server(fixtures, trusting: root, chain: ["expired", "middle"], gives: "certificate expired");
    server(fixtures, trusting: root, chain: ["clientOnly", "middle"], gives: "certificate not valid for this purpose");
    server(fixtures, trusting: root, chain: ["anyPurpose", "middle"], gives: "Server < Test Middle < Test Root");
    server(fixtures, trusting: root, chain: ["noPurposes", "middle"], gives: "Server < Test Middle < Test Root");
    server(fixtures, trusting: root, chain: ["unknownCritical", "middle"], gives: "unsupported critical certificate extension");
    server(fixtures, trusting: root, chain: ["unknownIgnored", "middle"], gives: "Server < Test Middle < Test Root");
    server(fixtures, trusting: root, chain: ["forged", "middle"], gives: "invalid certificate signature");

    let store = TrustStore(certificates: fixtures.chain(root));
    let chain = fixtures.chain(["server", "middle"]);
    let client = fixtures.chain(["clientOnly", "middle"]);
    check("client", outcome(store.verifyClient(client, at: now)), "Server < Test Middle < Test Root");
    check("client for code", outcome(store.verify(client, purpose: .codeSigning, host: null, at: now)), "certificate not valid for this purpose");
    let start: Int64 = 1577836800;
    let end: Int64 = 2208988800;
    for (time, want) in [
        (start - 1, "certificate not yet valid"), (start, "Server < Test Middle < Test Root"),
        (end, "Server < Test Middle < Test Root"), (end + 1, "certificate expired")
    ] {
        check("at \(time)", outcome(store.verifyServer(chain, host: "example.com", at: Instant(secondsSinceEpoch: time))), want);
    }
    match store.verifyServer(fixtures.chain(["expiredMiddleLeaf", "expiredMiddle"]), host: "example.com", at: now) {
        .Ok(_) => check("which certificate", false),
        .Err(error) => check("which certificate", "\(error)", "certificate expired: CN=expiredMiddle")
    };
    var again = store;
    again.add(fixtures.named("root"));
    check("added once", "\(again.count)", "1");
}

func text(result: TrustStore throws TrustStoreError) -> String {
    match result { .Ok(store) => "\(store.count)", .Err(error) => "\(error)" }
}

func stores(fixtures: Fixtures) {
    check("store from PEM", text(TrustStore(pemRepresentation: fixtures.named("root").pemRepresentation)), "1");
    check("store from other text", text(TrustStore(pemRepresentation: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----")), "no certificates found");
    check("store from broken PEM", text(TrustStore(pemRepresentation: "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----")), "malformed certificates");

    // A server's certificate that could issue others, as OpenSSL makes them.
    let selfSigned = fixtures.named("selfSigned");
    var pinned = TrustStore();
    pinned.add(server: selfSigned);
    check("trusted server", outcome(pinned.verifyServer([selfSigned], host: "example.com", at: now)), "Self-signed");
    check("trusted server, other host", outcome(pinned.verifyServer([selfSigned], host: "example.org", at: now)), "certificate not valid for this host");
    let issued = fixtures.chain(["issuedBySelfSigned", "selfSigned"]);
    check("trusted server issues nothing", outcome(pinned.verifyServer(issued, host: "example.com", at: now)), "certificate from an unknown issuer");
    pinned.add(selfSigned);
    check("trusted authority does", outcome(pinned.verifyServer(issued, host: "example.com", at: now)), "Server < Self-signed");
}

func issuers(fixtures: Fixtures) {
    for (label, want) in [
        ("expiredMiddle", "certificate expired"),
        ("notAuthority", "certificate issued by a non-authority"),
        ("noConstraints", "certificate issued by a non-authority"),
        ("cannotSign", "certificate issued by a non-authority"),
        ("clientMiddle", "certificate not valid for this purpose"),
        ("criticalMiddle", "unsupported critical certificate extension")
    ] {
        server(fixtures, trusting: ["root"], chain: ["\(label)Leaf", label], gives: want);
    }
    // The same goes for an issuer that is itself trusted.
    server(fixtures, trusting: ["notAuthority"], chain: ["notAuthorityLeaf"], gives: "certificate issued by a non-authority");
    server(fixtures, trusting: ["expiredMiddle"], chain: ["expiredMiddleLeaf"], gives: "certificate expired");

    server(fixtures, trusting: ["root"], chain: ["tooDeep", "belowMiddle", "middle"], gives: "certificate chain too long");
    // An authority's certificate for its own new key doesn't count.
    server(fixtures, trusting: ["root"], chain: ["belowRenewed", "middleRenewed", "middle"], gives: "Server < Test Middle < Test Middle < Test Root");
    server(fixtures, trusting: ["root"], chain: ["sharedLeaf", "sharedOld", "sharedNew"], gives: "Server < Shared < Test Root");
    server(fixtures, trusting: ["root"], chain: ["sharedLeaf", "sharedOld"], gives: "certificate expired");
    server(fixtures, trusting: ["root"], chain: ["loopLeaf", "loopOne", "loopTwo"], gives: "certificate from an unknown issuer");

    // Every copy fits by name and none by key.
    var many = fixtures.chain(["forged"]);
    for _ in 0..<200 { many.append(fixtures.named("middle")); }
    let store = TrustStore(certificates: fixtures.chain(["root"]));
    check("a hundred signatures at most", outcome(store.verifyServer(many, host: "example.com", at: now)), "certificate chain too complex");
}

func constraints(fixtures: Fixtures) {
    let store = TrustStore(certificates: fixtures.chain(["root"]));
    for (label, isPermitted) in [
        ("inside", true), ("outside", false), ("lookalike", false), ("excluded", false), ("wildcardOverExcluded", false),
        ("insideRange", true), ("outsideRange", false), ("insideDirectory", true), ("outsideDirectory", false),
        ("insideMail", true), ("outsideMail", false), ("insideURI", true), ("outsideURI", false), ("otherKind", false),
        ("sameDirectory", false), ("directoryInOtherForm", false), ("directoryInOtherCase", false), ("otherDirectory", true),
        ("anyMail", false), ("anyURI", false), ("mailWithDot", false), ("mappedAddress", false), ("schemeWithHost", false)
    ] {
        let got = outcome(store.verify(fixtures.chain(["\(label)Leaf", label]), purpose: .serverAuthentication, host: null, at: now));
        check("name \(label)", got, if isPermitted { "Server < \(label) < Test Root" } else { "certificate name not permitted by its issuer" });
    }
}

func algorithms(fixtures: Fixtures) {
    for (label, root, name) in [
        ("rsaLeaf", "rsaRoot", "RSA Root"), ("pssLeaf", "rsaRoot", "RSA Root"), ("p384Leaf", "p384Root", "P-384 Root"),
        ("p521Leaf", "p521Root", "P-521 Root"), ("ed25519Leaf", "ed25519Root", "Ed25519 Root"), ("mldsaLeaf", "mldsaRoot", "ML-DSA Root")
    ] {
        server(fixtures, trusting: [root], chain: [label], gives: "Server < \(name)");
    }
    server(fixtures, trusting: ["rsaRoot"], chain: ["oddSaltLeaf"], gives: "unsupported certificate algorithm");
    server(fixtures, trusting: ["weakRoot"], chain: ["weakLeaf"], gives: "unsupported certificate algorithm");
    server(fixtures, trusting: ["root"], chain: ["weakKeyLeaf", "middle"], gives: "unsupported certificate algorithm");
    server(fixtures, trusting: ["root"], chain: ["onlySigns", "middle"], gives: "certificate not valid for this purpose");
}

func hosts(fixtures: Fixtures) {
    let certificate = fixtures.named("server");
    for (host, want) in [
        ("example.com", true), ("EXAMPLE.com", true), ("example.com.", true), ("www.example.com", false),
        ("a.wild.example.com", true), ("A.Wild.Example.com", true), ("wild.example.com", false),
        ("a.b.wild.example.com", false), (".wild.example.com", false), ("*.wild.example.com", false),
        ("192.0.2.1", true), ("192.0.2.2", false), ("2001:db8::1", true), ("2001:DB8:0::1", true), ("2001:db8::2", false),
        ("", false), (".", false), ("example.com..", false), ("ex\u{e4}mple.com", false),
        ("example.com/", false), ("example.com:443", false), (" example.com", false)
    ] {
        check("host '\(host)'", "\(certificate.matches(host: host))", "\(want)");
    }
    check("zero byte", not certificate.matches(host: "example.com\0.evil.org"));
    check("wildcard over a top-level domain", not matchesPattern("example.com", "*.com"));
    check("wildcard inside a label", not matchesPattern("ab.example.com", "a*.example.com"));
    check("wildcard in the middle", not matchesPattern("a.b.example.com", "a.*.example.com"));
    check("bare wildcard", not matchesPattern("example", "*"));
    if let some _ = ServerName.parsing("127.1") { check("numeric host", false); } else { check("numeric host", true); }
}

func malformed(fixtures: Fixtures) {
    let der = fixtures.der("server");
    var longer = der;
    longer.append(0);
    check("extra byte", Certificate(derRepresentation: longer).isErr);
    check("empty", Certificate(derRepresentation: Array[UInt8]()).isErr);
    var accepted = 0;
    for length in 0..<der.count {
        if Certificate(derRepresentation: der(0..<length)).isOk { accepted += 1; }
    }
    check("cut short", "\(accepted)", "0");

    check("rule that isn't a host name", Certificate(derRepresentation: fixtures.der("dottedRule")).isErr);

    // Whatever one byte is changed to, the certificate is malformed or its
    // signature is wrong.
    let store = TrustStore(certificates: fixtures.chain(["root"]));
    let middle = fixtures.named("middle");
    for i in 0..<der.count {
        var changed = der;
        changed(i) = changed(i) ^ (1 << (i % 8));
        guard let .Ok(certificate) = Certificate(derRepresentation: changed) else { continue; }
        if store.verifyServer([certificate, middle], host: "example.com", at: now).isOk { accepted += 1; }
    }
    check("one bit changed", "\(accepted)", "0");
}

func identifier(numbers: Array[Int64]) -> ObjectIdentifier? {
    let bytes = numbers.map { UInt8(truncating: it) };
    ObjectIdentifier(bytes: bytes)
}

func identifiers() {
    for (bytes, want) in [
        ([0x55, 0x1d, 0x11], "2.5.29.17"), ([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d], "1.2.840.113549"), ([0x00], "0.0"), ([0x88, 0x37], "2.999"), ([0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37], "1.3.6.1.4.1.311")
    ] {
        check("identifier from \(want)", ObjectIdentifier(parsing: want) == identifier(bytes));
        check("identifier \(want)", "\(identifier(bytes)!)", want);
    }
    for text in ["", "1", "3.1", "1.40", "1..2", "1.2.", "01.2", "1.-2", "1.2.99999999999999999999", "a.b"] {
        check("identifier from '\(text)'", ObjectIdentifier(parsing: text) == null);
    }
    for bytes in [[], [0x80], [0x55, 0x80, 0x01], [0x2a, 0xff], [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f]] {
        check("identifier of \(bytes.count) bytes", identifier(bytes) == null);
    }
}

@main
func main() {
    let fixtures = Fixtures();
    contents(fixtures);
    ordinary(fixtures);
    stores(fixtures);
    issuers(fixtures);
    constraints(fixtures);
    algorithms(fixtures);
    hosts(fixtures);
    malformed(fixtures);
    identifiers();
}
