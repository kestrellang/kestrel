// UInt16 - 16-bit unsigned integer
// GENERATED FILE — never edit it directly. Edit lang/std/numeric/integer.ks.template
// (or generate.py) and rerun `python3 generate.py` from lang/std/numeric.

module std.numeric

import std.ffi.(FFISafe)
import std.core.(
    Equatable, Comparable, Ordering, Bool, Matchable, Hashable, Hasher,
    Addable, Subtractable, Multipliable, Divisible, Remainder, Negatable,
    BitwiseAnd, BitwiseOr, BitwiseXor, BitwiseNot, LeftShift, RightShift,
    AddAssign, SubtractAssign, MultiplyAssign, DivideAssign, RemainderAssign,
    BitwiseAndAssign, BitwiseOrAssign, BitwiseXorAssign, LeftShiftAssign, RightShiftAssign,
    ExpressibleByIntLiteral, Convertible, NarrowsFrom, Defaultable,
    RangeConstructible, ClosedRangeConstructible, Range, ClosedRange,
    RangeFromConstructible, RangeUpToConstructible, RangeThroughConstructible,
    RangeFrom, RangeUpTo, RangeThrough
)
import std.text.(String, StringSlice, StringBuilder, Formatter, Formattable, FormatOptions)
import std.memory.(UnsafeSlice, Pointer)
import std.collections.(Slice)
import std.numeric.(UInt8, Int64, UInt64, Float32, Float64)

