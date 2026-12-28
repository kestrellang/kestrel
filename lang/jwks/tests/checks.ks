// Checks for the jwks package. A simulated provider and clock cover when
// keys are fetched. The arguments, if given, are the address of the server
// in server.py, a token it signed and the address of a page that redirects.

module jwks.tests.checks

import crypto.curve25519.(Ed25519PrivateKey)
import jwks.(RemoteKeySet, RemoteKeyError, RemoteKeyPolicy)
import jwt.(JWT, JWTClaims, JWTExpectations, JWTKeySet, JWTSigningKey)
import quill.deserialize.(Deserialize, extract)
import quill.error.(DeserializeError)
import quill.value.(Value)

func check(name: String, got: String, want: String) {
    if got == want { println("PASS \(name)"); } else { println("FAIL \(name)\n  got  \(got)\n  want \(want)"); }
}

/// What the provider answers, how often it was asked, and the time.
struct World {
    var body: String
    var isDown: Bool
    var requests: Int64
    var now: Duration
}

let discoveryURL: String = "https://id.example/.well-known/openid-configuration";

func token(key: JWTSigningKey, id: String) -> String {
    var claims = JWTClaims();
    claims.issuer = "https://id.example";
    claims.subject = "ana";
    claims.setLifetime(.hours(1));
    JWT.sign(claims, with: key, keyID: id).expect("sign")
}

func published(key: JWTSigningKey, id: String) -> String {
    var keys = JWTKeySet();
    keys.add(key.verifyingKey, keyID: id);
    keys.json().expect("json")
}

func freshKey() -> JWTSigningKey { .EdDSA(Ed25519PrivateKey.random()) }

func simulated(consuming keys: RemoteKeySet, world: Pointer[World]) -> RemoteKeySet {
    var keys = keys;
    keys.simulate(
        fetch: { url in
            unsafe {
                var now = world.read();
                now.requests += 1;
                world.write(now);
                if now.isDown { return .Err(.Unavailable("down")); }
                .Ok(now.body)
            }
        },
        clock: { unsafe world.read().now }
    );
    keys
}

struct Session { var user: String }
extend Session: Deserialize {
    public static func fromValue(value: Value) -> Session throws DeserializeError {
        return .Ok(Session(user: try extract[String](from: value, "sub")));
    }
}

let expected: JWTExpectations = JWTExpectations(issuer: "https://id.example", audience: null);

func outcome(mutating keys: RemoteKeySet, token: String) -> String {
    match keys.verify(token, expecting: expected) {
        .Ok(claims) => "ok \(claims.subject ?? "-")",
        .Err(.InvalidToken(error)) => "invalid: \(error)",
        .Err(_) => "unavailable"
    }
}

