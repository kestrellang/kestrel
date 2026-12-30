/// Cryptographic primitives.
///
/// Pure Kestrel hashes (SHA-1, SHA-2, SHA-3, BLAKE2b, BLAKE3, MD5), HMAC,
/// HKDF, PBKDF2, password hashing, AEAD ciphers (ChaCha20-Poly1305,
/// XChaCha20-Poly1305, AES-GCM) and streams of them, HPKE, signatures
/// (Ed25519, ECDSA, RSA), key agreement on X25519 and the NIST curves,
/// RSA-OAEP, and PEM/DER key formats, encrypted ones included.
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
