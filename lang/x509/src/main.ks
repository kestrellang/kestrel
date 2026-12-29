/// Reads X.509 certificates and checks them: that a trusted authority
/// issued them, that they are in date, and that they are for the server or
/// the use at hand (RFC 5280, RFC 6125).
module x509
