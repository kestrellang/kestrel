// Errors raised when a version or a requirement fails to parse.

module semver

/// Why a version or requirement string was rejected.
///
/// Carries the full input and a short reason, and formats as
/// `invalid version "01.2.3": leading zero in major version`.
public struct SemverError: Cloneable, Formattable {
    /// What was being parsed: `"version"` or `"requirement"`.
    public var kind: String
    /// The whole string that failed to parse.
    public var input: String
    /// A short, lowercase explanation of the first problem found.
    public var reason: String

    public init(kind kind: String, input input: String, reason reason: String) {
        self.kind = kind;
        self.input = input;
        self.reason = reason;
    }

    public func clone() -> SemverError {
        SemverError(kind: self.kind.clone(), input: self.input.clone(), reason: self.reason.clone())
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append("invalid \(self.kind) \"\(self.input)\": \(self.reason)")
    }
}
