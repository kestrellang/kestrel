// The Error protocol: a printable failure with an optional cause.

module std.core

import std.result.(Optional)
import std.text.(Formattable)

/// A value describing a failure. Package error types conform so they can be
/// wrapped, chained and printed the same way.
///
/// An error formats as a short message. When one failure leads to another,
/// such as a bad gzip checksum surfacing as an `IoError` from `read`, the
/// outer error keeps the inner one as its `cause()`, so the whole chain can
/// be walked and printed. Mirrors Rust's `std::error::Error` and `source()`.
///
/// # Examples
///
/// ```
/// enum ConfigError: Error {
///     case Missing(String)
///     public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
///         match self { .Missing(key) => writer.pad("missing key \(key)", options) }
///     }
/// }
///
/// func report(error: any Error) {
///     var next: Optional[any Error] = .Some(error);
///     while let some e = next {
///         eprintln("\(e.formatted())");
///         next = e.cause();
///     }
/// }
/// ```
public protocol Error: Formattable {
    /// The lower-level error that caused this one, if any.
    func cause() -> Optional[any Error]
}

extend Error {
    /// Most errors have no cause.
    public func cause() -> Optional[any Error] { .None }
}
