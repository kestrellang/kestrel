/// Error type for SQLite operations.

module talon.sqlite.error

public enum SqliteError: Cloneable {
    case Error(String)

    public func clone() -> SqliteError {
        match self {
            .Error(msg) => SqliteError.Error(msg.clone())
        }
    }

    public func description() -> String {
        match self {
            .Error(msg) => "sqlite error: " + msg
        }
    }
}

/// Conforms to `Error`, so it can be a `cause()` and print uniformly.
// Qualified: inside this extension, a bare `Error` resolves to the
// `SqliteError.Error` case instead of the protocol.
extend SqliteError: std.core.Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
