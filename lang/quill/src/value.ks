/// Format-agnostic intermediate representation for structured data.
///
/// `Value` is the pivot type that sits between user types and wire
/// formats. Serialization converts a user type into a `Value` tree;
/// a `Format` implementation (JSON, TOML, …) then encodes the tree
/// to a string. Deserialization works in reverse.
///
/// # Examples
///
/// ```
/// let v = Value.Obj(["name": Value.Str("Alice"), "age": Value.Int(30)]);
/// v.value(for: "name");  // Some(.Str("Alice"))
/// v.typeName();             // "object"
/// ```

module quill.value

import quill.object.(Object)

// ============================================================================
// VALUE ENUM
// ============================================================================

/// A format-agnostic data value used as an intermediate representation
/// between user types and serialization formats (JSON, TOML, etc.).
///
/// Every node in a serialized document maps to one of these ten
/// cases. `Arr` and `Obj` nest recursively, so an entire document is
/// a single `Value` tree.
///
/// # Examples
///
/// ```
/// let s = Value.Str("hello");
/// let n = Value.Int(42);
/// let a = Value.Arr([s, n]);
/// a.asArray();  // Some([.Str("hello"), .Int(42)])
/// ```
///
/// # Representation
///
/// Tagged enum. Scalar cases (`.Null`, `.Boolean`, `.Int`, `.UInt`,
/// `.Float`) are inline; `.Str`, `.Text`, `.Bytes`, `.Arr`, and `.Obj` hold
/// heap-backed collections.
///
/// # Guarantees
///
/// An integer has one canonical case: `.Int` whenever the value fits in
/// `Int64`, and `.UInt` only above `Int64.maxValue`. Use `Value.integer(_:)`
/// to build one from a `UInt64` so the invariant holds.
public enum Value: Cloneable {
    /// A null/missing value. Maps to JSON `null`, TOML omission, etc.
    case Null

    /// A boolean value (`true` / `false`).
    case Boolean(std.core.Bool)

    /// A 64-bit signed integer.
    case Int(Int64)

    /// An unsigned integer above `Int64.maxValue`. Smaller values are `.Int`.
    case UInt(UInt64)

    /// A 64-bit IEEE 754 floating-point number.
    case Float(Float64)

    /// A UTF-8 string.
    case Str(String)

    /// Untyped text from a format that has no other scalar types (CSV,
    /// `.env`, form bodies, query strings). It deserializes as whatever
    /// the target asks for: `String` takes it as is, numbers and `Bool`
    /// parse it, and an empty one is `null` for an `Optional`. Formats
    /// write it like `.Str`. Typed formats (JSON, YAML, TOML) never
    /// produce it, so their strings stay strings.
    case Text(String)

    /// Raw binary data. Binary formats store it natively; text formats
    /// write it as an array of integers, so it decodes back as an
    /// `.Arr` that `[UInt8]` deserializes from.
    case Bytes(std.collections.Array[UInt8])

    /// An ordered array of values.
    case Arr(std.collections.Array[Value])

    /// A string-keyed mapping of values, in insertion order.
    case Obj(Object)
}

// ============================================================================
// VALUE METHODS
// ============================================================================

