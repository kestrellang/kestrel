module jwks

// (src/main.ks holds only the package docs: flock treats it as a program
// and leaves it out when another package depends on this one.)

import jwt.(JWT, JWTClaims, JWTError, JWTExpectations, JWTKeySet)
import quill.deserialize.(Deserialize)
import quill.json.(Json)
import std.memory.(RcBox)
import swoop.swoop.(Swoop)
import swoop.url.(parseClientUrl)

/// How long keys are used and how often they are fetched.
public struct RemoteKeyPolicy {
    /// The age at which keys are fetched again.
    public var refreshAfter: Duration

    /// The age up to which keys are still used if fetching new ones fails,
    /// so that a short outage at the provider doesn't lock everyone out. A
    /// key the provider withdraws is trusted at most this long.
    public var maximumAge: Duration

    /// The shortest time between two fetches caused by a token that names
    /// an unknown key. Anyone can send such tokens.
    public var cooldown: Duration

    /// The shortest time between two fetches after one failed.
    public var retryAfter: Duration

    public init(
        refreshAfter refreshAfter: Duration = .minutes(10),
        maximumAge maximumAge: Duration = .hours(1),
        cooldown cooldown: Duration = .seconds(30),
        retryAfter retryAfter: Duration = .seconds(5)
    ) {
        self.refreshAfter = refreshAfter;
        self.maximumAge = maximumAge;
        self.cooldown = cooldown;
        self.retryAfter = retryAfter;
    }
}

/// The signing keys at a URL.
///
/// The first verification fetches them. They are fetched again when they
/// are ten minutes old, and when a token names a key that isn't among them,
/// because providers change keys without notice. `RemoteKeyPolicy` has the
/// details. Fetching happens inside the call that needs it, which waits.
///
/// Make one when the program starts and use it everywhere. Copies share
/// the keys, so it can be captured by a request handler. It is for one
/// thread: another thread needs its own.
///
/// # Examples
///
/// ```
/// let keys = try RemoteKeySet(issuer: "https://login.example.com");
/// let expected = JWTExpectations(issuer: "https://login.example.com", audience: "my-api");
///
/// match keys.verify(token, expecting: expected) {
///     .Ok(claims) => serve(claims.subject),
///     .Err(.InvalidToken(_)) => respond(401),
///     .Err(_) => respond(503)
/// };
/// ```
public struct RemoteKeySet: Cloneable {
    /// One cache for all copies.
    private var cache: RcBox[KeyCache];

    /// The keys at `url`, the provider's `jwks_uri`. Nothing is fetched
    /// yet. Throws `.InvalidURL` unless it is an `https` URL. `http` is
    /// only accepted for this computer.
    public init(url url: String, policy policy: RemoteKeyPolicy = RemoteKeyPolicy()) throws RemoteKeyError {
        if not isTrustworthy(url) { throw RemoteKeyError.InvalidURL(url); }
        self.cache = RcBox(KeyCache(keysURL: .Some(url), issuer: null, policy: policy));
    }

    /// The keys of an OpenID Connect or OAuth provider, found through its
    /// discovery document at `<issuer>/.well-known/openid-configuration`.
    /// Nothing is fetched yet. Throws like `init(url:)`.
    ///
    /// This doesn't check the `iss` claim of tokens: name the issuer in the
    /// expectations as well.
    public init(issuer issuer: String, policy policy: RemoteKeyPolicy = RemoteKeyPolicy()) throws RemoteKeyError {
        if not isTrustworthy(issuer) { throw RemoteKeyError.InvalidURL(issuer); }
        self.cache = RcBox(KeyCache(keysURL: null, issuer: .Some(issuer), policy: policy));
    }

    init(cache cache: RcBox[KeyCache]) { self.cache = cache; }

    /// Another handle on the same keys.
    public func clone() -> RemoteKeySet { RemoteKeySet(cache: self.cache.clone()) }

    /// Replaces the network and the clock, for tests.
    func simulate(fetch fetch: any (String) -> String throws RemoteKeyError, clock clock: any () -> Duration) {
        var cache = self.cache.clone();
        cache.value.fetch = fetch;
        cache.value.clock = clock;
    }

    /// Checks `token` like `JWT.verify` and returns its claims.
    public func verify(token: String, expecting expected: JWTExpectations) -> JWTClaims throws RemoteKeyError {
        var cache = self.cache.clone();
        cache.value.verify(token, expected)
    }

    /// Like `verify`, returning the claims as a value of your own type.
    ///
    /// # Examples
    ///
    /// ```
    /// let session = try keys.verifyAs[Session](token, expecting: expected);
    /// ```
    public func verifyAs[T](token: String, expecting expected: JWTExpectations) -> T throws RemoteKeyError where T: Deserialize {
        let claims = try self.verify(token, expecting: expected);
        match claims.decode[T]() {
            .Ok(value) => .Ok(value),
            .Err(error) => throw RemoteKeyError.InvalidToken(error)
        }
    }

    /// Fetches the keys now, whatever their age. Not needed for `verify`,
    /// but it finds a wrong URL when the program starts, and spares the
    /// first user the wait.
    public func refresh() -> () throws RemoteKeyError {
        var cache = self.cache.clone();
        cache.value.refresh()
    }
}

/// The keys of a `RemoteKeySet` and when to fetch them.
struct KeyCache {
    /// Where the keys are, or null until the issuer has said.
    private var keysURL: String?;
    private var issuer: String?;
    private var policy: RemoteKeyPolicy;

    private var keys: JWTKeySet?;
    /// When `keys` arrived, on `clock`.
    private var fetchedAt: Duration;
    /// When the last fetch failed, or null if it succeeded.
    private var failedAt: Duration?;

