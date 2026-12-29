module jwt

import quill.deserialize.(Deserialize)
import quill.error.(DeserializeError)
import quill.object.(Object)
import quill.serialize.(Serialize)
import quill.value.(Value)

/// What a token says: a JSON object, with properties for the registered
/// claims (RFC 7519 §4.1).
///
/// Times are in seconds since 1970 (UTC). A registered claim of the wrong
/// type reads as null.
///
/// # Examples
///
/// ```
/// var claims = JWTClaims();
/// claims.issuer = "https://example.com";
/// claims.subject = user.id;
/// claims.setLifetime(.hours(1));
/// claims("role") = .Some(.Str("admin"));
/// ```
public struct JWTClaims {
    private var members: Object;

    /// No claims.
    public init() { self.members = Object(); }

    /// The claims in a JSON object.
    public init(object object: Object) { self.members = object; }

    /// Every claim, in order.
    public var object: Object { self.members }

    /// The claims in a value of your own type, to sign along with the
    /// registered ones you set afterwards. Throws `.InvalidClaim` if it
    /// doesn't serialize to an object.
    ///
    /// # Examples
    ///
    /// ```
    /// var claims = try JWTClaims(from: Session(user: "ana", role: "admin"));
    /// claims.setLifetime(.hours(1));
    /// ```
    public init[T](from value: T) throws JWTError where T: Serialize {
        guard let .Ok(encoded) = value.toValue() else { throw JWTError.InvalidClaim("not serializable"); }
        guard let some object = encoded.asObject() else { throw JWTError.InvalidClaim("not an object"); }
        self.members = object;
    }

    /// The claims as a value of your own type. Throws `.InvalidClaim` with
    /// the name of the claim that is missing or doesn't fit.
    ///
    /// # Examples
    ///
    /// ```
    /// let session = try claims.decode[Session]();
    /// ```
    public func decode[T]() -> T throws JWTError where T: Deserialize {
        match T.fromValue(self.value) {
            .Ok(value) => .Ok(value),
            .Err(error) => throw JWTError.InvalidClaim(claimName(error))
        }
    }

    /// The claims as a JSON value.
    public var value: Value { .Obj(self.members) }

    /// Any claim, or null if it is absent. Assigning null removes it.
    public subscript(name: String) -> Value? {
        get { self.members(name) }
        set {
            if let some value = newValue { let _ = self.members.insert(name, value); }
            else { let _ = self.members.remove(name); }
        }
    }

    /// `iss`: who made the token.
    public var issuer: String? {
        get { self.text("iss") }
        set { self.setText("iss", newValue); }
    }

    /// `sub`: who the token is about.
    public var subject: String? {
        get { self.text("sub") }
        set { self.setText("sub", newValue); }
    }

    /// `jti`: the token's own ID.
    public var id: String? {
        get { self.text("jti") }
        set { self.setText("jti", newValue); }
    }

    /// `aud`: who the token is for. Empty if absent. A single audience is
    /// written as a string, several as an array.
    public var audience: Array[String] {
        get { audienceNames(self.members("aud")) ?? [] }
        set {
            if newValue.count == 0 { self("aud") = null; return; }
            if newValue.count == 1 { self("aud") = .Some(.Str(newValue(0))); return; }
            var names: [Value] = [];
            for name in newValue { names.append(.Str(name)); }
            self("aud") = .Some(.Arr(names));
        }
    }

    /// `exp`: when the token stops being valid.
    public var expiration: Int64? {
        get { self.time("exp") }
        set { self.setTime("exp", newValue); }
    }

    /// `nbf`: when the token starts being valid.
    public var notBefore: Int64? {
        get { self.time("nbf") }
        set { self.setTime("nbf", newValue); }
    }

    /// `iat`: when the token was made.
    public var issuedAt: Int64? {
        get { self.time("iat") }
        set { self.setTime("iat", newValue); }
    }

    /// Sets `iat` to now and `exp` to `lifetime` from now.
    public mutating func setLifetime(lifetime: Duration) {
        let now = currentUnixTime();
        self.issuedAt = .Some(now);
        self.expiration = .Some(now.addSaturating(lifetime.totalSeconds));
    }

    func text(name: String) -> String? {
        guard let some value = self.members(name) else { return null; }
        value.asString()
    }

    mutating func setText(name: String, value: String?) {
        guard let some text = value else { self(name) = null; return; }
        self(name) = .Some(.Str(text));
    }

    func time(name: String) -> Int64? {
        guard let some value = self.members(name) else { return null; }
        numericDate(value)
    }

    mutating func setTime(name: String, value: Int64?) {
        guard let some seconds = value else { self(name) = null; return; }
        self(name) = .Some(.Int(seconds));
    }
}

