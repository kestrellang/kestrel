module crypto.random

/// A type with a `random()` that makes a fresh, valid value from the OS
/// random source: keys, nonces, salts, tokens.
///
/// # Examples
///
/// ```
/// func fresh[K]() -> K where K: RandomlyGenerated { K.random() }
/// ```
public protocol RandomlyGenerated {
    /// A fresh random value.
    static func random() -> Self
}
