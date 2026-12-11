/// Cryptographic primitives.
///
/// Pure Kestrel hashes (SHA-1, SHA-2, SHA-3, BLAKE2b, BLAKE3, MD5), HMAC,
/// HKDF, PBKDF2, password hashing, AEAD ciphers (ChaCha20-Poly1305,
/// XChaCha20-Poly1305, AES-GCM), signatures (Ed25519, ECDSA P-256; RSA
/// verification), X25519 and P-256 key agreement, and PEM/DER key formats.
///
/// # Examples
///
/// ```
/// import crypto.digest.(Digest, DigestOutput, SHA256)
///
/// let hex = SHA256.hash(data).hexString;
///
/// var hasher = SHA256();
/// hasher.update(part1);
/// hasher.update(part2);
/// let output = hasher.finalize();
/// print(output.hexString);
/// ```
