/// Signed JSON Web Tokens (RFC 7519, RFC 7515).
///
/// `JWT.sign` makes a token from claims, `JWT.verify` checks one and
/// returns them. The key decides the algorithm, never the token.
module jwt
