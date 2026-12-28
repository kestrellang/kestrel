# jwt

Signed JSON Web Tokens (RFC 7519): make them, check them, and read the keys
that identity providers publish.

```toml
[dependencies]
jwt = { path = "../../lang/jwt" }
crypto = { path = "../../lang/crypto" }
```

## Making a token

```kestrel
import crypto.curve25519.(Ed25519PrivateKey)
import jwt.(JWT, JWTClaims, JWTSigningKey)

let key = JWTSigningKey.EdDSA(try Ed25519PrivateKey(pemRepresentation: pem));

var claims = JWTClaims();
claims.issuer = "https://example.com";
claims.audience = ["my-api"];
claims.subject = user.id;
claims.setLifetime(.hours(1));
claims("role") = .Some(.Str("admin"));

let token = try JWT.sign(claims, with: key, keyID: "2026-12");
```

Anyone can read the claims. A token is signed, not encrypted.

## Checking one

```kestrel
import jwt.(JWT, JWTExpectations, JWTKeySet)

let keys = try JWTKeySet(json: jwksResponse);
let expected = JWTExpectations(issuer: "https://login.example.com", audience: "my-api");
let claims = try JWT.verify(token, withAnyOf: keys, expecting: expected);
```

With a single key: `JWT.verify(token, with: .RS256(publicKey), expecting: expected)`.

`issuer` and `audience` must be given, if only as null, so that neither is
forgotten. If one issuer makes several kinds of token, tell them apart by
type: sign with `tokenType: "at+jwt"` and expect the same.

`JWT.verifyAs[Session](token, …)` returns the claims as a type of your own that
conforms to quill's `Deserialize`, and `JWTClaims(from: session)` starts a token
from one that conforms to `Serialize`.

To get the keys from the provider's URL, use [`jwks`](../jwks). It fetches them,
keeps them and notices when they change. If you do that yourself: when a
verification throws `.UnknownKey`, the issuer may have a new key, so fetch the
set again, though not more than once every few minutes.

What is refused, besides a wrong signature:

- An algorithm other than the key's. The key carries the algorithm, so a
  token can't choose `none` or turn an RSA public key into an HMAC secret.
- A token without `exp`, unless `requiresExpiration: false`.
- A token with an audience when `expected` names none: it was meant for
  someone, and you haven't said that it is you.
- Any `crit` header, since no extensions are supported.
- HMAC keys shorter than the hash.

`exp` and `nbf` allow for 60 seconds of clock difference (`leeway`).

## Algorithms

`HS256/384/512`, `RS256/384/512`, `PS256/384/512`, `ES256/384/512` and
`EdDSA` (Ed25519). Encrypted tokens (JWE) are not supported.

## Tests

Build `tests/checks.ks` with the sources of `jwt`, `quill`, `quill-json` and
`crypto`.