/// A 16-bit unsigned integer.
///
/// UInt16 is the 16-bit member of the integer family. The same surface
/// area is provided across all widths; switch widths to trade range for memory
/// or to match an FFI ABI. Arithmetic traps on overflow in unoptimized builds and wraps in
/// optimized ones (`--overflow-checks` overrides). Use the `*Wrapping`,
/// `*Checked`, `*Saturating` or `*Overflowing` variants to pick a behaviour
/// that holds in every build. The type is `FFISafe` and lays out as a single
/// `lang.i16` so it can cross C boundaries unchanged.
///
/// # Examples
///
/// ```
/// let a: Int64 = 100;
/// let b = a + 50;        // 150
/// let c = a * 2;         // 200
/// let d = a.addChecked(Int64.maxValue);  // None (overflow detected)
/// ```
///
/// ```
/// // Bit twiddling
/// (0b1010).countOnes;     // 2
/// 1 << 4;                 // 16
/// (-1).leadingZeros;      // 0  (all bits set)
/// ```
///
/// # Representation
///
/// A single `lang.i16` field. No padding, no headers — bit-identical
/// to the corresponding C type.
public struct UInt16:
    UnsignedInteger,
    Steppable,
    Comparable,
    Equatable,
    Matchable,
    Formattable,
    Hashable,
    Addable,
    Subtractable,
    Multipliable,
    Divisible,
    Remainder,

    BitwiseAnd,
    BitwiseOr,
    BitwiseXor,
    BitwiseNot,
    LeftShift,
    RightShift,
    AddAssign,
    SubtractAssign,
    MultiplyAssign,
    DivideAssign,
    RemainderAssign,
    BitwiseAndAssign,
    BitwiseOrAssign,
    BitwiseXorAssign,
    LeftShiftAssign[Int64],
    RightShiftAssign[Int64],
    ExpressibleByIntLiteral,
    Defaultable,
    FFISafe,
    RangeConstructible,
    ClosedRangeConstructible,
    RangeFromConstructible,
    RangeUpToConstructible,
    RangeThroughConstructible,
    Convertible[UInt16],
    Convertible[UInt8],
    NarrowsFrom[Int8],
    NarrowsFrom[Int16],
    NarrowsFrom[Int32],
    NarrowsFrom[Int64],
    NarrowsFrom[UInt32],
    NarrowsFrom[UInt64],
    NarrowsFrom[Float32],
    NarrowsFrom[Float64]
{
    /// The underlying primitive `lang.i16` value. Exposed for FFI
    /// and intrinsic use; prefer the typed surface for everything else.
    public var raw: lang.i16

    // ========================================================================
    // CONSTANTS
    // ========================================================================

    /// The additive identity, `0`.
    public static var zero: UInt16 { 0 }

    /// The multiplicative identity, `1`.
    public static var one: UInt16 { 1 }

    /// The smallest representable value.
    /// This is always 0 for unsigned types.
    /// Note that for signed types `minValue.negate()` overflows back to
    /// itself; use `negateChecked()` if you need to detect that.
    public static var minValue: UInt16 { UInt16(intLiteral: 0) }

    /// The largest representable value.
    /// This is 2^16 - 1 (65_535).
    public static var maxValue: UInt16 { 65535 }

    /// The width in bits (16). Useful for shift bounds and bit-walks.
    public static var bitWidth: Int64 { 16 }

    // ========================================================================
    // INITIALIZERS
    // ========================================================================

    /// @name Int Literal
    /// Compiler-emitted bridge that turns an integer literal into a UInt16.
    ///
    /// You will rarely call this directly — write the literal and let the
    /// `ExpressibleByIntLiteral` protocol pick it up. For widths smaller than
    /// 64 bits the literal is truncated with `lang.cast_i64_i16`.
    ///
    /// # Examples
    ///
    /// ```
    /// let n: Int64 = 42;            // implicit
    /// ```
    public init(intLiteral value: lang.i64) {
        self.raw = lang.cast_i64_i16(value)
    }

    /// @name Default
    /// Creates the zero value, satisfying `Defaultable`.
    ///
    /// # Examples
    ///
    /// ```
    /// let n = Int64();   // 0
    /// ```
    public init() {
        self.init(intLiteral: 0)
    }

    /// @name From Raw
    /// Wraps an existing `lang.i16` without conversion. The FFI
    /// counterpart of `raw`, for values coming back from intrinsics or C.
    public init(raw value: lang.i16) {
        self.raw = value
    }

    /// @name Identity
    /// `UInt16` from itself, so a `Convertible[T]` bound accepts `UInt16`.
    public init(from other: UInt16) { self.raw = other.raw }
    /// @name Exactly
    /// Converts from `Int8` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `Int8` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: Int8)? {
        if other < 0 {
            return null
        }
        self.raw = lang.cast_i8_i16(other.raw)
    }
    /// @name Truncating
    /// Converts from `Int8` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: Int8) { self.raw = lang.cast_i8_i16(other.raw) }
    /// @name Clamping
    /// Converts from `Int8`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: Int8) {
        if other < 0 {
            self.raw = UInt16.minValue.raw
        } else {
            self.raw = lang.cast_i8_i16(other.raw)
        }
    }
    /// @name Exactly
    /// Converts from `Int16` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `Int16` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: Int16)? {
        if other < 0 {
            return null
        }
        self.raw = other.raw
    }
    /// @name Truncating
    /// Converts from `Int16` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: Int16) { self.raw = other.raw }
    /// @name Clamping
    /// Converts from `Int16`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: Int16) {
        if other < 0 {
            self.raw = UInt16.minValue.raw
        } else {
            self.raw = other.raw
        }
    }
    /// @name Bit Pattern
    /// Reinterprets the bits of a same-width `Int16` as `UInt16`. Never traps.
    public init(bitPattern other: Int16) { self.raw = other.raw }
    /// @name Exactly
    /// Converts from `Int32` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `Int32` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: Int32)? {
        if other < 0 or other > Int32(from: UInt16.maxValue) {
            return null
        }
        self.raw = lang.cast_i32_i16(other.raw)
    }
    /// @name Truncating
    /// Converts from `Int32` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: Int32) { self.raw = lang.cast_i32_i16(other.raw) }
    /// @name Clamping
    /// Converts from `Int32`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: Int32) {
        if other < 0 {
            self.raw = UInt16.minValue.raw
        } else if other > Int32(from: UInt16.maxValue) {
            self.raw = UInt16.maxValue.raw
        } else {
            self.raw = lang.cast_i32_i16(other.raw)
        }
    }
    /// @name Exactly
    /// Converts from `Int64` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `Int64` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: Int64)? {
        if other < 0 or other > Int64(from: UInt16.maxValue) {
            return null
        }
        self.raw = lang.cast_i64_i16(other.raw)
    }
    /// @name Truncating
    /// Converts from `Int64` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: Int64) { self.raw = lang.cast_i64_i16(other.raw) }
    /// @name Clamping
    /// Converts from `Int64`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: Int64) {
        if other < 0 {
            self.raw = UInt16.minValue.raw
        } else if other > Int64(from: UInt16.maxValue) {
            self.raw = UInt16.maxValue.raw
        } else {
            self.raw = lang.cast_i64_i16(other.raw)
        }
    }
    /// @name From Integer
    /// Converts from `UInt8`. Lossless: every `UInt8` fits in `UInt16`.
    public init(from other: UInt8) { self.raw = lang.cast_u8_i16(other.raw) }
    /// @name Exactly
    /// Converts from `UInt32` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `UInt32` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: UInt32)? {
        if other > UInt32(from: UInt16.maxValue) {
            return null
        }
        self.raw = lang.cast_u32_i16(other.raw)
    }
    /// @name Truncating
    /// Converts from `UInt32` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: UInt32) { self.raw = lang.cast_u32_i16(other.raw) }
    /// @name Clamping
    /// Converts from `UInt32`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: UInt32) {
        if other > UInt32(from: UInt16.maxValue) {
            self.raw = UInt16.maxValue.raw
        } else {
            self.raw = lang.cast_u32_i16(other.raw)
        }
    }
    /// @name Exactly
    /// Converts from `UInt64` when the value fits in `UInt16`, and
    /// is `nil` when it doesn't. `UInt64` doesn't always fit, so there is
    /// no `init(from:)`: use `init(truncating:)` or `init(clamping:)` to say
    /// what an out-of-range value should become.
    public init(exactly other: UInt64)? {
        if other > UInt64(from: UInt16.maxValue) {
            return null
        }
        self.raw = lang.cast_u64_i16(other.raw)
    }
    /// @name Truncating
    /// Converts from `UInt64` keeping only the low bits, reinterpreted as
    /// `UInt16`. Never traps.
    public init(truncating other: UInt64) { self.raw = lang.cast_u64_i16(other.raw) }
    /// @name Clamping
    /// Converts from `UInt64`, saturating to `UInt16.minValue` / `UInt16.maxValue`
    /// when the value doesn't fit.
    public init(clamping other: UInt64) {
        if other > UInt64(from: UInt16.maxValue) {
            self.raw = UInt16.maxValue.raw
        } else {
            self.raw = lang.cast_u64_i16(other.raw)
        }
    }
    /// @name Exactly
    /// Converts from `Float32` when the value is a whole number in
    /// `UInt16`'s range, and is `nil` otherwise (a fraction, NaN, an
    /// infinity, or out of range).
    public init(exactly other: Float32)? {
        // Written so a NaN fails the range test too.
        if not (other >= 0.0 and other < 65536.0) {
            return null
        }
        if other.trunc() != other {
            return null
        }
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f32_i64(other.raw))).raw
    }
    /// @name Truncating
    /// Converts from `Float32`, dropping any fraction toward zero.
    /// Out-of-range values saturate to `UInt16.minValue` /
    /// `UInt16.maxValue` and NaN becomes 0. Never traps.
    public init(truncating other: Float32) {
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f32_i64(other.raw))).raw
    }
    /// @name Clamping
    /// Same as `init(truncating:)`: drops the fraction, saturates out of
    /// range, and NaN becomes 0. Never traps.
    public init(clamping other: Float32) {
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f32_i64(other.raw))).raw
    }
    /// @name Exactly
    /// Converts from `Float64` when the value is a whole number in
    /// `UInt16`'s range, and is `nil` otherwise (a fraction, NaN, an
    /// infinity, or out of range).
    public init(exactly other: Float64)? {
        // Written so a NaN fails the range test too.
        if not (other >= 0.0 and other < 65536.0) {
            return null
        }
        if other.trunc() != other {
            return null
        }
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f64_i64(other.raw))).raw
    }
    /// @name Truncating
    /// Converts from `Float64`, dropping any fraction toward zero.
    /// Out-of-range values saturate to `UInt16.minValue` /
    /// `UInt16.maxValue` and NaN becomes 0. Never traps.
    public init(truncating other: Float64) {
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f64_i64(other.raw))).raw
    }
    /// @name Clamping
    /// Same as `init(truncating:)`: drops the fraction, saturates out of
    /// range, and NaN becomes 0. Never traps.
    public init(clamping other: Float64) {
        self.raw = UInt16(clamping: Int64(raw: lang.cast_f64_i64(other.raw))).raw
    }

    // ========================================================================
    // SIGN INSPECTION (Properties)
    // ========================================================================

    /// Sign as a `UInt16`: `0` for zero, `1` otherwise (unsigned types
    /// have no negative values).
    public var sign: UInt16 { get {
        if Bool(boolLiteral: lang.i16_eq(self.raw, 0)) { UInt16.zero }
        else { UInt16.one }
    } }

    /// True when `self > 0`.
    public var isPositive: Bool { get {
        Bool(boolLiteral: lang.i16_unsigned_gt(self.raw, 0))
    } }

    /// Always `false` — unsigned types cannot be negative.
    public var isNegative: Bool { get {
        // Unsigned types are never negative
        false
    } }

    /// True when `self == 0`.
    public var isZero: Bool { get {
        Bool(boolLiteral: lang.i16_eq(self.raw, 0))
    } }

    // ========================================================================
    // BIT INSPECTION (Properties)
    // ========================================================================

    /// True when the value is a positive power of two (`2^k` for `k >= 0`).
    ///
    /// Zero and negatives are excluded. Cheap branchless test built on
    /// `x & (x - 1) == 0`.
    ///
    /// # Examples
    ///
    /// ```
    /// (1).isPowerOfTwo;   // true  (2^0)
    /// (4).isPowerOfTwo;   // true  (2^2)
    /// (3).isPowerOfTwo;   // false
    /// (0).isPowerOfTwo;   // false
    /// ```
    public var isPowerOfTwo: Bool { get {
        if Bool(boolLiteral: lang.i16_eq(self.raw, 0)) { false }
        else { Bool(boolLiteral: lang.i16_eq(lang.i16_and(self.raw, lang.i16_sub(self.raw, 1)), 0)) }
    } }

    /// Population count — the number of `1` bits in the binary representation.
    ///
    /// Lowered to a `popcount` intrinsic where the target supports it.
    ///
    /// # Examples
    ///
    /// ```
    /// (0b1010).countOnes;  // 2
    /// (0b1111).countOnes;  // 4
    /// (0).countOnes;       // 0
    /// ```
    public var countOnes: Int64 { get {
        Int64(raw: lang.cast_i16_i64(lang.i16_popcount(self.raw)))
    } }

    /// Complement of `countOnes`: equal to `bitWidth - countOnes`.
    public var countZeros: Int64 { get {
        16 - self.countOnes
    } }

    /// Number of leading zero bits, counting from the most-significant end.
    ///
    /// For zero, returns `bitWidth`.
    ///
    /// # Examples
    ///
    /// ```
    /// (1).leadingZeros;   // bitWidth - 1
    /// (0).leadingZeros;   // bitWidth
    /// ```
    public var leadingZeros: Int64 { get {
        Int64(raw: lang.cast_i16_i64(lang.i16_clz(self.raw)))
    } }

    /// Number of trailing zero bits. Equal to `log2(self & -self)` for non-zero
    /// values; returns `bitWidth` for zero. Useful for finding the largest
    /// power of two dividing the value.
    public var trailingZeros: Int64 { get {
        Int64(raw: lang.cast_i16_i64(lang.i16_ctz(self.raw)))
    } }

    /// Value with its byte order reversed. Use to convert between big- and
    /// little-endian; lowered to a `bswap` intrinsic.
    public var byteSwapped: UInt16 { get {
        UInt16(raw: lang.i16_bswap(self.raw))
    } }

    // ========================================================================
    // COMPARISON
    // ========================================================================

    /// Bit-for-bit equality. Backs the `==` operator.
    ///
    /// # Examples
    ///
    /// ```
    /// (42).isEqual(to: 42);  // true
    /// 42 == 42;               // true
    /// ```
    public func isEqual(to other: UInt16) -> Bool {
        Bool(boolLiteral: lang.i16_eq(self.raw, other.raw))
    }

    /// Pattern-matching hook for `Matchable`. Identical to `isEqual`.
    public func matches(other: UInt16) -> Bool {
        Bool(boolLiteral: lang.i16_eq(self.raw, other.raw))
    }

    /// Three-way comparison returning an `Ordering`. Signed types compare
    /// using two's-complement ordering; unsigned types use natural ordering.
    ///
    /// # Examples
    ///
    /// ```
    /// (1).compare(2);   // .Less
    /// (2).compare(2);   // .Equal
    /// (3).compare(2);   // .Greater
    /// ```
    public func compare(other: UInt16) -> Ordering {
        if Bool(boolLiteral: lang.i16_unsigned_lt(self.raw, other.raw)) { .Less }
        else if Bool(boolLiteral: lang.i16_unsigned_gt(self.raw, other.raw)) { .Greater }
        else { .Equal }
    }

    // ========================================================================
    // STEPPING
    // ========================================================================

    /// Successor — `self + 1`. Overflows at `maxValue`, like `add`. Used by `for-in` over
    /// integer ranges.
    public func successor() -> UInt16 { self.add(UInt16.one) }

    /// Predecessor — `self - 1`. Overflows at `minValue`, like `subtract`.
    public func predecessor() -> UInt16 { self.subtract(UInt16.one) }

    /// Number of `successor()` steps from `self` to `other` — `other - self`
    /// widened to `Int64` (negative when `other < self`). `O(1)`; lets closed
    /// ranges iterate with a counter instead of a "finished" flag.
    public func distance(to other: UInt16) -> Int64 {
        Int64(raw: lang.i64_sub(lang.cast_u16_i64(other.raw), lang.cast_u16_i64(self.raw)))
    }

    /// Builds a half-open range `self..<end`. Sugar for the `..<` operator.
    public func exclusiveRange(to end: UInt16) -> Range[UInt16] {
        Range[UInt16](self, end)
    }

    /// Builds a closed range `self..=end`. Sugar for the `..=` operator.
    public func inclusiveRange(to end: UInt16) -> ClosedRange[UInt16] {
        ClosedRange[UInt16](self, end)
    }

    /// Builds a partial range `self..` (from self, no upper bound).
    public func rangeFrom() -> RangeFrom[UInt16] {
        RangeFrom[UInt16](self)
    }

    /// Builds a partial range `..<self` (up to self, exclusive).
    public func rangeUpTo() -> RangeUpTo[UInt16] {
        RangeUpTo[UInt16](self)
    }

    /// Builds a partial range `..=self` (through self, inclusive).
    public func rangeThrough() -> RangeThrough[UInt16] {
        RangeThrough[UInt16](self)
    }

    // ========================================================================
    // HASHING
    // ========================================================================

    /// Feeds this value into `hasher` as one 64-bit word
    /// (`write(uint64:)`), which `DefaultHasher` mixes in a single round.
    /// Don't persist hashes across builds.
    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(uint64: UInt64(from: self))
    }

    // ========================================================================
    // ASSOCIATED TYPE BINDINGS
    // ========================================================================

    type Addable.Output = UInt16
    type Subtractable.Output = UInt16
    type Multipliable.Output = UInt16
    type Divisible.Output = UInt16
    type Remainder.Output = UInt16

    type BitwiseAnd.Output = UInt16
    type BitwiseOr.Output = UInt16
    type BitwiseXor.Output = UInt16
    type BitwiseNot.Output = UInt16
    type LeftShift.Output = UInt16
    type RightShift.Output = UInt16
    type RangeConstructible.Output = Range[UInt16]
    type ClosedRangeConstructible.Output = ClosedRange[UInt16]
    type RangeFromConstructible.Output = RangeFrom[UInt16]
    type RangeUpToConstructible.Output = RangeUpTo[UInt16]
    type RangeThroughConstructible.Output = RangeThrough[UInt16]

    // ========================================================================
    // ARITHMETIC (Overflow-checked)
    // ========================================================================

    /// `self + other`. Traps on overflow when overflow checks are on; use `addWrapping`, `addChecked`,
    /// `addSaturating` or `addOverflowing` when overflow is expected.
    ///
    /// # Errors
    ///
    /// Panics when the result doesn't fit in `UInt16` and overflow checks are
    /// on (the default at `-O0`). With checks off it wraps.
    public consuming func add(consuming other: UInt16) -> UInt16 {
        if Bool(boolLiteral: lang.i1_and(lang.overflow_checks(), lang.i16_unsigned_add_overflows(self.raw, other.raw))) {
            fatalError("arithmetic overflow: UInt16 +")
        }
        UInt16(raw: lang.i16_add(self.raw, other.raw))
    }

    /// `self + other`, wrapping around on overflow (two's complement).
    /// For hashes, checksums and RNGs where wrap-around is the intent.
    public func addWrapping(other: UInt16) -> UInt16 { UInt16(raw: lang.i16_add(self.raw, other.raw)) }

    /// `self + other` plus whether it overflowed. The value is the
    /// wrapped result, as from `addWrapping`.
    public func addOverflowing(other: UInt16) -> (UInt16, Bool) {
        (UInt16(raw: lang.i16_add(self.raw, other.raw)), Bool(boolLiteral: lang.i16_unsigned_add_overflows(self.raw, other.raw)))
    }

    /// `self - other`. Traps on overflow when overflow checks are on; use `subtractWrapping`, `subtractChecked`,
    /// `subtractSaturating` or `subtractOverflowing` when overflow is expected.
    ///
    /// # Errors
    ///
    /// Panics when the result doesn't fit in `UInt16` and overflow checks are
    /// on (the default at `-O0`). With checks off it wraps.
    public consuming func subtract(consuming other: UInt16) -> UInt16 {
        if Bool(boolLiteral: lang.i1_and(lang.overflow_checks(), lang.i16_unsigned_sub_overflows(self.raw, other.raw))) {
            fatalError("arithmetic overflow: UInt16 -")
        }
        UInt16(raw: lang.i16_sub(self.raw, other.raw))
    }

    /// `self - other`, wrapping around on overflow (two's complement).
    /// For hashes, checksums and RNGs where wrap-around is the intent.
    public func subtractWrapping(other: UInt16) -> UInt16 { UInt16(raw: lang.i16_sub(self.raw, other.raw)) }

    /// `self - other` plus whether it overflowed. The value is the
    /// wrapped result, as from `subtractWrapping`.
    public func subtractOverflowing(other: UInt16) -> (UInt16, Bool) {
        (UInt16(raw: lang.i16_sub(self.raw, other.raw)), Bool(boolLiteral: lang.i16_unsigned_sub_overflows(self.raw, other.raw)))
    }

    /// `self * other`. Traps on overflow when overflow checks are on; use `multiplyWrapping`, `multiplyChecked`,
    /// `multiplySaturating` or `multiplyOverflowing` when overflow is expected.
    ///
    /// # Errors
    ///
    /// Panics when the result doesn't fit in `UInt16` and overflow checks are
    /// on (the default at `-O0`). With checks off it wraps.
    public consuming func multiply(consuming other: UInt16) -> UInt16 {
        if Bool(boolLiteral: lang.i1_and(lang.overflow_checks(), lang.i16_unsigned_mul_overflows(self.raw, other.raw))) {
            fatalError("arithmetic overflow: UInt16 *")
        }
        UInt16(raw: lang.i16_mul(self.raw, other.raw))
    }

    /// `self * other`, wrapping around on overflow (two's complement).
    /// For hashes, checksums and RNGs where wrap-around is the intent.
    public func multiplyWrapping(other: UInt16) -> UInt16 { UInt16(raw: lang.i16_mul(self.raw, other.raw)) }

    /// `self * other` plus whether it overflowed. The value is the
    /// wrapped result, as from `multiplyWrapping`.
    public func multiplyOverflowing(other: UInt16) -> (UInt16, Bool) {
        (UInt16(raw: lang.i16_mul(self.raw, other.raw)), Bool(boolLiteral: lang.i16_unsigned_mul_overflows(self.raw, other.raw)))
    }

    /// The full double-width product `self * other` as `(low, high)`
    /// halves: `low` is the wrapped product (as from `multiplyWrapping`),
    /// `high` the bits above it. Compiles to one widening multiply. For
    /// hashes, RNGs and bignum arithmetic.
    public func multiplyFull(other: UInt16) -> (UInt16, UInt16) {
        (UInt16(raw: lang.i16_mul(self.raw, other.raw)), UInt16(raw: lang.i16_unsigned_mul_high(self.raw, other.raw)))
    }

    /// Truncating integer division (`self / other`). For signed types,
    /// `minValue / -1` wraps; use `divideChecked` to detect.
    ///
    /// # Errors
    ///
    /// Traps on division by zero (LLVM `udiv`/`sdiv` are UB on zero — the
    /// process aborts before producing a result).
    public consuming func divide(consuming other: UInt16) -> UInt16 { if other == 0 { fatalError("division by zero: UInt16 /") } UInt16(raw: lang.i16_unsigned_div(self.raw, other.raw)) }

    /// `self % other` — truncated remainder; the result has the sign of
    /// `self` for signed types.
    ///
    /// # Errors
    ///
    /// Traps on division by zero, like `divide`.
    public consuming func remainder(consuming other: UInt16) -> UInt16 { if other == 0 { fatalError("division by zero: UInt16 %") } UInt16(raw: lang.i16_unsigned_rem(self.raw, other.raw)) }

    /// Euclidean modulo. For unsigned types this is the same as `%`
    /// (`remainder`); it exists so generic code can use one name.
    ///
    /// # Errors
    ///
    /// Traps on division by zero, like `remainder`.
    public func modulo(by other: UInt16) -> UInt16 { self.remainder(other) }

    /// `self / other` without the divide-by-zero and `minValue / -1` guards —
    /// the bare hardware divide. Faster in hot loops, but **undefined
    /// behaviour** if `other == 0` or (for signed types) `self == minValue and
    /// other == -1`. The caller must guarantee a valid divisor. Prefer
    /// `divide` everywhere correctness matters; this is the `arr(unchecked:)`
    /// of arithmetic.
    ///
    /// # Safety
    ///
    /// UB when `other == 0`, or signed `minValue / -1`.
    public consuming func divideUnchecked(consuming other: UInt16) -> UInt16 { UInt16(raw: lang.i16_unsigned_div_unchecked(self.raw, other.raw)) }

    /// `self % other` without the divide-by-zero and `minValue % -1` guards.
    /// Same safety contract as `divideUnchecked`.
    ///
    /// # Safety
    ///
    /// UB when `other == 0`, or signed `minValue % -1`.
    public consuming func remainderUnchecked(consuming other: UInt16) -> UInt16 { UInt16(raw: lang.i16_unsigned_rem_unchecked(self.raw, other.raw)) }

    // ========================================================================
    // ARITHMETIC (Checked - Returns Optional)
    // ========================================================================

    /// Wrapping addition that returns `None` on overflow.
    public func addChecked(other: UInt16) -> UInt16? {
        if Bool(boolLiteral: lang.i16_unsigned_add_overflows(self.raw, other.raw)) { return .None };
        .Some(self.addWrapping(other))
    }

    /// Subtraction that returns `None` on underflow (`other > self`).
    public func subtractChecked(other: UInt16) -> UInt16? {
        if Bool(boolLiteral: lang.i16_unsigned_sub_overflows(self.raw, other.raw)) { return .None };
        .Some(self.subtractWrapping(other))
    }

    /// Wrapping multiplication that returns `None` on overflow.
    public func multiplyChecked(other: UInt16) -> UInt16? {
        if Bool(boolLiteral: lang.i16_unsigned_mul_overflows(self.raw, other.raw)) { return .None };
        .Some(self.multiplyWrapping(other))
    }

    /// Division that returns `None` for divide-by-zero.
    public func divideChecked(other: UInt16) -> UInt16? {
        if other == UInt16.zero {
            return .None
        };
        .Some(self.divide(other))
    }

    // ========================================================================
    // ARITHMETIC (Saturating - Clamps to Bounds)
    // ========================================================================

    /// Addition that clamps to `maxValue` on overflow.
    public func addSaturating(other: UInt16) -> UInt16 {
        let checked = self.addChecked(other);
        match checked {
            .Some(result) => result,
            .None => UInt16.maxValue
        }
    }

    /// Subtraction that clamps to `0` on underflow (unsigned types cannot
    /// represent negative results).
    public func subtractSaturating(other: UInt16) -> UInt16 {
        let checked = self.subtractChecked(other);
        match checked {
            .Some(result) => result,
            .None => UInt16.zero
        }
    }

    /// Multiplication that clamps to `maxValue` on overflow.
    public func multiplySaturating(other: UInt16) -> UInt16 {
        let checked = self.multiplyChecked(other);
        match checked {
            .Some(result) => result,
            .None => UInt16.maxValue
        }
    }

    // ========================================================================
    // ARITHMETIC (Extended)
    // ========================================================================

    /// Raises `self` to `exponent` via binary exponentiation.
    ///
    /// # Errors
    ///
    /// Panics on a negative exponent, and on overflow when overflow checks
    /// are on (wraps when off); see `powChecked`,
    /// `powWrapping` and `powSaturating`.
    ///
    /// # Examples
    ///
    /// ```
    /// (2).pow(10);  // 1024
    /// (3).pow(4);   // 81
    /// ```
    public func pow(exponent: Int64) -> UInt16 {
        if Bool(boolLiteral: lang.i1_not(lang.overflow_checks())) {
            return self.powWrapping(exponent)
        }
        match self.powChecked(exponent) {
            .Some(value) => value,
            .None => fatalError("arithmetic overflow: UInt16.pow")
        }
    }

    /// `self` raised to `exponent`, or `None` on overflow or a negative
    /// exponent.
    public func powChecked(exponent: Int64) -> UInt16? {
        if exponent < 0 {
            return .None
        }
        var result: UInt16 = 1;
        var base = self;
        var exp = exponent;
        while exp > 0 {
            if exp % 2 == 1 {
                let next = result.multiplyChecked(base);
                if next.isNone { return .None }
                result = next.unwrap()
            }
            exp = exp / 2;
            // Square only when another bit remains, so the last step can't
            // overflow a result that fits.
            if exp > 0 {
                let squared = base.multiplyChecked(base);
                if squared.isNone { return .None }
                base = squared.unwrap()
            }
        }
        .Some(result)
    }

    /// `self` raised to `exponent`, wrapping on overflow. A negative
    /// exponent traps.
    public func powWrapping(exponent: Int64) -> UInt16 {
        if exponent < 0 {
            fatalError("pow: negative exponent")
        }
        var result: UInt16 = 1;
        var base = self;
        var exp = exponent;
        while exp > 0 {
            if exp % 2 == 1 {
                result = result.multiplyWrapping(base)
            }
            base = base.multiplyWrapping(base);
            exp = exp / 2
        }
        result
    }

    /// `self` raised to `exponent`, clamped to `minValue`/`maxValue` on
    /// overflow. A negative exponent traps.
    public func powSaturating(exponent: Int64) -> UInt16 {
        if exponent < 0 {
            fatalError("pow: negative exponent")
        }
        match self.powChecked(exponent) {
            .Some(value) => value,
            .None => UInt16.maxValue
        }
    }

    /// Greatest common divisor via Euclidean algorithm. For signed types
    /// the inputs are taken absolute first; the result is always non-negative.
    ///
    /// # Examples
    ///
    /// ```
    /// (12).gcd(8);   // 4
    /// (17).gcd(5);   // 1   (coprime)
    /// (-12).gcd(8);  // 4
    /// ```
    public func gcd(other: UInt16) -> UInt16 {
        var a = self;
        var b = other;
        while b != UInt16.zero {
            let t = b;
            b = a.remainder(b);
            a = t
        };
        a
    }

    /// Least common multiple, computed as `|self| / gcd(self, other) * |other|`
    /// to avoid intermediate overflow. Returns zero if either input is zero.
    ///
    /// # Examples
    ///
    /// ```
    /// (4).lcm(6);   // 12
    /// (3).lcm(5);   // 15
    /// (0).lcm(7);   // 0
    /// ```
    public func lcm(other: UInt16) -> UInt16 {
        if self == UInt16.zero or other == UInt16.zero {
            return UInt16.zero
        };
        let g = self.gcd(other);
        self.divide(g).multiply(other)
    }

    // ========================================================================
    // CLAMPING
    // ========================================================================

    /// Clamps `self` into `[min, max]`.
    ///
    /// # Errors
    ///
    /// Panics with `"clamp: min must be <= max"` when `min > max`.
    ///
    /// # Examples
    ///
    /// ```
    /// (5).clamp(0, 10);    // 5
    /// (-5).clamp(0, 10);   // 0
    /// (15).clamp(0, 10);   // 10
    /// ```
    public func clamp(min: UInt16, max: UInt16) -> UInt16 {
        if min > max {
            fatalError("clamp: min must be <= max")
        }
        if self < min { min }
        else if self > max { max }
        else { self }
    }

    // ========================================================================
    // BITWISE OPERATIONS
    // ========================================================================

    /// Bitwise AND. `0b1010 & 0b1100 == 0b1000`.
    public consuming func bitwiseAnd(consuming other: UInt16) -> UInt16 { UInt16(raw: lang.i16_and(self.raw, other.raw)) }

    /// Bitwise OR. `0b1010 | 0b1100 == 0b1110`.
    public consuming func bitwiseOr(consuming other: UInt16) -> UInt16 { UInt16(raw: lang.i16_or(self.raw, other.raw)) }

    /// Bitwise XOR. `0b1010 ^ 0b1100 == 0b0110`.
    public consuming func bitwiseXor(consuming other: UInt16) -> UInt16 { UInt16(raw: lang.i16_xor(self.raw, other.raw)) }

    /// Bitwise NOT — flips all bits. For signed types this is `-self - 1`.
    public consuming func bitwiseNot() -> UInt16 { UInt16(raw: lang.i16_not(self.raw)) }

    /// Left shift by `count`. The shift count is masked to
    /// `count % bitWidth` (matching hardware semantics), so
    /// `count >= bitWidth` wraps around rather than zeroing the value —
    /// e.g. shifting a `UInt16` left by `bitWidth` is a no-op.
    public consuming func shiftLeft(consuming by count: Int64) -> UInt16 { UInt16(raw: lang.i16_shl(self.raw, lang.cast_i64_i16(count.raw))) }

    /// Right shift by `count`. Arithmetic (sign-extending) for signed types,
    /// logical (zero-filling) for unsigned. The count is masked to
    /// `count % bitWidth`, same as `shiftLeft`.
    public consuming func shiftRight(consuming by count: Int64) -> UInt16 { UInt16(raw: lang.i16_unsigned_shr(self.raw, lang.cast_i64_i16(count.raw))) }

    /// Right shift that fills with zeros even when the type is signed, so a
    /// rotate doesn't smear the sign bit.
    private func shiftRightZeroFilling(by count: Int64) -> UInt16 { UInt16(raw: lang.i16_unsigned_shr(self.raw, lang.cast_i64_i16(count.raw))) }

    /// Rotates bits left by `count`, modulo `bitWidth`. Bits shifted past the
    /// MSB re-enter at the LSB. The bit pattern rotates, sign bit included.
    public func rotateLeft(by count: Int64) -> UInt16 {
        let bits: Int64 = 16;
        let c = count.modulo(by: bits);
        if c == 0 { self }
        else { self.shiftLeft(by: c).bitwiseOr(self.shiftRightZeroFilling(by: bits - c)) }
    }

    /// Rotates bits right by `count`, modulo `bitWidth`. Mirror of
    /// `rotateLeft`.
    public func rotateRight(by count: Int64) -> UInt16 {
        let bits: Int64 = 16;
        let c = count.modulo(by: bits);
        if c == 0 { self }
        else { self.shiftRightZeroFilling(by: c).bitwiseOr(self.shiftLeft(by: bits - c)) }
    }

    // ========================================================================
    // COMPOUND ASSIGNMENT
    // ========================================================================

    /// `self += other`
    public mutating func addAssign(other: UInt16) { self = self.add(other) }
    /// `self -= other`
    public mutating func subtractAssign(other: UInt16) { self = self.subtract(other) }
    /// `self *= other`
    public mutating func multiplyAssign(other: UInt16) { self = self.multiply(other) }
    /// `self /= other`
    public mutating func divideAssign(other: UInt16) { self = self.divide(other) }
    /// `self %= other`
    public mutating func remainderAssign(other: UInt16) { self = self.remainder(other) }
    /// `self &= other`
    public mutating func bitwiseAndAssign(other: UInt16) { self = self.bitwiseAnd(other) }
    /// `self |= other`
    public mutating func bitwiseOrAssign(other: UInt16) { self = self.bitwiseOr(other) }
    /// `self ^= other`
    public mutating func bitwiseXorAssign(other: UInt16) { self = self.bitwiseXor(other) }
    /// `self <<= count`
    public mutating func shiftLeftAssign(by count: Int64) { self = self.shiftLeft(by: count) }
    /// `self >>= count`
    public mutating func shiftRightAssign(by count: Int64) { self = self.shiftRight(by: count) }

    // ========================================================================
    // BYTE CONVERSION
    // ========================================================================

    /// Splits this integer into 2 bytes in *native* (host) byte order.
    /// Use `toBytesBigEndian` / `toBytesLittleEndian` when serialising for
    /// a fixed wire format.
    ///
    /// # Examples
    ///
    /// ```
    /// let bytes = UInt16.maxValue.toBytes();   // 2 bytes, host order
    /// ```
    public func toBytes() -> std.collections.Array[UInt8] {
        var result = std.collections.Array[UInt8](capacity: 2);
        let value = self;
        let ptr = Pointer(to: value).asRaw().cast[UInt8]();
        var i: Int64 = 0;
        while i < 2 {
            result.append(unsafe ptr.offset(by: i).read());
            i = i + 1
        }
        result
    }

    /// Splits this integer into 2 bytes in big-endian order (most
    /// significant byte first — i.e. network byte order).
    public func toBytesBigEndian() -> std.collections.Array[UInt8] {
        var result = std.collections.Array[UInt8](capacity: 2);
        let value = UInt64(from: self);
        let mask: UInt64 = 255;
        var i: Int64 = 0;
        while i < 2 {
            let shift = (2 - 1 - i) * 8;
            let byteVal = value.shiftRight(by: shift).bitwiseAnd(mask);
            result.append(UInt8(truncating: byteVal));
            i = i + 1
        }
        result
    }

    /// Splits this integer into 2 bytes in little-endian order (least
    /// significant byte first).
    public func toBytesLittleEndian() -> std.collections.Array[UInt8] {
        var result = std.collections.Array[UInt8](capacity: 2);
        let value = UInt64(from: self);
        let mask: UInt64 = 255;
        var i: Int64 = 0;
        while i < 2 {
            let shift = i * 8;
            let byteVal = value.shiftRight(by: shift).bitwiseAnd(mask);
            result.append(UInt8(truncating: byteVal));
            i = i + 1
        }
        result
    }

    /// @name From Bytes
    /// Reassembles a `UInt16` from 2 bytes in native byte order.
    /// Returns `null` if the input is not exactly 2 bytes long.
    public init(fromBytes fromBytes: &Slice[UInt8])? {
        let bytes = fromBytes.asUnsafeSlice();
        if bytes.count != 2 {
            return null
        }
        var value = UInt16.zero;
        let ptr = Pointer(to: value).asRaw().cast[UInt8]();
        var i: Int64 = 0;
        while i < 2 {
            unsafe ptr.offset(by: i).write(bytes(unchecked: i));
            i = i + 1
        }
        self.raw = value.raw;
    }

    /// @name From Bytes Big Endian
    /// Reassembles a `UInt16` from 2 bytes in big-endian order.
    /// Returns `null` if the input is not exactly 2 bytes long.
    public init(fromBytesBigEndian fromBytesBigEndian: &Slice[UInt8])? {
        let bytes = fromBytesBigEndian.asUnsafeSlice();
        if bytes.count != 2 {
            return null
        }
        var result: UInt64 = 0;
        var i: Int64 = 0;
        while i < 2 {
            let byteVal = UInt64(from: unsafe bytes(unchecked: i));
            result = (result << 8) | byteVal;
            i = i + 1
        }
        self.raw = UInt16(truncating: result).raw;
    }

    /// @name From Bytes Little Endian
    /// Reassembles a `UInt16` from 2 bytes in little-endian order.
    /// Returns `null` if the input is not exactly 2 bytes long.
    public init(fromBytesLittleEndian fromBytesLittleEndian: &Slice[UInt8])? {
        let bytes = fromBytesLittleEndian.asUnsafeSlice();
        if bytes.count != 2 {
            return null
        }
        var result: UInt64 = 0;
        var i: Int64 = 0;
        while i < 2 {
            let shift = i * 8;
            let byteVal = UInt64(from: unsafe bytes(unchecked: i));
            result = result | (byteVal << shift);
            i = i + 1
        }
        self.raw = UInt16(truncating: result).raw;
    }

    // ========================================================================
    // PARSING
    // ========================================================================

    /// @name Parse
    /// Parses a base-10 unsigned integer literal, optionally prefixed
    /// with `+`. A leading `-` is rejected. Returns `null` for an empty
    /// string, a non-digit character, or a value that does not fit in
    /// `UInt16`.
    ///
    /// # Examples
    ///
    /// ```
    /// let n = UInt16(parsing: "42");   // Some(42)
    /// let bad = UInt16(parsing: "-1"); // null (no sign for unsigned)
    /// ```
    public init(parsing text: &StringSlice)? {
        // One view for the whole parse; a String argument lends its slice.
        let bytes = text.bytes;
        let len = bytes.count;
        if len == 0 {
            return null
        }

        var index: Int64 = 0;

        let firstByte: UInt8 = unsafe bytes(unchecked: 0);
        let firstByteVal = Int64(from: firstByte);
        if firstByteVal == 43 {
            index = 1
        } else if firstByteVal == 45 {
            return null
        }

        if index >= len {
            return null
        }

        var result: UInt64 = 0;
        let maxBeforeMultiply: UInt64 = 1844674407370955161;
        let maxVal: UInt64 = UInt64(from: UInt16.maxValue);

        while index < len {
            let byte: UInt8 = unsafe bytes(unchecked: index);
            let byteVal = UInt64(from: byte);

            if byteVal < 48 or byteVal > 57 {
                return null
            }

            let digit = byteVal - 48;

            if result > maxBeforeMultiply {
                return null
            }
            result = result * 10;

            if result > UInt64.maxValue - digit {
                return null
            }
            result = result + digit;

            index = index + 1
        }

        if result > maxVal {
            return null
        }

        self.raw = UInt16(truncating: result).raw;
    }
    /// @name Parse Radix
    /// Parses an unsigned integer in `radix` (base 2-36 inclusive). Letters
    /// a-z are case-insensitive and represent digit values 10-35. A
    /// leading `+` is allowed but a leading `-` is rejected. Returns
    /// `null` for an out-of-range radix, an empty string, an
    /// unrecognised digit, or a value that overflows `UInt16`.
    ///
    /// # Examples
    ///
    /// ```
    /// let n = UInt16(parsing: "ff", radix: 16);      // Some(255 if it fits, else None)
    /// let m = UInt16(parsing: "101010", radix: 2);   // Some(42)
    /// ```
    public init(parsing text: &StringSlice, radix radix: Int64)? {
        // One view for the whole parse; a String argument lends its slice.
        let bytes = text.bytes;
        if radix < 2 or radix > 36 {
            return null
        }

        let len = bytes.count;
        if len == 0 {
            return null
        }

        var index: Int64 = 0;

        let firstByte: UInt8 = unsafe bytes(unchecked: 0);
        let firstByteVal = Int64(from: firstByte);
        if firstByteVal == 43 {
            index = 1
        } else if firstByteVal == 45 {
            return null
        }

        if index >= len {
            return null
        }

        let radixU: UInt64 = UInt64(truncating: radix);
        let maxVal: UInt64 = UInt64(from: UInt16.maxValue);

        var result: UInt64 = 0;

        while index < len {
            let byte: UInt8 = unsafe bytes(unchecked: index);
            let byteVal = Int64(from: byte);

            let digit: Int64 = if byteVal >= 48 and byteVal <= 57 {
                byteVal - 48
            } else if byteVal >= 65 and byteVal <= 90 {
                byteVal - 55
            } else if byteVal >= 97 and byteVal <= 122 {
                byteVal - 87
            } else {
                return null
            };

            if digit >= radix {
                return null
            }

            let digitU: UInt64 = UInt64(truncating: digit);
            if result > (maxVal - digitU) / radixU {
                return null
            }
            result = result * radixU + digitU;
            index = index + 1
        }

        self.raw = UInt16(truncating: result).raw;
    }

    // ========================================================================
    // FORMATTING
    // ========================================================================

    // Formattable
    /// Formats the integer directly into `writer`, honouring the supplied
    /// `FormatOptions`. Implements the `Formattable` protocol.
    ///
    /// # Examples
    ///
    /// ```
    /// (42).formatted();                                           // "42"
    /// (255).formatted(.{radix: 16});                     // "ff"
    /// (255).formatted(.{radix: 16, uppercase: true});    // "FF"
    /// (255).formatted(.{radix: 16, alternate: true});    // "0xff"
    /// (42).formatted(.{radix: 2, alternate: true});      // "0b101010"
    /// (42).formatted(.{width: .Some(5), fill: '0'});     // "00042"
    /// (-42).formatted(.{sign: .Always});                 // "-42"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        var n = self;
        let isNegative = false;

        var radix: Int64 = options.radix;
        if radix < 2 or radix > 36 {
            radix = 10
        }

        // Build digits in reverse order (need random access to reverse)
        var digits = String();
        if n == UInt16.zero {
            digits.appendByte(48)
        } else {
            let radixVal: UInt16 = UInt16(truncating: radix);
            var m = n;
            while m != UInt16.zero {
                let digit: UInt16 = m % radixVal;
                let digitVal: Int64 = Int64(from: digit);
                let charCode: Int64 = if digitVal < 10 {
                    digitVal + 48
                } else if options.uppercase {
                    digitVal - 10 + 65
                } else {
                    digitVal - 10 + 97
                };
                digits.appendByte(UInt8(truncating: charCode));
                m = m / radixVal
            }
        }

        // The radix prefix shows only under `alternate` (`0xff`).
        var prefix = "";
        if options.alternate {
            if radix == 2 {
                prefix = "0b"
            } else if radix == 8 {
                prefix = "0o"
            } else if radix == 16 {
                prefix = "0x"
            }
        }

        // The digits were built least significant first.
        var result = String();
        var i = digits.bytes.count - 1;
        while i >= 0 {
            result.appendByte(unsafe digits.bytes(unchecked: i));
            i = i - 1
        }

        writer.padIntegral(nonNegative: isNegative == false, prefix: prefix, digits: result, options)
    } }
