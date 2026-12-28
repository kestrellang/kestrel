/// Signed JSON Web Tokens (RFC 7519, RFC 7515).
///
/// `JWT.sign` makes a token from claims, `JWT.verify` checks one and
/// returns them. The key decides the algorithm, never the token.
module jwt

import crypto.bytes.(ByteValue)
import crypto.signature.(Signature)
import quill.deserialize.(Deserialize)
import quill.json.(Json)
import quill.object.(Object)
import quill.value.(Value)

/// The fields of a token's header that matter for verifying it.
public struct JWTHeader {
    /// `alg`: the signature algorithm, such as `"ES256"`.
    public var algorithm: String

    /// `kid`: which of the issuer's keys signed the token.
    public var keyID: String?

    /// `typ`: what kind of token it is, usually `"JWT"`.
    public var tokenType: String?
}

/// Makes and checks signed tokens.
///
/// # Examples
///
/// ```
/// let key = JWTSigningKey.EdDSA(Ed25519PrivateKey.random());
///
/// var claims = JWTClaims();
/// claims.issuer = "https://example.com";
/// claims.audience = ["my-api"];
/// claims.subject = "user-17";
/// claims.setLifetime(.hours(1));
/// let token = try JWT.sign(claims, with: key);
///
/// let expected = JWTExpectations(issuer: "https://example.com", audience: "my-api");
/// let verified = try JWT.verify(token, with: key.verifyingKey, expecting: expected);
/// let user = verified.subject;
/// ```
public struct JWT {
    /// Signs `claims`. `keyID` goes into the header as `kid`, so that a
    /// verifier with several keys knows which one to use. Throws
    /// `.KeyTooShort` for an HMAC key shorter than the hash.
    ///
    /// Anyone can read the claims: a token is signed, not encrypted.
    public static func sign(
        claims: JWTClaims, with key: JWTSigningKey, keyID keyID: String? = null, tokenType tokenType: String = "JWT"
    ) -> String throws JWTError {
        var header = Object();
        let _ = header.insert("alg", .Str(key.algorithm));
        let _ = header.insert("typ", .Str(tokenType));
        if let some id = keyID { let _ = header.insert("kid", .Str(id)); }
        guard let .Ok(headerText) = Json.encode(.Obj(header)) else { throw JWTError.Malformed; }
        guard let .Ok(claimsText) = Json.encode(claims.value) else { throw JWTError.Malformed; }
        let signingInput = "\(base64URL(headerText.toBytes())).\(base64URL(claimsText.toBytes()))";
        let signature = try key.signature(for: signingInput.toBytes());
        return .Ok("\(signingInput).\(base64URL(signature))");
    }

    /// Checks `token` against one key and what it is expected to say, and
    /// returns its claims.
    ///
    /// The signature comes first, so nothing in a forged token is looked at
    /// beyond its header. Then `exp` and `nbf` are held against `time`, in
    /// seconds since 1970 (UTC) and by default the present, and the issuer,
    /// audience and type against `expected`.
    public static func verify(
        token: String, with key: JWTVerifyingKey, expecting expected: JWTExpectations,
        at time: Int64 = currentUnixTime()
    ) -> JWTClaims throws JWTError {
        let parsed = try ParsedToken.parsing(token);
        if not key.accepts(parsed.header.algorithm) { throw JWTError.AlgorithmMismatch; }
        try key.check(parsed.signature, for: parsed.signingInput);
        return parsed.claims(expected, time);
    }

    /// Checks `token` against the key in `keys` that its `kid` names, or
    /// all of the right algorithm if it names none.
    ///
    /// Throws `.UnknownKey` if there is no such key. That may mean the
    /// issuer has a new one: fetch the set again, but not more than once
    /// every few minutes, or anyone can make you do it.
    public static func verify(
        token: String, withAnyOf keys: JWTKeySet, expecting expected: JWTExpectations,
        at time: Int64 = currentUnixTime()
    ) -> JWTClaims throws JWTError {
        let parsed = try ParsedToken.parsing(token);
        var failure = JWTError.UnknownKey;
        for key in keys.candidates(parsed.header) {
            match key.check(parsed.signature, for: parsed.signingInput) {
                .Ok(_) => { return parsed.claims(expected, time); },
                .Err(error) => { failure = error; }
            };
        }
        throw failure;
    }

    /// Like `verify(_:with:expecting:)`, returning the claims as a value of
    /// your own type. Throws `.InvalidClaim` with the name of a claim that
    /// is missing or doesn't fit.
    ///
    /// # Examples
    ///
    /// ```
    /// let session = try JWT.verifyAs[Session](token, with: key, expecting: expected);
    /// ```
    public static func verifyAs[T](
        token: String, with key: JWTVerifyingKey, expecting expected: JWTExpectations,
        at time: Int64 = currentUnixTime()
    ) -> T throws JWTError where T: Deserialize {
        let claims = try JWT.verify(token, with: key, expecting: expected, at: time);
        claims.decode[T]()
    }

