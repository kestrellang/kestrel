# jwks

Checks JSON Web Tokens against the signing keys that an identity provider
publishes, such as Auth0, Okta, Entra ID or Google.

```toml
[dependencies]
jwks = { path = "../../lang/jwks" }
jwt = { path = "../../lang/jwt" }
```

```kestrel
import jwks.(RemoteKeySet)
import jwt.(JWTExpectations)

let keys = try RemoteKeySet(issuer: "https://login.example.com");
let expected = JWTExpectations(issuer: "https://login.example.com", audience: "my-api");

match keys.verify(token, expecting: expected) {
    .Ok(claims) => serve(claims.subject),
    .Err(.InvalidToken(_)) => respond(401),
    .Err(_) => respond(503)
};
```

Make one when the program starts. A request handler can capture it, and copies
share the keys. It is for one thread.

`RemoteKeySet(url:)` takes the address of the keys themselves, and
`verifyAs[Session]` returns your own type instead of `JWTClaims`.

Keys are fetched when the first token arrives, again after ten minutes, and
when a token names a key that isn't known yet, though not more than once in
30 seconds. If the provider can't be reached, the keys it had are used until
they are an hour old. `RemoteKeyPolicy` changes these times. Call `refresh()`
when the program starts to find out about a wrong address early.

Fetching blocks the call that needs it, for up to 10 seconds per network
step. Keys must come over HTTPS, except from `localhost` and `127.0.0.1`.

HTTPS uses OpenSSL 3 through `swoop`. The `jwt` package doesn't need it.

Tests: `tests/run.sh`.