/// Which claim an error is about, as a dotted path.
func claimName(error: DeserializeError) -> String {
    var path = error.path;
    if let .MissingKey(key) = error.kind { path.append(key); }
    if path.isEmpty { error.description() } else { path.joined(by: ".") }
}

/// A NumericDate (RFC 7519 §2), rounded down to a second. Null for
/// anything but a number in range.
func numericDate(value: Value) -> Int64? {
    if let .Int(seconds) = value { return .Some(seconds); }
    if let .Float(seconds) = value {
        // Also false for NaN. 2⁵³ seconds are 285 million years.
        if not (seconds > -9007199254740992.0 and seconds < 9007199254740992.0) { return null; }
        return .Some(Int64(truncating: seconds.floor()));
    }
    null
}

/// The names in an `aud` claim, which is a string or an array of strings.
/// Null if it is absent or anything else.
func audienceNames(claim: Value?) -> Array[String]? {
    guard let some value = claim else { return null; }
    if let some name = value.asString() { return .Some([name]); }
    guard let some items = value.asArray() else { return null; }
    var names: [String] = [];
    for item in items {
        guard let some name = item.asString() else { return null; }
        names.append(name);
    }
    .Some(names)
}

/// What a token must say to be accepted.
///
/// `issuer` and `audience` have no defaults, because leaving one out by
/// mistake would accept tokens made by or for someone else. Pass null if
/// your tokens don't have one.
///
/// # Examples
///
/// ```
/// let expected = JWTExpectations(issuer: "https://login.example.com", audience: "my-api");
/// ```
public struct JWTExpectations {
    /// The required `iss`, or null for any.
    public var issuer: String?

    /// The name that `aud` must include. If this is null, a token that has
    /// an audience is refused, because it was meant for someone (RFC 7519
    /// §4.1.3).
    public var audience: String?

    /// The required `typ` header, such as `"at+jwt"`, or null for any. Set
    /// it when one issuer makes several kinds of token, so that one can't
    /// be used as another (RFC 8725 §3.11).
    public var tokenType: String?

    /// How far apart the clocks of the two sides may be.
    public var leeway: Duration

    /// Whether to refuse tokens without `exp`, which never expire.
    public var requiresExpiration: Bool

    public init(
        issuer issuer: String?,
        audience audience: String?,
        tokenType tokenType: String? = null,
        leeway leeway: Duration = .seconds(60),
        requiresExpiration requiresExpiration: Bool = true
    ) {
        self.issuer = issuer;
        self.audience = audience;
        self.tokenType = tokenType;
        self.leeway = leeway;
        self.requiresExpiration = requiresExpiration;
    }

    /// Checks a token whose signature has been verified, as of `now`.
    func check(claims: JWTClaims, header: JWTHeader, now: Int64) -> () throws JWTError {
        if let some wanted = self.tokenType {
            if not isSameType(header.tokenType ?? "", wanted) { throw JWTError.TypeMismatch; }
        }

        let leeway = self.leeway.totalSeconds;
        if let some value = claims("exp") {
            guard let some expiration = numericDate(value) else { throw JWTError.InvalidClaim("exp"); }
            if now.subtractSaturating(leeway) >= expiration { throw JWTError.Expired; }
        } else if self.requiresExpiration {
            throw JWTError.InvalidClaim("exp");
        }
        if let some value = claims("nbf") {
            guard let some start = numericDate(value) else { throw JWTError.InvalidClaim("nbf"); }
            if now.addSaturating(leeway) < start { throw JWTError.NotYetValid; }
        }

        if let some wanted = self.issuer {
            guard let some issuer = claims.issuer else { throw JWTError.IssuerMismatch; }
            if issuer != wanted { throw JWTError.IssuerMismatch; }
        }

        if let some value = claims("aud") {
            guard let some names = audienceNames(.Some(value)) else { throw JWTError.InvalidClaim("aud"); }
            guard let some wanted = self.audience else { throw JWTError.AudienceMismatch; }
            for name in names {
                if name == wanted { return .Ok(()); }
            }
            throw JWTError.AudienceMismatch;
        }
        if self.audience.isSome { throw JWTError.AudienceMismatch; }
        return .Ok(());
    }
}

/// Whether two `typ` values are the same media type: case-insensitive, and
/// `application/` may be left out (RFC 7515 §4.1.9).
func isSameType(a: String, b: String) -> Bool { mediaType(a) == mediaType(b) }

func mediaType(name: String) -> String {
    let lower = name.lowercased();
    if lower.contains("/") { lower } else { "application/\(lower)" }
}
