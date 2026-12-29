/// One-time passwords for two-factor login: the six digits an authenticator
/// app shows.
///
/// `TOTP` codes change with the time (RFC 6238) and are what apps use.
/// `HOTP` codes change with a counter (RFC 4226).
module otp
