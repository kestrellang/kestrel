# x509

Reads X.509 certificates and checks them: that an authority you trust issued
them, that they are in date, and that they are for the server or the use at
hand (RFC 5280, RFC 6125).

```toml
[dependencies]
x509 = { path = "../../lang/x509" }
```

```kestrel
import x509.(Certificate, TrustStore)

let certificate = try Certificate(pemRepresentation: text);
println("\(certificate.subject), until \(certificate.notAfter)");

// The authorities that the operating system trusts
let store = try TrustStore.system();
// What a server sent, its own certificate first
let chain = try Certificate.all(in: File.readText("chain.pem").expect("read"));

match store.verifyServer(chain, host: "example.com") {
    .Ok(path) => println("vouched for by \(path.last!.subject)"),
    .Err(error) => println("refused: \(error)")
};
```

Reading a certificate only checks its form. Anyone can make one with any
names in it, so don't act on what it says before a `TrustStore` has accepted
it.

## Checking

- `verifyServer(chain, host:)` is for a TLS server's certificate. `host` is
  required, and is a name or an address.
- `verify(chain, purpose:)` is for any other use, such as
  `KeyPurpose.clientAuthentication`. It says that the names in the
  certificate are real. Who to let in is up to you.
- `at:` checks for another time than now.
- `TrustStore(certificates:)` or `TrustStore(pemRepresentation:)` trusts your
  own authorities. A server's own certificate can be trusted directly too.

Each certificate on the way to the authority has to be in date, be allowed to
issue others, issue no longer a chain than it may, be allowed for the purpose,
and issue only names it is allowed to. If one path fails, others are tried.

Signatures can be RSA (PKCS #1 and PSS), ECDSA on P-256, P-384 and P-521,
Ed25519 or ML-DSA. SHA-1, MD5 and RSA below 2048 bits are refused.

## What it doesn't do

- **Revocation.** A certificate that its authority has withdrawn is accepted
  until it expires. There is no CRL or OCSP support.
- **The common name.** A certificate is for the hosts in its alternative
  names. A host name in the subject counts for nothing, as in browsers.
- **Policies.** A certificate with critical policy rules, which some
  governments' authorities use, is refused.
- **Loose name matching.** An issuer's name has to be the same bytes as the
  subject of the certificate above it, as in browsers and Go.
- **Creating certificates** and signing requests.
- **Certificate Transparency.** The proofs are in `extensions`, unread.

The system's authorities come from the file named in `SSL_CERT_FILE`, or from
where Linux, macOS and the BSDs keep them. On macOS that file doesn't have what
was added in Keychain Access. Windows has no such file.

Tests: `tests/run.sh`.
