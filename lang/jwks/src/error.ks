module jwks

import jwt.(JWTError)

/// Why `RemoteKeySet` did not accept a token.
///
/// The first two need different answers. A server should refuse the
/// request for the first (401) and ask to try later for the second (503).
@derive(Equatable)
public enum RemoteKeyError {
    /// The token is no good.
    case InvalidToken(JWTError)

    /// The provider's keys couldn't be fetched, so nothing can be said
    /// about the token. Holds what went wrong.
    case Unavailable(String)

    /// The address isn't an `https` URL, which only a change to the program
    /// or its configuration can fix. Only the initializers throw this.
    case InvalidURL(String)

    /// A short message, such as `"token expired"`.
    public func description() -> String {
        match self {
            .InvalidToken(error) => error.description(),
            .Unavailable(reason) => "keys unavailable: \(reason)",
            .InvalidURL(url) => "not an https URL: \(url)"
        }
    }
}

extend RemoteKeyError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