extend Value {
    /// Returns a deep copy of this value, recursively cloning any
    /// nested strings, arrays, and objects.
    public func clone() -> Value {
        match self {
            .Null => .Null,
            .Boolean(b) => .Boolean(b),
            .Int(n) => .Int(n),
            .UInt(n) => .UInt(n),
            .Float(f) => .Float(f),
            .Str(s) => .Str(s.clone()),
            .Text(s) => .Text(s.clone()),
            .Bytes(b) => .Bytes(b.clone()),
            .Arr(arr) => .Arr(arr.clone()),
            .Obj(obj) => .Obj(obj.clone())
        }
    }

    /// Returns `true` if this value is `.Null`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Null.isNull();      // true
    /// Value.Int(0).isNull();    // false
    /// ```
    public func isNull() -> Bool {
        match self {
            .Null => true,
            _ => false
        }
    }

    /// Extracts the boolean payload, or `None` if not a `.Boolean`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Boolean(true).asBool();   // Some(true)
    /// Value.Int(1).asBool();          // None
    /// ```
    public func asBool() -> Bool? {
        match self {
            .Boolean(b) => .Some(b),
            _ => .None
        }
    }

    /// Extracts the integer payload, or `None` if not an `.Int`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Int(42).asInt();       // Some(42)
    /// Value.Float(1.0).asInt();    // None
    /// ```
    public func asInt() -> Int64? {
        match self {
            .Int(n) => .Some(n),
            _ => .None
        }
    }

    /// Builds the canonical integer value for `n`: `.Int` when it fits in
    /// `Int64`, `.UInt` otherwise.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.integer(UInt64(7));            // .Int(7)
    /// Value.integer(UInt64.maxValue);      // .UInt(18446744073709551615)
    /// ```
    public static func integer(n: UInt64) -> Value {
        match Int64(exactly: n) {
            some signed => .Int(signed),
            null => .UInt(n)
        }
    }

    /// Extracts a non-negative integer payload as `UInt64`, or `None` if
    /// this is not an integer or is negative.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Int(42).asUInt();      // Some(42)
    /// Value.Int(-1).asUInt();      // None
    /// ```
    public func asUInt() -> UInt64? {
        match self {
            .Int(n) => UInt64(exactly: n),
            .UInt(n) => .Some(n),
            _ => .None
        }
    }

    /// Extracts the bytes payload, or `None` if not a `.Bytes`.
    ///
    /// Text formats decode bytes as an `.Arr` of integers; read those
    /// with `[UInt8].fromValue` instead.
    public func asBytes() -> [UInt8]? {
        match self {
            .Bytes(b) => .Some(b),
            _ => .None
        }
    }

    /// Extracts the float payload, or `None` if not a `.Float`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Float(3.14).asFloat();   // Some(3.14)
    /// Value.Int(3).asFloat();        // None
    /// ```
    public func asFloat() -> Float64? {
        match self {
            .Float(f) => .Some(f),
            _ => .None
        }
    }

    /// Extracts the string payload of a `.Str` or `.Text`, or `None`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Str("hi").asString();    // Some("hi")
    /// Value.Text("2").asString();    // Some("2")
    /// Value.Null.asString();         // None
    /// ```
    public func asString() -> String? {
        match self {
            .Str(s) or .Text(s) => .Some(s),
            _ => .None
        }
    }

    /// Extracts the array payload, or `None` if not an `.Arr`.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Arr([Value.Int(1)]).asArray();   // Some([.Int(1)])
    /// Value.Null.asArray();                  // None
    /// ```
    public func asArray() -> [Value]? {
        match self {
            .Arr(arr) => .Some(arr),
            _ => .None
        }
    }

    /// Extracts the object payload, or `None` if not an `.Obj`.
    ///
    /// # Examples
    ///
    /// ```
    /// let obj = Value.Obj(["k": Value.Int(1)]);
    /// obj.asObject();            // Some({"k": .Int(1)})
    /// Value.Null.asObject();     // None
    /// ```
    public func asObject() -> Object? {
        match self {
            .Obj(obj) => .Some(obj),
            _ => .None
        }
    }

    /// Looks up a key in this value if it is an `.Obj`.
    ///
    /// Returns `None` both when the key is missing and when this value
    /// is not an object.
    ///
    /// # Examples
    ///
    /// ```
    /// let obj = Value.Obj(["x": Value.Int(1)]);
    /// obj.value(for: "x");        // Some(.Int(1))
    /// obj.value(for: "missing");  // None
    /// Value.Null.value(for: "x"); // None
    /// ```
    public func value(for key: String) -> Value? {
        match self {
            .Obj(obj) => obj(key),
            _ => .None
        }
    }

    /// Returns a short human-readable name for this value's type,
    /// useful in error messages.
    ///
    /// # Examples
    ///
    /// ```
    /// Value.Null.typeName();         // "null"
    /// Value.Str("hi").typeName();    // "string"
    /// Value.Arr([]).typeName();      // "array"
    /// ```
    public func typeName() -> String {
        match self {
            .Null => "null",
            .Boolean(_) => "bool",
            .Int(_) => "int",
            .UInt(_) => "int",
            .Float(_) => "float",
            .Str(_) => "string",
            .Text(_) => "string",
            .Bytes(_) => "bytes",
            .Arr(_) => "array",
            .Obj(_) => "object"
        }
    }
}