func whenKeysAreFetched() {
    let first = freshKey();
    let second = freshKey();
    var world = World(body: published(first, "1"), isDown: false, requests: 0, now: .seconds(100));
    var keys = simulated(RemoteKeySet(url: "https://id.example/keys").expect("url"), Pointer(to: world));

    check("fetches on the first token", outcome(keys, token(first, "1")), "ok ana");
    check("and only then", "\(outcome(keys, token(first, "1"))) \(world.requests)", "ok ana 1");
    check("another issuer's key", "\(outcome(keys, token(second, "1"))) \(world.requests)", "invalid: invalid signature 1");

    world.body = published(second, "2");
    check("unknown key within the cooldown", "\(outcome(keys, token(second, "2"))) \(world.requests)", "invalid: unknown key 1");
    world.now = .seconds(130);
    check("unknown key after the cooldown", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 2");
    check("withdrawn key", "\(outcome(keys, token(first, "1"))) \(world.requests)", "invalid: unknown key 2");

    world.now = .seconds(729);
    check("not due yet", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 2");
    world.now = .seconds(730);
    check("due", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 3");

    world.isDown = true;
    world.now = .seconds(1330);
    check("provider down, keys still usable", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 4");
    check("doesn't retry at once", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 4");
    check("nor for an unknown key", "\(outcome(keys, token(first, "1"))) \(world.requests)", "invalid: unknown key 4");
    world.now = .seconds(1335);
    check("retries a little later", "\(outcome(keys, token(second, "2"))) \(world.requests)", "ok ana 5");
    world.now = .seconds(4330);
    check("keys too old", outcome(keys, token(second, "2")), "unavailable");
    world.isDown = false;
    world.now = .seconds(4340);
    check("provider back", outcome(keys, token(second, "2")), "ok ana");

    // Junk tokens while the provider is down cause a fetch in 30 seconds,
    // not one each time the retry delay is over.
    world.isDown = true;
    world.requests = 0;
    for second in 4371..<4431 {
        world.now = .seconds(second);
        let _ = outcome(keys, token(first, "1"));
    }
    check("unknown keys during an outage", "\(world.requests)", "2");
    world.isDown = false;

    // Copies and closures share the keys.
    world.now = .seconds(4470);
    let _ = keys.refresh();
    world.requests = 0;
    let handler: any (String) -> Bool = { keys.verify(it, expecting: expected).isOk };
    var copy = keys;
    check("copies share", "\(handler(token(second, "2"))) \(outcome(copy, token(second, "2"))) \(world.requests)", "true ok ana 0");

    world.body = "{\"keys\":[]}";
    world.now = .seconds(5080);
    check("an empty set doesn't replace keys", outcome(keys, token(second, "2")), "ok ana");

    world.isDown = true;
    var cold = simulated(RemoteKeySet(url: "https://id.example/keys").expect("url"), Pointer(to: world));
    world.requests = 0;
    check("no keys at all", "\(outcome(cold, token(second, "2"))) \(world.requests)", "unavailable 1");
    check("no keys, no hammering", "\(outcome(cold, token(second, "2"))) \(world.requests)", "unavailable 1");

    check("own type", match cold.verifyAs[Session]("x", expecting: expected) { .Ok(s) => s.user, .Err(e) => "\(e)" }, "keys unavailable: the last fetch failed a moment ago");
}

func discovery(document: String) -> String {
    var world = World(body: document, isDown: false, requests: 0, now: .seconds(0));
    var keys = simulated(RemoteKeySet(issuer: "https://id.example").expect("url"), Pointer(to: world));
    match keys.refresh() { .Ok(_) => "ok", .Err(error) => "\(error)" }
}

func addresses() {
    for url in ["http://id.example/keys", "ftp://id.example", "id.example", ""] {
        check("refuses '\(url)'", "\(RemoteKeySet(url: url).isOk) \(RemoteKeySet(issuer: url).isOk)", "false false");
    }
    check("allows http on this computer", "\(RemoteKeySet(url: "http://127.0.0.1:80/keys").isOk)", "true");
    check("discovery, another issuer", discovery("{\"issuer\":\"https://evil.example\",\"jwks_uri\":\"https://id.example/k\"}"), "keys unavailable: another issuer at \(discoveryURL)");
    check("discovery, insecure keys", discovery("{\"issuer\":\"https://id.example\",\"jwks_uri\":\"http://id.example/k\"}"), "keys unavailable: not an https URL: http://id.example/k");
    check("discovery, no keys", discovery("{\"issuer\":\"https://id.example\"}"), "keys unavailable: no jwks_uri at \(discoveryURL)");
    check("discovery, not JSON", discovery("<html>"), "keys unavailable: no JSON at \(discoveryURL)");
}

func overTheNetwork(server: String, token: String) {
    let expected = JWTExpectations(issuer: .Some(server), audience: null);
    var keys = RemoteKeySet(issuer: server).expect("url");
    check("through discovery", match keys.verifyAs[Session](token, expecting: expected) { .Ok(s) => s.user, .Err(e) => "\(e)" }, "ana");
    var direct = RemoteKeySet(url: "\(server)/keys").expect("url");
    check("from the keys' own URL", match direct.verify(token, expecting: expected) { .Ok(claims) => claims.subject ?? "-", .Err(e) => "\(e)" }, "ana");
    var missing = RemoteKeySet(url: "\(server)/nothing").expect("url");
    check("missing page", match missing.refresh() { .Ok(_) => "ok", .Err(e) => "\(e)" }, "keys unavailable: status 404 from \(server)/nothing");
    var moved = RemoteKeySet(url: "\(server)/moved").expect("url");
    check("redirects aren't followed", match moved.refresh() { .Ok(_) => "ok", .Err(e) => "\(e)" }, "keys unavailable: status 302 from \(server)/moved");
}

@main
func main() {
    whenKeysAreFetched();
    addresses();
    let args = Process.arguments();
    if args.count > 2 { overTheNetwork(args(1), args(2)); }
}