    /// Like `verify(_:withAnyOf:expecting:)`, returning the claims as a
    /// value of your own type.
    public static func verifyAs[T](
        token: String, withAnyOf keys: JWTKeySet, expecting expected: JWTExpectations,
        at time: Int64 = currentUnixTime()
    ) -> T throws JWTError where T: Deserialize {
        let claims = try JWT.verify(token, withAnyOf: keys, expecting: expected, at: time);
        claims.decode[T]()
    }

    /// The header of a token, without checking anything. Use it to choose a
    /// key, never to trust the token.
    public static func unverifiedHeader(token: String) -> JWTHeader throws JWTError {
        let parsed = try ParsedToken.parsing(token);
        return .Ok(parsed.header);
    }
}

/// A token taken apart but not yet verified.
struct ParsedToken {
    /// The longest header read, in encoded characters. The header comes
    /// before the signature check, so anyone can make this package parse
    /// one. Real ones are a few hundred characters at most.
    static var maxHeaderCount: Int64 { 8192 }

    var header: JWTHeader
    /// The first two parts and the dot between them, which the signature
    /// covers.
    var signingInput: Array[UInt8]
    /// The claims' encoded text, not decoded before the signature has been
    /// checked.
    var payload: String
    var signature: Array[UInt8]

    static func parsing(token: String) -> ParsedToken throws JWTError {
        let bytes = token.toBytes();
        var dots: [Int64] = [];
        for i in 0..<bytes.count {
            if bytes(i) == 0x2e { dots.append(i); }
        }
        if dots.count != 2 or dots(0) > ParsedToken.maxHeaderCount { throw JWTError.Malformed; }
        let headerPart = String(fromUtf8Unchecked: bytes(0..<dots(0)).toOwned());
        let payloadPart = String(fromUtf8Unchecked: bytes((dots(0) + 1)..<dots(1)).toOwned());
        let signaturePart = String(fromUtf8Unchecked: bytes((dots(1) + 1)..<bytes.count).toOwned());

        let object = try decodeObject(headerPart);
        guard let some signature = decodeBase64URL(signaturePart) else { throw JWTError.Malformed; }
        if object.contains("crit") { throw JWTError.UnsupportedExtension; }
        guard let some algorithmValue = object("alg") else { throw JWTError.Malformed; }
        guard let some algorithm = algorithmValue.asString() else { throw JWTError.Malformed; }
        return .Ok(ParsedToken(
            header: JWTHeader(algorithm: algorithm, keyID: try optionalText(object, "kid"), tokenType: try optionalText(object, "typ")),
            signingInput: bytes(0..<dots(1)).toOwned(),
            payload: payloadPart,
            signature: signature
        ));
    }

    /// Decodes the claims and checks them. Only for a token whose signature
    /// is valid.
    func claims(expected: JWTExpectations, time: Int64) -> JWTClaims throws JWTError {
        let claims = JWTClaims(object: try decodeObject(self.payload));
        try expected.check(claims, self.header, time);
        return .Ok(claims);
    }
}

/// A header field that must be a string if it is there.
func optionalText(object: Object, name: String) -> String? throws JWTError {
    guard let some value = object(name) else { return .Ok(null); }
    guard let some text = value.asString() else { throw JWTError.Malformed; }
    return .Ok(.Some(text));
}

/// The JSON object in a part of a token.
func decodeObject(part: String) -> Object throws JWTError {
    guard let some bytes = decodeBase64URL(part) else { throw JWTError.Malformed; }
    guard let some text = String(fromUtf8: bytes) else { throw JWTError.Malformed; }
    guard let .Ok(value) = Json.decode(text) else { throw JWTError.Malformed; }
    guard let some object = value.asObject() else { throw JWTError.Malformed; }
    return .Ok(object);
}

func base64URL(bytes: Array[UInt8]) -> String { Signature(bytes: bytes).base64String(.URLSafe) }

/// Decodes base64url without padding, the only form RFC 7515 allows.
func decodeBase64URL(text: String) -> Array[UInt8]? {
    for c in text.toBytes() {
        // The decoder also takes the standard alphabet and padding: + / =
        if c == 0x2b or c == 0x2f or c == 0x3d { return null; }
    }
    guard let some decoded = Signature(base64: text) else { return null; }
    .Some(decoded.bytes)
}

@extern(.C, mangleName: "time")
func libcTime(consuming result: Int64) -> Int64

/// Seconds since 1970 (UTC) by the system clock.
func currentUnixTime() -> Int64 { unsafe libcTime(0) }
