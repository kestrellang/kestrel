module jwt

import crypto.curve25519.(Ed25519PublicKey)
import crypto.ec.(P256, P384, P521, NISTCurve, ECPublicKey)
import crypto.key.(SymmetricKey)
import crypto.rsa.(RSAPublicKey)
import quill.json.(Json)
import quill.object.(Object)
import quill.value.(Value)

/// Verifying keys, told apart by key ID: what an identity provider
/// publishes at its `jwks_uri` (RFC 7517 §5).
///
/// Having several is how keys are rotated: publish the new one, sign with
/// it, and drop the old one when its last token has expired.
///
/// # Examples
///
/// ```
/// let keys = try JWTKeySet(json: responseBody);
/// let claims = try JWT.verify(token, withAnyOf: keys, expecting: expected);
///
/// // Publishing your own
/// var keys = JWTKeySet();
/// keys.add(signingKey.verifyingKey, keyID: "2026-12");
/// respond(try keys.json());
/// ```
public struct JWTKeySet {
    private var entries: Array[(String?, JWTVerifyingKey)];

    /// An empty set.
    public init() {
        self.entries = [];
    }

    /// Reads a JWK set. Throws `.InvalidKey` if it isn't one.
    ///
    /// Keys that can't verify a token are skipped, as the RFC asks:
    /// encryption keys, unknown types and algorithms, and damaged ones. So
    /// are symmetric keys, which have no business in a published set.
    ///
    /// A key's `alg` says which algorithm it is for. Many providers leave
    /// it out. An RSA key is then taken to be for RS256; the type and curve
    /// of the others leave no choice.
    public init(json text: String) throws JWTError {
        guard let .Ok(document) = Json.decode(text) else { throw JWTError.InvalidKey; }
        guard let some member = document.value(for: "keys") else { throw JWTError.InvalidKey; }
        guard let some items = member.asArray() else { throw JWTError.InvalidKey; }
        var entries: [(String?, JWTVerifyingKey)] = [];
        for item in items {
            guard let some key = JWK.decode(item) else { continue; }
            entries.append((JWK.text(item, "kid"), key));
        }
        self.entries = entries;
    }

    /// The number of keys.
    public var count: Int64 { self.entries.count }

    /// Adds a key. Give each an ID of its own and sign with the same ID.
    public mutating func add(key: JWTVerifyingKey, keyID keyID: String?) {
        self.entries.append((keyID, key));
    }

    /// Removes the keys with this ID, so that their tokens are refused.
    /// Returns whether there were any.
    public mutating func remove(keyID keyID: String) -> Bool {
        let before = self.entries.count;
        self.entries = self.entries.filter(where: { entry in entry.0 != .Some(keyID) });
        self.entries.count < before
    }

    /// The set as JSON, to publish. Throws `.InvalidKey` if it holds an
    /// HMAC key: publishing that would let anyone sign.
    public func json() -> String throws JWTError {
        var items: [Value] = [];
        for (id, key) in self.entries { items.append(try JWK.encode(key, id)); }
        var document = Object();
        let _ = document.insert("keys", .Arr(items));
        guard let .Ok(text) = Json.encode(.Obj(document)) else { throw JWTError.InvalidKey; }
        return .Ok(text);
    }

    /// The keys a token with this header can be checked with: those for its
    /// algorithm whose ID is the token's `kid`, or whatever the ID if
    /// either side has none.
    func candidates(header: JWTHeader) -> Array[JWTVerifyingKey] {
        var found: [JWTVerifyingKey] = [];
        for (id, key) in self.entries {
            if not key.accepts(header.algorithm) { continue; }
            if let some wanted = header.keyID {
                if let some own = id {
                    if own != wanted { continue; }
                }
            }
            found.append(key);
        }
        found
    }
}

