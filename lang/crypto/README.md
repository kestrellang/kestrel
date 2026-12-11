# Crypto

Cryptographic primitives for Kestrel, implemented in pure Kestrel: hash functions, HMAC, key derivation (HKDF, PBKDF2), password hashing, authenticated encryption (ChaCha20-Poly1305, XChaCha20-Poly1305, AES-GCM), signatures (Ed25519, ECDSA P-256, RSA PKCS #1 v1.5 and PSS), key agreement (X25519, P-256 ECDH), PEM/DER key formats, and a secure random source.

## Security status

This code has not been audited. What it does to earn trust:

- **Test vectors.** Every algorithm is checked against its RFC's or standard's own vectors, and against OpenSSL output where no official vector covers a case.
- **Constant-time secrets.** Code that touches secret keys (Ed25519, ECDSA P-256 and RSA signing, X25519, P-256 ECDH, the AEAD ciphers, tag and MAC comparison) selects by mask and never branches or indexes memory on secret values. AES is bitsliced, so it has no lookup tables. P-256 uses complete addition formulas, which have no special cases to branch on. P-256 and RSA private-key arithmetic is Montgomery arithmetic on fixed-width limbs (`crypto.modular`), with exponents and scalars consumed in fixed windows whose table lookups go by mask. The sizes of an RSA key's modulus and primes are treated as public. This is constant-time *as written*: nothing verifies what the optimizer makes of it.
- **Variable-time only on public data.** RSA verification uses `bignum`, which is variable-time and only ever sees the public key and the signature.
- **RSA fault check.** Every RSA signature is verified against the public key before it is returned, so a miscomputed CRT half can't leak a prime. There is no blinding.
- **Strict parsing.** DER must be canonical, PEM must be exactly one block, signatures have one accepted encoding.

## Installation

```toml
[dependencies]
crypto = { path = "../../lang/crypto" }
```

## Conventions

- **The data being processed is positional; everything else is labeled.** `SHA256.hash(data)`, `PBKDF2[SHA256].deriveKey(password, salt: …)`, `ChaCha20Poly1305.seal(message, using: key)`.
- **Keys are passed as `using:`** in operations (`seal`, `open`, `authenticate`); initializers that hold a key take `key:`.
- **Byte inputs are `some Slice[UInt8]`**, so `Array[UInt8]` and `ArraySlice[UInt8]` both work. For a `String`, pass `s.bytes` (no copy). Values a type stores (`SymmetricKey(bytes:)`, `Salt(bytes:)`, …) take an `Array[UInt8]`.

## Modules

### `crypto.bytes` — typed byte values

Every byte-valued type here (`DigestOutput`, `AuthenticationCode`, `Signature`, `SymmetricKey`, `Nonce`, `XNonce`, `Salt`, `Token`, and the Ed25519 and X25519 keys) conforms to **ByteValue**. A conforming type declares `.bytes` and `init(bytes:)?` (a type that accepts any bytes declares a plain `init(bytes:)`), and gets:

- `.hexString` — lowercase hex
- `init(hex:)?` — accepts either case; null on bad hex or bytes invalid for the type
- `base64String(style: = .Standard)` — RFC 4648 base64; **Base64Style** is `.Standard` (padded; MIME, JSON, most APIs), `.StandardUnpadded` (PHC strings) or `.URLSafe` (`-_`, unpadded; tokens, URLs, JWT)
- `init(base64:)?` — accepts every style, padded or not; rejects malformed padding and non-canonical trailing bits
- constant-time `==`

Compare the typed values, not `.bytes` or `.hexString` — those comparisons are not timing-safe. `constantTimeEquals(a, b)` is there for raw arrays.

**RandomByteValue** (in `crypto.random`) adds generation to `SymmetricKey` (32 bytes), `Nonce` (12), `XNonce` (24), `Salt` (16), `Token` (32), `Ed25519PrivateKey` (32) and `X25519PrivateKey` (32): `T.random()` makes the type's default length, `T.random(count:)` returns null for a length the type rejects (anything but 12 for a `Nonce`, under 8 for a `Salt`). A conforming type only declares `static var randomCount`.

### `crypto.digest` — hash functions

- **Digest** - protocol: `static var digestSize`, `static var blockSize`, `init()`, `mutating func update[S](bytes: S) where S: Slice[UInt8]`, `func finalize() -> DigestOutput`
- **`H.hash(data) -> DigestOutput`** - one-shot hash, defined once on `Digest`, so generic code can call it too
- Conforming structs; each type's `digestSize` is exactly what it outputs, and every one works with `HMAC`, `HKDF` and `PBKDF2`:

  | Family | Types |
  |---|---|
  | SHA-2 | **SHA224**, **SHA256**, **SHA384**, **SHA512**, **SHA512_256** |
  | SHA-3 | **SHA3_224**, **SHA3_256**, **SHA3_384**, **SHA3_512** |
  | BLAKE | **BLAKE2b512**, **BLAKE2b256**, **BLAKE3** (plain 32-byte hash) |
  | Legacy | **SHA1** (WebSocket handshake, TOTP, git), **MD5** — not collision-resistant; never for signatures |
- **SHAKE128**, **SHAKE256** (FIPS 202) - extendable output, not a `Digest`: `update`, `finalize(outputLength:) -> DigestOutput?` (non-mutating; any length ≥ 1) and `static func hash(data, outputLength:)`. 128/256-bit security once the output is at least 32/64 bytes
- **BLAKE2b** - variable output length (1–64 bytes), not a `Digest`: `init(outputLength:)?` and `static func hash(data, outputLength:) -> DigestOutput?`, both null outside 1–64. Use `BLAKE2b512`/`BLAKE2b256` with HMAC, HKDF and PBKDF2
- **DigestOutput** - `.bytes`, plus `ByteValue` (hex, constant-time `==`); `Hashable`

```kestrel
import crypto.digest.(SHA256)

// One-shot
let hex = SHA256.hash(data).hexString;

// Incremental
var hasher = SHA256();
hasher.update(part1);
hasher.update(part2);
let output = hasher.finalize();
```

### `crypto.key` — key material

- **SymmetricKey** - `init(bytes: Array[UInt8])`, `.bytes`, `.count`, plus `ByteValue`. Deliberately not `Hashable` or formattable, so keys don't land in dictionaries or logs by accident.

### `crypto.mac` — message authentication

- **HMAC[H]** (RFC 2104), generic over any `Digest` - `init(key: SymmetricKey)`, `update(bytes:)`, `finalize() -> AuthenticationCode`, one-shot `static func authenticate(message, using: key)`
- **AuthenticationCode** - `.bytes`, plus `ByteValue`; `Hashable`. Verify a received tag with `AuthenticationCode(hex: received) == tag`

```kestrel
import crypto.mac.(HMAC)
import crypto.digest.(SHA256)

let tag = HMAC[SHA256].authenticate(data, using: key);
if tag == expected { /* verified, constant-time */ }
```

### `crypto.kdf` — key derivation

- **HKDF[H]** (RFC 5869) - `deriveKey(from: sharedSecret, length:, salt: = [], info: = [])` turns a key-agreement result into a key. Also `static func extract(ikm, salt: = []) -> SymmetricKey`, `static func expand(prk, length:, info: = []) -> SymmetricKey throws CryptoError`, combined `static func deriveKey(ikm, length:, salt: = [], info: = []) -> SymmetricKey throws CryptoError`. `salt` and `info` default to empty (an empty salt means a digest-length run of zeros, per the RFC). Throws `.InvalidLength` for a negative length or one over 255 × digest size
- **Salt** - at least 8 bytes; `init(bytes:)?`, plus `ByteValue`; `Hashable`
- **Argon2id** (RFC 9106) - `static func deriveKey(password, salt:memory:iterations:parallelism:length:) -> SymmetricKey throws CryptoError`; memory in KiB
- **Scrypt** (RFC 7914) - `static func deriveKey(password, salt:logN:blockSize:parallelism:length:) -> SymmetricKey throws CryptoError`
- **PBKDF2[H]** (RFC 8018) - `static func deriveKey(password, salt:iterations:length:) -> SymmetricKey throws CryptoError`. Throws `.InvalidIterationCount` below 1 iteration and `.InvalidLength` for a negative length

```kestrel
let key = try PBKDF2[SHA256].deriveKey(
    password.bytes,
    salt: salt,
    iterations: 100000,
    length: 32
);
```

### `crypto.aead` — authenticated encryption

- **AEAD** - protocol every cipher conforms to: `type Nonce`, `static var keySize`, and the primitives `encrypt`/`decrypt`. On top of them, defined once:
  - `A.seal(message, using: key, authenticating: aad = []) -> SealedBox[A] throws CryptoError` draws a fresh random nonce
  - `A.seal(message, using: key, nonce:, authenticating: aad = [])` takes the nonce, for protocols that dictate it
  - `A.open(box, using: key, authenticating: aad = []) -> Array[UInt8] throws CryptoError`
  - `aad` is authenticated but not encrypted, and `open` must be given the same bytes. Both throw `.InvalidKeySize` unless the key is `A.keySize` bytes; `open` throws `.AuthenticationFailure` on any mismatch
- Ciphers, all with a 16-byte tag:

  | Cipher | Key | Nonce | Use it when |
  |---|---|---|---|
  | **XChaCha20Poly1305** | 32 | `XNonce` (24) | nothing dictates a cipher: random nonces never run out |
  | **ChaCha20Poly1305** (RFC 8439) | 32 | `Nonce` (12) | a protocol specifies it (TLS, WireGuard, SSH) |
  | **AES128GCM**, **AES192GCM**, **AES256GCM** (SP 800-38D) | 16 / 24 / 32 | `Nonce` (12) | a format requires AES-GCM (JWE, Web Crypto, KMS) |

  AES-GCM here is constant-time software, about 3 MB/s against about 45 MB/s for the ChaCha ciphers (`-O 2`), and a repeated nonce under GCM gives away its authentication key.
- **Nonce** (12 bytes), **XNonce** (24 bytes) - `init(bytes:)?` validates length, plus `ByteValue`. Random 12-byte nonces are safe for about 2^32 messages per key
- **SealedBox[A]** - read-only `nonce`/`ciphertext`/`tag`; `init(nonce:ciphertext:tag:)?` (null unless the tag is 16 bytes), `.combined` serialization (nonce ‖ ciphertext ‖ tag) and `init(combined:)?`. The cipher is part of the type, so a box can't be opened with the wrong one

```kestrel
let sealed = try XChaCha20Poly1305.seal(plaintext, using: key);
let plaintext = try XChaCha20Poly1305.open(sealed, using: key);

// Store or send, then rebuild
let wire = sealed.combined;
guard let some box = SealedBox[XChaCha20Poly1305](combined: wire) else { return; }
```

### `crypto.signature` — digital signatures

- **VerifyingKey** - protocol: `func isValidSignature(signature, for: message) -> Bool`. No associated types, so `any VerifyingKey` works and a key set can mix algorithms. A malformed signature is just invalid
- **SigningKey** - protocol: `type PublicKey: VerifyingKey`, `var publicKey`, `func signature(for: message) -> Signature`
- **Signature** - the bytes of any signature, plus `ByteValue`; `Hashable`. Fixed-size forms: 64 bytes for Ed25519 and ECDSA P-256 (`r ‖ s`, as JWT uses), the modulus length for RSA. `init(ecdsaDERRepresentation:)?` and `.ecdsaDERRepresentation` convert ECDSA signatures from and to the DER form X.509 and OpenSSL use
- Every verifying key is bound to one algorithm, hash and padding included, so a key loaded for one scheme can't be made to verify another:

  | JWT `alg` | Key |
  |---|---|
  | EdDSA | **Ed25519PublicKey** (sign with **Ed25519PrivateKey**) |
  | RS256 / RS384 / RS512 | **RSAPKCS1VerifyingKey[SHA256]** / `[SHA384]` / `[SHA512]` (sign with **RSAPKCS1SigningKey[H]**) |
  | PS256 / PS384 / PS512 | **RSAPSSVerifyingKey[SHA256]** / `[SHA384]` / `[SHA512]` (sign with **RSAPSSSigningKey[H]**) |
  | ES256 | **ECDSAVerifyingKey[SHA256]** (sign with **ECDSASigningKey[SHA256]**) |

- **Ed25519PrivateKey** (RFC 8032) - a 32-byte seed: `random()`, `init(bytes:)?`, `.publicKey`, `signature(for:)` (deterministic). `ByteValue`, but not `Hashable` or formattable
- **Ed25519PublicKey** - 32 bytes; `init(bytes:)?` is null unless they are a canonical point on the curve. Verification requires a canonical `S` and compares `R` encoded, so each signature has one accepted form
- **RSAPublicKey** - `init(modulus:, exponent:) throws` from big-endian bytes (JWK `n`, `e`), `.modulus`, `.exponent`, `.bitCount`. At least 2048 bits. Wrap it to verify: `RSAPKCS1VerifyingKey[H](key:)` (H is SHA-224/256/384/512) or `RSAPSSVerifyingKey[H](key:, saltLength: = H.digestSize)`
- **RSAPrivateKey** - a two-prime key of at least 2048 bits, loaded from PEM or DER (PKCS #8, or PKCS #1 `RSA PRIVATE KEY`) or from JWK's eight integers with `init(modulus:, exponent:, privateExponent:, prime1:, prime2:, exponent1:, exponent2:, coefficient:) throws`. Loading checks that the parts are consistent and throws `.InvalidKey` if not. `.publicKey`, `.bitCount`. There is no key generation: make keys with `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048`. Wrap it to sign: `RSAPKCS1SigningKey[H](key:)` (deterministic) or `RSAPSSSigningKey[H](key:, saltLength: = H.digestSize)` (a fresh random salt per signature). About 3 ms per signature at 2048 bits and 11 ms at 3072 (`-O 2`), against well under 1 ms to verify
- **ECDSAVerifyingKey[H]**, **ECDSASigningKey[H]** (FIPS 186-4) - a `P256PublicKey` or `P256PrivateKey` (from `crypto.p256`) bound to a hash: `init(key:)`, `.key`. Signing is deterministic (RFC 6979): the nonce comes from the key and the message, so there is no random nonce to repeat or bias. `s` is not normalized to the low half, and verification accepts both halves, as the standard says. About 0.3 ms to sign and 0.5 ms to verify at `-O 2`
- **PKCS1Digest** (in `crypto.digest`) - the hashes PKCS #1 v1.5 can name; only SHA-2 conforms

```kestrel
import crypto.signature.(Ed25519PrivateKey, Signature, VerifyingKey, RSAPublicKey, RSAPKCS1VerifyingKey, ECDSASigningKey)
import crypto.p256.(P256PrivateKey)
import crypto.digest.(SHA256)

let key = Ed25519PrivateKey.random();
let signature = key.signature(for: message);
if key.publicKey.isValidSignature(signature, for: message) { /* verified */ }

// Verifying a token signed elsewhere with RS256
let rsa = try RSAPublicKey(pemRepresentation: pem);
let verifier: any VerifyingKey = RSAPKCS1VerifyingKey[SHA256](key: rsa);
let ok = verifier.isValidSignature(Signature(bytes: signatureBytes), for: signingInput);

// Signing with ES256
let es256 = ECDSASigningKey[SHA256](key: try P256PrivateKey(pemRepresentation: privatePEM));
let tokenSignature = es256.signature(for: signingInput);   // 64 bytes, r ‖ s
```

### `crypto.p256` — NIST P-256 keys

- **P256PrivateKey** - a scalar in [1, n-1] as 32 big-endian bytes (JWK `d`): `random()`, `init(bytes:)?`, `.publicKey`. `ByteValue`, but not `Hashable` or formattable. It is a `KeyAgreementKey`: `sharedSecret(with: peerPublicKey)` is ECDH, the x coordinate of the shared point. To sign, wrap it in `ECDSASigningKey[H]`. PEM and DER are PKCS #8 (`PRIVATE KEY`), byte for byte what OpenSSL writes; `EC PRIVATE KEY` PEM is accepted too, and `init(sec1Representation:) throws` / `.sec1Representation` handle that bare SEC 1 form
- **P256PublicKey** - `init(x:, y:) throws` from 32-byte coordinates (JWK `x`, `y`), `init(x963Representation:) throws` from `04 ‖ x ‖ y`; throws `.InvalidKey` for a point off the curve. `.x`, `.y`, `.x963Representation`; `Hashable`. To verify, wrap it in `ECDSAVerifyingKey[H]`

```kestrel
import crypto.p256.(P256PrivateKey)

let mine = P256PrivateKey.random();
send(mine.publicKey.x963Representation);
let secret = try mine.sharedSecret(with: theirPublicKey);
let sessionKey = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: context);
```

### `crypto.agreement` — key agreement

- **KeyAgreementKey** - protocol: `type PublicKey`, `var publicKey`, `func sharedSecret(with: peer) -> SharedSecret throws CryptoError`
- **X25519PrivateKey**, **X25519PublicKey** (RFC 7748) - 32 bytes each; `random()`, `init(bytes:)?`, `ByteValue`. `sharedSecret(with:)` throws `.InvalidKey` for the all-zero result a low-order peer key forces
- **SharedSecret** - what both sides computed. It is not a key: derive one with `HKDF[H].deriveKey(from: secret, length:, salt:, info:)`. It has no `bytes` or formatting; `unsafeRawBytes` is there for standards that prescribe another KDF. Constant-time `==`

```kestrel
import crypto.agreement.(X25519PrivateKey)
import crypto.kdf.(HKDF)
import crypto.digest.(SHA256)

let mine = X25519PrivateKey.random();
send(mine.publicKey.bytes);
let secret = try mine.sharedSecret(with: theirPublicKey);
let key = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: "chat v1".asByteSlice());
```

### `crypto.der`, `crypto.pem` — key formats

- **DERRepresentable** - protocol on every asymmetric key: `init(derRepresentation:) throws`, `.derRepresentation`, `init(pemRepresentation:) throws`, `.pemRepresentation`. Public keys are X.509 SubjectPublicKeyInfo (`PUBLIC KEY`), private keys PKCS #8 (`PRIVATE KEY`), which is what `openssl genpkey` and `openssl pkey -pubout` write. `RSAPublicKey` also reads the older `RSA PUBLIC KEY`, `RSAPrivateKey` the older `RSA PRIVATE KEY`, and `P256PrivateKey` the older `EC PRIVATE KEY`. A key of another algorithm throws `.UnsupportedAlgorithm`
- **PEMDocument** - one PEM block (RFC 7468): `init(parsing:) throws`, `init(label:bytes:)`, `.label`, `.bytes`, `.text`. Strict: one block, matching labels, standard base64, no encrypted-PEM headers
- **DERReader**, **DER** - a strict DER reader (`readSequence`, `readUnsignedInteger`, `readObjectIdentifier`, `readBitString`, `readOctetString`, `finish`, …) and element builders, for formats this package doesn't model. Non-canonical DER throws `.InvalidEncoding`
- JWK is JSON, so it lives with the JSON packages; the `modulus:exponent:` and `x:y:` initializers above take JWK's fields directly

### `crypto.password` — password hashing

- **PasswordHash** - a salted hash carrying its scheme and costs. `static func hash(password)` uses `PasswordScheme.recommended` (Argon2id, 19 MiB, 2 passes — about 0.13 s at `-O1`); `hash(password, with: scheme) throws CryptoError` picks another. `verify(password) -> Bool` (constant-time compare), `.scheme`, `needsRehash(for: = .recommended)`, and `.encoded` / `init(encoded:)?` for storage
- **PasswordScheme** - `.Argon2id(memory:iterations:parallelism:)`, `.Scrypt(logN:blockSize:parallelism:)`, `.PBKDF2(iterations:)` (HMAC-SHA256), `.Bcrypt(cost:)`. bcrypt reads only 72 bytes of password, so hashing a longer one throws `.InvalidLength` (and one containing NUL throws `.InvalidParameter`); verifying existing bcrypt hashes follows the usual truncation
- `.encoded` is each scheme's standard string, so hashes move between libraries:

  | Scheme | Format | Checked against |
  |---|---|---|
  | Argon2id | `$argon2id$v=19$m=…,t=…,p=…$<salt>$<key>` | OpenSSL |
  | scrypt | `$scrypt$ln=…,r=…,p=…$<salt>$<key>` | Python `hashlib` |
  | PBKDF2 | `$pbkdf2-sha256$i=…,l=…$<salt>$<key>` (Rust `password-hash` layout) | Python `hashlib` |
  | bcrypt | `$2b$NN$<salt><key>`; parses `$2a$`/`$2y$` too | `htpasswd` |

  PHC fields are unpadded base64. passlib's `$pbkdf2-sha256$` variant is not supported.

```kestrel
import crypto.password.(PasswordHash)

let stored = PasswordHash.hash(password);
save(stored.encoded);

guard let some stored = PasswordHash(encoded: row) else { return false; }
guard stored.verify(attempt) else { return false; }
if stored.needsRehash() { save(PasswordHash.hash(attempt).encoded); }
```

### `crypto.error` — errors

- **CryptoError** - `.AuthenticationFailure`, `.InvalidKeySize`, `.InvalidLength`, `.InvalidIterationCount`, `.InvalidParameter`, `.InvalidEncoding` (malformed DER, PEM or key bytes), `.UnsupportedAlgorithm` (a key for another algorithm or curve), `.InvalidKey` (well-formed but unusable: off the curve, too small, low-order)

### `crypto.random` — secure randomness

- **SecureRandom** - `RandomNumberGenerator` backed by the OS (`arc4random_buf`); `nextUInt64()`
- **Token** - random token for sessions, API keys, reset links; `init(bytes:)`, plus `ByteValue`; `Hashable`
- **randomBytes(count: Int64) -> Array[UInt8]**

## Testing

`lang/crypto/tests/run.sh [path/to/kestrel] [opt-level]` builds and runs seven check programs against the in-repo compiler (`-O 1` by default) and fails if any check fails:

- `core.ks`: the core API (SHA-2, MD5, BLAKE2b, HMAC, HKDF, PBKDF2, ChaCha20-Poly1305, hex/base64, defaults)
- `digests.ks`: every digest across lengths that straddle block boundaries
- `passwords.ks`: Argon2id, scrypt, bcrypt and `PasswordHash` encoding
- `publickey.ks`: Ed25519, X25519, ECDSA P-256 signing and verification, P-256 ECDH, RSA verification, DER and PEM, including forged and malformed inputs
- `aead.ks`: AES-GCM at every key size, XChaCha20-Poly1305, and the `AEAD` protocol across all five ciphers
- `modular.ks`: the constant-time arithmetic under P-256: Montgomery multiplication, the field, the point formulas at their edge cases, scalars mod n
- `rsa.ks`: RSA signing at 2048, 2050, 2056 and 3072 bits, byte for byte against OpenSSL for PKCS #1 v1.5 and against fixed-salt vectors for PSS, plus private key formats and inconsistent keys

Expected values come from the RFCs (8032, 7748, 6979, 5903, 8439), FIPS 197, the GCM specification, Python `hashlib`/`hmac`, OpenSSL, `htpasswd` and the BLAKE3 C reference.
