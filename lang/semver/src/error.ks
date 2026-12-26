// Errors raised when a version or a requirement fails to parse.

module semver

/// Why a version or requirement string was rejected.
///
/// Each case carries the whole input and a short, lowercase reason for the
/// first problem found. Formats as
/// `invalid version "01.2.3": leading zero in major version`. Conforms to
/// `Error`, so it can be another error's `cause()`.
public enum SemverError: Cloneable, Error {
    /// `Version.parse` rejected `input`.
    case InvalidVersion(input: String, reason: String)
    /// `VersionReq.parse` rejected `input`.
    case InvalidRequirement(input: String, reason: String)

    public func clone() -> SemverError {
        match self {
            .InvalidVersion(input: i, reason: r) => .InvalidVersion(input: i.clone(), reason: r.clone()),
            .InvalidRequirement(input: i, reason: r) => .InvalidRequirement(input: i.clone(), reason: r.clone())
        }
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        match self {
            .InvalidVersion(input: i, reason: r) => writer.append("invalid version \"\(i)\": \(r)"),
            .InvalidRequirement(input: i, reason: r) => writer.append("invalid requirement \"\(i)\": \(r)")
        }
    }
}
