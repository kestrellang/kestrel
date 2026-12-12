// Jessup error types

module jessup.error

/// All error conditions that can occur in jessup operations.
public enum JessupError: Cloneable {
    case ConfigError(String)
    case NetworkError(String)
    case InstallError(String)
    case NotFound(String)
    case IoError(String)
    case ParseError(String)
    /// A download didn't match the digest GitHub published for it.
    case DigestMismatch(String)
    /// A toolchain a pin, `+name` or `KESTREL_TOOLCHAIN` asks for isn't
    /// installed. Carries the name and where the request came from.
    case NotInstalled(name: String, source: String)
    /// The person said no at a prompt.
    case Cancelled

    public func clone() -> JessupError {
        match self {
            .ConfigError(s) => .ConfigError(s.clone()),
            .NetworkError(s) => .NetworkError(s.clone()),
            .InstallError(s) => .InstallError(s.clone()),
            .NotFound(s) => .NotFound(s.clone()),
            .IoError(s) => .IoError(s.clone()),
            .ParseError(s) => .ParseError(s.clone()),
            .DigestMismatch(s) => .DigestMismatch(s.clone()),
            .NotInstalled(name: n, source: s) => .NotInstalled(name: n.clone(), source: s.clone()),
            .Cancelled => .Cancelled
        }
    }

    /// Returns a human-readable description of the error.
    public func description() -> String {
        match self {
            .ConfigError(msg) => "config error: " + msg,
            .NetworkError(msg) => "network error: " + msg,
            .InstallError(msg) => "install error: " + msg,
            .NotFound(msg) => "not found: " + msg,
            .IoError(msg) => "I/O error: " + msg,
            .ParseError(msg) => "parse error: " + msg,
            .DigestMismatch(msg) => "digest mismatch: " + msg,
            .NotInstalled(name: n, source: s) => "toolchain '\(n)' (from \(s)) is not installed",
            .Cancelled => "cancelled"
        }
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
extend JessupError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