    /// When a fetch was last tried, or null.
    private var triedAt: Duration?;

    /// Returns the body at a URL.
    var fetch: any (String) -> String throws RemoteKeyError;
    /// The time since some fixed moment.
    var clock: any () -> Duration;

    init(keysURL keysURL: String?, issuer issuer: String?, policy policy: RemoteKeyPolicy) {
        let watch = Stopwatch.start();
        self.keysURL = keysURL;
        self.issuer = issuer;
        self.policy = policy;
        self.keys = null;
        self.fetchedAt = .seconds(0);
        self.failedAt = null;
        self.triedAt = null;
        self.fetch = { fetchText(it) };
        self.clock = { watch.elapsed };
    }

    mutating func verify(token: String, expected: JWTExpectations) -> JWTClaims throws RemoteKeyError {
        let result = JWT.verify(token, withAnyOf: try self.current(), expecting: expected);
        if let .Err(.UnknownKey) = result {
            if self.mayFetchForUnknownKey() and self.refreshed() {
                return checked(JWT.verify(token, withAnyOf: try self.current(), expecting: expected));
            }
        }
        checked(result)
    }

    mutating func refresh() -> () throws RemoteKeyError {
        self.triedAt = .Some(self.clock());
        match self.fetchKeys() {
            .Ok(keys) => {
                self.keys = .Some(keys);
                self.fetchedAt = self.clock();
                self.failedAt = null;
                return .Ok(());
            },
            .Err(error) => {
                self.failedAt = .Some(self.clock());
                throw error;
            }
        }
    }

    /// The keys to check a token with, fetched if there are none or they
    /// are due.
    private mutating func current() -> JWTKeySet throws RemoteKeyError {
        guard let some keys = self.keys else {
            if self.isWaitingToRetry() { throw RemoteKeyError.Unavailable("the last fetch failed a moment ago"); }
            try self.refresh();
            return .Ok(self.keys.expect("refreshing sets the keys"));
        }
        let age = self.clock() - self.fetchedAt;
        if age < self.policy.refreshAfter { return .Ok(keys); }
        if not self.isWaitingToRetry() {
            if self.refreshed() { return .Ok(self.keys.expect("refreshing sets the keys")); }
        }
        if age < self.policy.maximumAge { return .Ok(keys); }
        throw RemoteKeyError.Unavailable("the keys are too old and fetching new ones failed");
    }

    private mutating func refreshed() -> Bool { self.refresh().isOk }

    private func isWaitingToRetry() -> Bool {
        guard let some time = self.failedAt else { return false; }
        self.clock() - time < self.policy.retryAfter
    }

    private func mayFetchForUnknownKey() -> Bool {
        guard let some time = self.triedAt else { return true; }
        not self.isWaitingToRetry() and self.clock() - time >= self.policy.cooldown
    }

    private mutating func fetchKeys() -> JWTKeySet throws RemoteKeyError {
        let url = try self.locateKeys();
        guard let .Ok(keys) = JWTKeySet(json: try self.fetch(url)) else {
            throw RemoteKeyError.Unavailable("no key set at \(url)");
        }
        // Accepting this would drop good keys for a page that has none.
        if keys.count == 0 { throw RemoteKeyError.Unavailable("no usable keys at \(url)"); }
        return .Ok(keys);
    }

    /// The URL of the keys, asking the issuer the first time.
    private mutating func locateKeys() -> String throws RemoteKeyError {
        if let some url = self.keysURL { return .Ok(url); }
        guard let some issuer = self.issuer else { throw RemoteKeyError.Unavailable("no URL"); }
        let base = issuer.trimmedEnd(where: { it == '/' }).toOwned();
        let url = "\(base)/.well-known/openid-configuration";
        guard let .Ok(document) = Json.decode(try self.fetch(url)) else {
            throw RemoteKeyError.Unavailable("no JSON at \(url)");
        }
        // Or one issuer could pass off another's keys as its own (OpenID
        // Connect Discovery §4.3).
        guard let some named = document.value(for: "issuer") else { throw RemoteKeyError.Unavailable("no issuer at \(url)"); }
        if named.asString() != .Some(issuer) { throw RemoteKeyError.Unavailable("another issuer at \(url)"); }
        guard let some member = document.value(for: "jwks_uri") else { throw RemoteKeyError.Unavailable("no jwks_uri at \(url)"); }
        guard let some keysURL = member.asString() else { throw RemoteKeyError.Unavailable("no jwks_uri at \(url)"); }
        if not isTrustworthy(keysURL) { throw RemoteKeyError.Unavailable("not an https URL: \(keysURL)"); }
        self.keysURL = .Some(keysURL);
        return .Ok(keysURL);
    }
}

func checked(result: JWTClaims throws JWTError) -> JWTClaims throws RemoteKeyError {
    match result {
        .Ok(claims) => .Ok(claims),
        .Err(error) => throw RemoteKeyError.InvalidToken(error)
    }
}

/// Whether nobody on the way can replace what `url` returns.
func isTrustworthy(url: String) -> Bool {
    guard let .Ok(parsed) = parseClientUrl(url) else { return false; }
    if parsed.scheme == "https" { return true; }
    parsed.host == "localhost" or parsed.host == "127.0.0.1"
}

func fetchText(url: String) -> String throws RemoteKeyError {
    match Swoop().header("Accept", "application/json").timeout(.seconds(10)).fetch(url) {
        .Ok(response) => {
            if response.status.code != 200 { throw RemoteKeyError.Unavailable("status \(response.status.code) from \(url)"); }
            return .Ok(response.body);
        },
        .Err(error) => throw RemoteKeyError.Unavailable("\(error)")
    }
}
