# otp

One-time passwords for two-factor login: TOTP (RFC 6238), which
authenticator apps show, and HOTP (RFC 4226).

```toml
[dependencies]
otp = { path = "../../lang/otp" }
```

```kestrel
import otp.(TOTP)

// Enrolling: store the secret and show the link as a QR code
let secret = TOTP.randomSecret();
let totp = TOTP(secret: secret).expect("defaults are valid");
let link = totp.provisioningURI(issuer: "Example", account: "ana@example.com");

// Logging in
guard let some step = totp.verify(code, after: user.lastStep) else { return false; }
user.lastStep = step;
```

`verify` returns the number of the period the code belonged to. Pass it as
`after` next time, or a code that someone saw works for them as well for the
rest of the minute. Limit the number of attempts: a six-digit code falls
quickly to someone who may keep guessing.

For users who can't scan the code, `Base32.encode(secret.bytes, padded: false)`
from the `encoding` package is the secret in the form that apps let them type.

Tests: build `tests/checks.ks` with the sources of `otp`, `encoding` and
`crypto`.