/// JSON Web Keys (RFC 7517, RFC 7518 §6, RFC 8037 §2), public ones only.
struct JWK {
    /// The key in a JWK, or null if it isn't one for verifying tokens.
    static func decode(jwk: Value) -> JWTVerifyingKey? {
        // A member of the wrong type can't be told from one that rules the
        // key out, so it does.
        for name in ["kid", "use", "alg"] {
            if let some value = jwk.value(for: name) {
                if not value.asString().isSome { return null; }
            }
        }
        if let some usage = JWK.text(jwk, "use") {
            if usage != "sig" { return null; }
        }
        if let some operations = jwk.value(for: "key_ops") {
            guard let some names = operations.asArray() else { return null; }
            var canVerify = false;
            for name in names {
                if let some text = name.asString() { canVerify = canVerify or text == "verify"; }
            }
            if not canVerify { return null; }
        }
        guard let some keyType = JWK.text(jwk, "kty") else { return null; }
        let algorithm = JWK.text(jwk, "alg");
        if keyType == "RSA" { return JWK.rsa(jwk, algorithm ?? "RS256"); }
        guard let some curve = JWK.text(jwk, "crv") else { return null; }
        if keyType == "OKP" and curve == "Ed25519" {
            // RFC 9864 also gives the algorithm the curve's name.
            if (algorithm ?? "EdDSA") != "EdDSA" and (algorithm ?? "") != "Ed25519" { return null; }
            guard let some x = JWK.bytes(jwk, "x") else { return null; }
            guard let some key = Ed25519PublicKey(bytes: x) else { return null; }
            return .Some(JWTVerifyingKey.EdDSA(key));
        }
        if keyType != "EC" { return null; }
        if curve == "P-256" and (algorithm ?? "ES256") == "ES256" {
            guard let some key = JWK.point[P256](jwk) else { return null; }
            return .Some(JWTVerifyingKey.ES256(key));
        }
        if curve == "P-384" and (algorithm ?? "ES384") == "ES384" {
            guard let some key = JWK.point[P384](jwk) else { return null; }
            return .Some(JWTVerifyingKey.ES384(key));
        }
        if curve == "P-521" and (algorithm ?? "ES512") == "ES512" {
            guard let some key = JWK.point[P521](jwk) else { return null; }
            return .Some(JWTVerifyingKey.ES512(key));
        }
        null
    }

    static func rsa(jwk: Value, algorithm: String) -> JWTVerifyingKey? {
        guard let some n = JWK.bytes(jwk, "n") else { return null; }
        guard let some e = JWK.bytes(jwk, "e") else { return null; }
        guard let .Ok(key) = RSAPublicKey(modulus: n, exponent: e) else { return null; }
        match algorithm {
            "RS256" => .Some(JWTVerifyingKey.RS256(key)),
            "RS384" => .Some(JWTVerifyingKey.RS384(key)),
            "RS512" => .Some(JWTVerifyingKey.RS512(key)),
            "PS256" => .Some(JWTVerifyingKey.PS256(key)),
            "PS384" => .Some(JWTVerifyingKey.PS384(key)),
            "PS512" => .Some(JWTVerifyingKey.PS512(key)),
            _ => null
        }
    }

    static func point[C](jwk: Value) -> ECPublicKey[C]? where C: NISTCurve {
        guard let some x = JWK.bytes(jwk, "x") else { return null; }
        guard let some y = JWK.bytes(jwk, "y") else { return null; }
        guard let .Ok(key) = ECPublicKey[C](x: x, y: y) else { return null; }
        .Some(key)
    }

    /// The public JWK of `key`.
    static func encode(key: JWTVerifyingKey, id: String?) -> Value throws JWTError {
        var jwk = match key {
            .RS256(key) => JWK.members(key),
            .RS384(key) => JWK.members(key),
            .RS512(key) => JWK.members(key),
            .PS256(key) => JWK.members(key),
            .PS384(key) => JWK.members(key),
            .PS512(key) => JWK.members(key),
            .ES256(key) => JWK.members("P-256", key.x, key.y),
            .ES384(key) => JWK.members("P-384", key.x, key.y),
            .ES512(key) => JWK.members("P-521", key.x, key.y),
            .EdDSA(key) => {
                var object = Object();
                let _ = object.insert("kty", .Str("OKP"));
                let _ = object.insert("crv", .Str("Ed25519"));
                let _ = object.insert("x", .Str(base64URL(key.bytes)));
                object
            },
            _ => { throw JWTError.InvalidKey; }
        };
        let _ = jwk.insert("use", .Str("sig"));
        let _ = jwk.insert("alg", .Str(key.algorithm));
        if let some name = id { let _ = jwk.insert("kid", .Str(name)); }
        return .Ok(.Obj(jwk));
    }

    static func members(key: RSAPublicKey) -> Object {
        var object = Object();
        let _ = object.insert("kty", .Str("RSA"));
        let _ = object.insert("n", .Str(base64URL(key.modulus)));
        let _ = object.insert("e", .Str(base64URL(key.exponent)));
        object
    }

    static func members(curve: String, x: Array[UInt8], y: Array[UInt8]) -> Object {
        var object = Object();
        let _ = object.insert("kty", .Str("EC"));
        let _ = object.insert("crv", .Str(curve));
        let _ = object.insert("x", .Str(base64URL(x)));
        let _ = object.insert("y", .Str(base64URL(y)));
        object
    }

    /// A string member, or null if it is absent or something else.
    static func text(jwk: Value, name: String) -> String? {
        guard let some value = jwk.value(for: name) else { return null; }
        value.asString()
    }

    static func bytes(jwk: Value, name: String) -> Array[UInt8]? {
        guard let some encoded = JWK.text(jwk, name) else { return null; }
        decodeBase64URL(encoded)
    }
}
