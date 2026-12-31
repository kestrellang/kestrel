// Bool - The boolean type representing true/false values

module std.core

import std.ffi.(FFISafe)
import std.core.(Hashable, Hasher)
import std.text.(String, StringBuilder, Formatter, FormatOptions, Formattable)
import std.numeric.(UInt8, Int64, UInt64)
import std.memory.(Pointer)
import std.collections.(Slice)

/// Two-state truth value with `true` and `false` as its only inhabitants.
///
/// `Bool` is the canonical conformer of every logical, conditional, and
/// equality protocol in `std.core`: equality, matching, hashing, formatting,
/// `and`/`or`/`not`, plus FFI compatibility for crossing the C boundary as
/// a single byte. Custom types rarely need to wrap `Bool`; conform to the
/// individual protocols (e.g. `BooleanConditional`) instead.
///
/// # Examples
///
/// ```
/// let alive = true;
/// if alive { greet() }
///
/// let votes = [true, false, true];
/// let yesCount = votes.iter().filter { it }.count();   // 2
/// ```
///
/// # Representation
///
/// Wraps a single `lang.i1`. The runtime promotes to a byte at FFI
/// boundaries (`FFISafe` conformance).
@builtin(.Bool)
public struct Bool:
    Equatable,
    Matchable,
    Formattable,
    Hashable,
    And[Bool],
    Or[Bool],
    Not,
    ExpressibleByBoolLiteral,
    BooleanConditional,
    FFISafe
{
    private var value: lang.i1

    // ========================================================================
    // INITIALIZATION
    // ========================================================================

    /// @name Bool Literal
    /// Builds a `Bool` from the primitive `lang.i1` produced by a literal.
    public init(boolLiteral value: lang.i1) {
        self.value = value
    }

    // ========================================================================
    // EQUALITY AND MATCHING
    // ========================================================================

    /// Returns `true` if both bits agree. Drives `==` for `Bool`.
    public func isEqual(to other: Bool) -> Bool {
        Bool(boolLiteral: lang.i1_eq(self.value, other.value))
    }

    /// Pattern-match form of `isEqual`: `case true =>` and `case false =>`
    /// dispatch through here.
    public func matches(other: Bool) -> Bool {
        Bool(boolLiteral: lang.i1_eq(self.value, other.value))
    }

    // ========================================================================
    // HASHING
    // ========================================================================

    /// Feeds `1` or `0` into `hasher` as one word (`write(uint64:)`).
    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(uint64: if self.value { 1 } else { 0 })
    }

    // ========================================================================
    // LOGICAL OPERATIONS
    // ========================================================================

    // Associated type bindings
    type And.Output = Bool
    type Or.Output = Bool
    type Not.Output = Bool

    /// Short-circuiting `and`: `other` runs only when `self` is `true`.
    /// The closure form is what the `and` keyword lowers into; users
    /// typically write `a and b` rather than calling this directly.
    public func logicalAnd(mutating other: mutating () -> Bool) -> Bool {
        if self.value { other() } else { Bool(boolLiteral: false) }
    }

    /// Short-circuiting `or`: `other` runs only when `self` is `false`.
    public func logicalOr(mutating other: mutating () -> Bool) -> Bool {
        if self.value { Bool(boolLiteral: true) } else { other() }
    }

    /// Bit-flip; `not true == false`.
    public func logicalNot() -> Bool {
        Bool(boolLiteral: lang.i1_not(self.value))
    }

    // ========================================================================
    // CONDITIONAL SUPPORT
    // ========================================================================

    /// Returns the wrapped `lang.i1` so `if`/`while` can branch on it
    /// without a redundant `Bool` round-trip.
    public func boolValue() -> lang.i1 {
        self.value
    }

    // ========================================================================
    // FORMATTING
    // ========================================================================

    /// Renders as `"true"` / `"false"`. With `options.debug`, wraps as
    /// `"Bool(true)"` / `"Bool(false)"` for diagnostic dumps.
    ///
    /// # Examples
    ///
    /// ```
    /// true.formatted();       // "true"
    /// var opts = FormatOptions();
    /// opts.debug = true;
    /// false.formatted(opts);   // "Bool(false)"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let value = if self.value { "true" } else { "false" };
        if options.debug {
            writer.append("Bool(");
            writer.append(value);
            writer.append(char: ')')
        } else {
            // Honors width/alignment like every other formattable.
            writer.pad(value, options)
        }
    }
}
// triage-refresh
