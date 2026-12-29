# Crypto

Cryptographic primitives for Kestrel, implemented in pure Kestrel: hash functions, HMAC, key derivation, password hashing, authenticated encryption (also of streams), hybrid public key encryption (HPKE), signatures (Ed25519, ECDSA, RSA, ML-DSA), key agreement (X25519, ECDH), post-quantum key exchange (X-Wing, ML-KEM), RSA encryption, PEM and DER key formats, and a secure random source.

Built on it: [`jwt`](../jwt) for signed tokens and [`otp`](../otp) for the codes of authenticator apps.

## Security status

This code has not been audited. What it does to earn trust:

- **Test vectors.** Every algorithm is checked against its RFC's or standard's own vectors, and against OpenSSL output where no official vector covers a case.
- **Constant-time secrets.** Code that touches secret keys selects by mask and never branches or indexes memory on secret values. That covers signing, decryption and key generation, key agreement, the AEAD ciphers, tag and MAC comparison, and the hex and base64 of secret values. AES uses the CPU's instructions, and is bitsliced without them, so it has no lookup tables. The NIST curves use complete addition formulas, which have no special cases to branch on. The sizes of an RSA key's modulus and primes are treated as public. This is constant-time *as written*: nothing verifies what the optimizer makes of it.
- **No general big integers.** RSA and the NIST curves run on fixed-width limbs in Montgomery form (`crypto.modular`). `bignum.BigInt` is variable-time and isn't used here; don't build cryptography on it.
- **Wiping.** `SymmetricKey`, `SharedSecret` and private keys overwrite their bytes when the last copy is dropped. Arrays you read out of them (`.bytes`, a PEM string), and what passed through while a key was parsed or generated, are ordinary memory.
- **RSA checks.** Loading a key checks both primes and every relation between its parts. Every private operation is verified against the public key before it is returned, so a miscomputed CRT half can't leak a prime. There is no blinding.
- **Bounded costs.** Encrypted keys and stored password hashes name their own cost parameters. Ones that would take about a minute or 1 GiB of memory are refused.
- **Strict parsing.** DER must be canonical, PEM must be exactly one block, signatures have one accepted encoding.

## Installation

```toml
[dependencies]
crypto = { path = "../../lang/crypto" }
```

## Conventions

- **The data being processed is positional; everything else is labeled.** `SHA256.hash(data)`, `PBKDF2[SHA256].deriveKey(password, salt: …)`, `ChaCha20Poly1305.seal(message, using: key)`.
- **Keys are passed as `using:`** in operations (`seal`, `open`, `authenticate`); initializers that hold a key take `key:`.
- **Byte inputs are `&Slice[UInt8]`**, so arrays and slices of them both work. For a `String`, pass `s.bytes` (no copy).
- **`any` keys and typed keys.** Every key type is bound to its algorithm. `AnyPrivateKey` and `AnyPublicKey` read a file whose algorithm you don't know yet.

## Modules

### `crypto.bytes` — typed byte values

Every byte-valued type here (`DigestOutput`, `AuthenticationCode`, `Signature`, `SymmetricKey`, `Nonce`, `XNonce`, `Salt`, `Token`, the Ed25519 and X25519 keys, and the private keys of the NIST curves) conforms to **ByteValue**. A conforming type declares `.bytes` and `init(bytes:)?` (a type that accepts any bytes declares a plain `init(bytes:)`), and gets:

- `.hexString` — lowercase hex
- `init(hex:)?` — accepts either case; null on bad hex or bytes invalid for the type
- `base64String(style: = .Standard)` — RFC 4648 base64; **Base64Style** is `.Standard` (padded; MIME, JSON, most APIs), `.StandardUnpadded` (PHC strings) or `.URLSafe` (`-_`, unpadded; tokens, URLs, JWT)
- `init(base64:)?` — accepts every style, padded or not; rejects malformed padding and non-canonical trailing bits
- constant-time `==`

Compare the typed values, not `.bytes` or `.hexString` — those comparisons are not timing-safe. `constantTimeEquals(a, b)` is there for raw arrays.

**RandomlyGenerated** (in `crypto.random`) is `T.random()`, on every key, nonce, `Salt` and `Token`. `SymmetricKey` (32 bytes unless you pass a count), `Salt` (16) and `Token` (32) also have `random(count:)`, which returns null for a length the type rejects.

### `crypto.digest` — hash functions

- **Digest** - protocol: `static var digestSize`, `static var blockSize`, `init()`, `mutating func update(bytes: &Slice[UInt8])`, `func finalize() -> DigestOutput`
- **`H.hash(data) -> DigestOutput`** - one-shot hash, defined once on `Digest`, so generic code can call it too
- Conforming structs; each type's `digestSize` is exactly what it outputs, and every one works with `HMAC`, `HKDF` and `PBKDF2`:

  | Family | Types |
  |---|---|
  | SHA-2 | **SHA224**, **SHA256**, **SHA384**, **SHA512**, **SHA512_256** |
  | SHA-3 | **SHA3_224**, **SHA3_256**, **SHA3_384**, **SHA3_512** |
  | BLAKE | **BLAKE2b512**, **BLAKE2b256**, **BLAKE3** (plain 32-byte hash) |
  | Legacy | **SHA1** (WebSocket handshake, TOTP, git), **MD5** — not collision-resistant; never for signatures |
- **`H.hash(contentsOf: reader)`**, **`H.hash(contentsOfFile: path)`** - hash a stream or a file of any size. `update(contentsOf: reader)` does it as part of a longer hash, and `HMAC` has it too
- **SHAKE128**, **SHAKE256** (FIPS 202) - extendable output, not a `Digest`: `update`, `finalize(outputLength:) -> DigestOutput?` (non-mutating; any length ≥ 1) and `static func hash(data, outputLength:)`. 128/256-bit security once the output is at least 32/64 bytes
- **BLAKE2b** - variable output length (1–64 bytes), not a `Digest`: `init(outputLength:)?` and `static func hash(data, outputLength:) -> DigestOutput?`, both null outside 1–64. Use `BLAKE2b512`/`BLAKE2b256` with HMAC, HKDF and PBKDF2
- **SignatureDigest** marks the digests that are safe to sign with (not SHA-1 or MD5), **PKCS1Digest** those that PKCS #1 v1.5 can name (SHA-2 only)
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

- **SymmetricKey** - `init(bytes:)`, `.bytes`, `.count`, plus `ByteValue`. Deliberately not `Hashable` or formattable, so keys don't land in dictionaries or logs by accident.

- **AnyPrivateKey**, **AnyPublicKey** - an enum over `RSA`, `P256`, `P384`, `P521`, `Ed25519`, `X25519`, `XWing`, `MLKEM768`, `MLKEM1024`, `MLDSA44`, `MLDSA65` and `MLDSA87`, for a PEM or DER file of unknown algorithm

```kestrel
match try AnyPrivateKey(pemRepresentation: pem) {
    .Ed25519(key) => sign(with: key),
    .P256(key) => sign(with: ECDSASigningKey[P256, SHA256](key: key)),
    _ => { throw MyError.UnsupportedKey; }
}
```

### `crypto.mac` — message authentication

- **HMAC[H]** (RFC 2104), generic over any `Digest` - `init(key: SymmetricKey)`, `update(bytes:)`, `finalize() -> AuthenticationCode`, one-shot `static func authenticate(message, using: key)`
- **AuthenticationCode** - `.bytes`, plus `ByteValue`; `Hashable`. Check a received one with `isValidAuthenticationCode(code, for: message, using: key)`

```kestrel
import crypto.mac.(HMAC)
import crypto.digest.(SHA256)

let tag = HMAC[SHA256].authenticate(data, using: key);
if HMAC[SHA256].isValidAuthenticationCode(received, for: data, using: key) { /* verified, constant-time */ }
```

### `crypto.kdf` — key derivation

- **HKDF[H]** (RFC 5869) - `deriveKey(from: sharedSecret, length:, salt: = [], info: = [])` turns a key-agreement result into a key. Also `extract(ikm, salt: = []) -> SymmetricKey`, `expand(prk, length:, info: = []) throws`, and `deriveKey(ikm, length:, salt: = [], info: = []) throws` for both at once. `salt` and `info` default to empty (an empty salt means a digest-length run of zeros, per the RFC). Throws `.InvalidLength` for a negative length or one over 255 × digest size
- **Salt** - at least 8 bytes; `init(bytes:)?`, plus `ByteValue`; `Hashable`
- **Argon2id** (RFC 9106) - `static func deriveKey(password, salt:memory:iterations:parallelism:length:) -> SymmetricKey throws CryptoError`; memory in KiB
- **Scrypt** (RFC 7914) - `static func deriveKey(password, salt:logN:blockSize:parallelism:length:) -> SymmetricKey throws CryptoError`
- **PBKDF2[H]** (RFC 8018) - `static func deriveKey(password, salt:iterations:length:) -> SymmetricKey throws CryptoError`. Throws `.InvalidIterationCount` below 1 iteration and `.InvalidLength` for a negative length

```kestrel
let key = try PBKDF2[SHA256].deriveKey(
    password.bytes,
    salt: salt.bytes,
    iterations: 600000,
    length: 32
);
```

### `crypto.aead` — authenticated encryption

- **AEAD** - protocol every cipher conforms to: `type Nonce`, `static var keySize`, and the primitives `encrypt`/`decrypt`. On top of them, defined once:
  - `A.seal(message, using: key, authenticating: aad = []) -> SealedBox[A] throws CryptoError` draws a fresh random nonce
  - `A.seal(message, using: key, nonce:, authenticating: aad = [])` takes the nonce, for protocols that dictate it
  - `A.open(box, using: key, authenticating: aad = []) -> Array[UInt8] throws CryptoError`
  - `aad` is authenticated but not encrypted, and `open` must be given the same bytes. Both throw `.InvalidKeySize` unless the key is `A.keySize` bytes (`A.randomKey()` makes one); `open` throws `.AuthenticationFailure` on any mismatch
- Ciphers, all with a 16-byte tag:

  | Cipher | Key | Nonce | Use it when |
  |---|---|---|---|
  | **XChaCha20Poly1305** | 32 | `XNonce` (24) | nothing dictates a cipher: random nonces never run out |
  | **ChaCha20Poly1305** (RFC 8439) | 32 | `Nonce` (12) | a protocol specifies it (TLS, WireGuard, SSH) |
  | **AES128GCM**, **AES192GCM**, **AES256GCM** (SP 800-38D) | 16 / 24 / 32 | `Nonce` (12) | a format requires AES-GCM (JWE, Web Crypto, KMS) |

  In an optimized build (`-O 1` and up) on a CPU with AES and carry-less multiply instructions, AES-GCM runs at about 700 MB/s, against about 45 MB/s for the ChaCha ciphers. Anywhere else it is constant-time software at about 4 MB/s. SHA-256 uses the CPU's instructions in the same way. Like the rest of an optimized build, the result needs a CPU like the one that built it. A repeated nonce under GCM gives away its authentication key.
- **Nonce** (12 bytes), **XNonce** (24 bytes) - `init(bytes:)?` validates length, plus `ByteValue`. Random 12-byte nonces are safe for about 2^32 messages per key
- **SealedBox[A]** - read-only `nonce`/`ciphertext`/`tag`; `init(nonce:ciphertext:tag:)?` (null unless the tag is 16 bytes), `.combined` serialization (nonce ‖ ciphertext ‖ tag) and `init(combined:)?`. The cipher is part of the type, so a box can't be opened with the wrong one

```kestrel
let sealed = try XChaCha20Poly1305.seal(plaintext, using: key);
let plaintext = try XChaCha20Poly1305.open(sealed, using: key);

// Store or send, then rebuild
let wire = sealed.combined;
guard let some box = SealedBox[XChaCha20Poly1305](combined: wire) else { return; }
```

- **AEADKeySet[A]** - several keys for one cipher, so that you can change the key and still open old data. `init(current:, older: = []) throws`, `seal(message, authenticating: aad = [])` with the current key, `open(sealed, authenticating: aad = [])` with whichever fits, `rotate(to:)` a new current key, `add(older:)`, `remove(key)`, and `isCurrent(sealed)`, which tells what to seal again before removing an old key

```kestrel
let keys = try AEADKeySet[XChaCha20Poly1305](current: key2026, older: [key2025]);
let sealed = try keys.seal(message);
let message = try keys.open(sealed);
```

- **SealingStream[A]**, **OpeningStream[A]** - for data that is too long to hold in memory: `init(key:, authenticating: aad = []) throws`, `update(bytes)`, `finish()`. The data is sealed in 64 KiB chunks, and the opening side refuses chunks that were reordered, repeated, dropped or cut off at the end. `update` only returns plaintext that has been authenticated, but only `finish` knows that the stream is complete. Any number of streams can share a key. A stream can't be copied, because two copies would reuse nonces

```kestrel
var stream = try SealingStream[ChaCha20Poly1305](key: key, authenticating: "backup.tar".bytes);
while let some piece = input.next() { output.write(try stream.update(piece)); }
output.write(try stream.finish());
```

### `crypto.hpke` — encrypting to a public key

- **HPKE[K, H, A]** (RFC 9180) - `seal(message, to: publicKey, info: = [], authenticating: = [])` and `open(sealed, with: privateKey, info: = [], authenticating: = [])`, both throwing. The type arguments are the recipient's key type (X-Wing, X25519, a NIST curve or ML-KEM), the hash (`SHA256`, `SHA384`, `SHA512`) and the cipher (`AES128GCM`, `AES256GCM`, `ChaCha20Poly1305`)
- **HPKESender**, **HPKERecipient** - several messages to one recipient, opened in the same order, and `exportSecret(context:, length:)`. Neither can be copied. `preSharedKey:` takes an **HPKEPreSharedKey**

It doesn't say who the sender is: anyone with the public key can encrypt to it. Authenticated mode and X448 are not supported.

With **XWingPrivateKey** a message recorded today stays unreadable for a quantum computer built later. That costs about 1,100 bytes per message over `X25519PrivateKey`.

```kestrel
import crypto.aead.(ChaCha20Poly1305)
import crypto.digest.(SHA256)
import crypto.hpke.(HPKE)
import crypto.kem.(XWingPrivateKey)

let sealed = try HPKE[XWingPrivateKey, SHA256, ChaCha20Poly1305].seal(message, to: theirKey, info: "mail v1".bytes);
let message = try HPKE[XWingPrivateKey, SHA256, ChaCha20Poly1305].open(sealed, with: myKey, info: "mail v1".bytes);
```

### `crypto.signature` — digital signatures

- **VerifyingKey** - protocol: `func isValidSignature(signature, for: message) -> Bool`. No associated types, so `any VerifyingKey` works and a key set can mix algorithms. A malformed signature is just invalid
- **SigningKey** - protocol: `type PublicKey: VerifyingKey`, `var publicKey`, `func signature(for: message) -> Signature`
- **Signature** - the bytes of any signature, plus `ByteValue`; `Hashable`. Fixed-size forms: 64 bytes for Ed25519, `r ‖ s` for ECDSA (64, 96 or 132 bytes, as JWT uses), the modulus length for RSA. `init(ecdsaDERRepresentation:, coordinateSize:)?` and `.ecdsaDERRepresentation` convert ECDSA signatures from and to the DER form X.509 and OpenSSL use
- Every verifying key is bound to one algorithm, hash and padding included, so a key loaded for one scheme can't be made to verify another:

  | JWT `alg` | Key |
  |---|---|
  | EdDSA | **Ed25519PublicKey** (sign with **Ed25519PrivateKey**) |
  | RS256 / RS384 / RS512 | **RSAPKCS1VerifyingKey[SHA256]** / `[SHA384]` / `[SHA512]` (sign with **RSAPKCS1SigningKey[H]**) |
  | PS256 / PS384 / PS512 | **RSAPSSVerifyingKey[SHA256]** / `[SHA384]` / `[SHA512]` (sign with **RSAPSSSigningKey[H]**) |
  | ES256 / ES384 / ES512 | **ECDSAVerifyingKey[P256, SHA256]** / `[P384, SHA384]` / `[P521, SHA512]` (sign with **ECDSASigningKey[C, H]**) |

```kestrel
import crypto.curve25519.(Ed25519PrivateKey)
import crypto.digest.(SHA256)
import crypto.ec.(ECDSASigningKey, ECPrivateKey, P256)
import crypto.rsa.(RSAPublicKey, RSAPKCS1VerifyingKey)
import crypto.signature.(Signature, VerifyingKey)

let key = Ed25519PrivateKey.random();
let signature = key.signature(for: message);
if key.publicKey.isValidSignature(signature, for: message) { /* verified */ }

// Verifying a signature made elsewhere with RS256
let rsa = try RSAPublicKey(pemRepresentation: pem);
let verifier: any VerifyingKey = RSAPKCS1VerifyingKey[SHA256](key: rsa);
let ok = verifier.isValidSignature(Signature(bytes: signatureBytes), for: signingInput);

// Signing with ES256
let es256 = ECDSASigningKey[P256, SHA256](key: try ECPrivateKey[P256](pemRepresentation: privatePEM));
let made = es256.signature(for: signingInput);   // 64 bytes, r ‖ s
```

### `crypto.curve25519` — Ed25519 and X25519

- **Ed25519PrivateKey** (RFC 8032) - a 32-byte seed: `random()`, `init(bytes:)?`, `.publicKey`, `signature(for:)` (deterministic). `ByteValue`, but not `Hashable` or formattable
- **Ed25519PublicKey** - 32 bytes; `init(bytes:)?` is null unless they are a canonical point on the curve. Verification requires a canonical `S` and compares `R` encoded, so each signature has one accepted form
- **X25519PrivateKey**, **X25519PublicKey** (RFC 7748) - 32 bytes each. `sharedSecret(with:)` throws `.InvalidKey` for the all-zero result a low-order peer key forces

### `crypto.ec` — the NIST curves

`C` is **P256**, **P384** or **P521**.

- **ECPrivateKey[C]** - a scalar in [1, n-1] as big-endian bytes (JWK `d`): `random()`, `init(bytes:)?`, `.publicKey`, and `sharedSecret(with:)`, which is ECDH. PEM and DER are PKCS #8, byte for byte what OpenSSL writes. `EC PRIVATE KEY` PEM is accepted too, and `init(sec1Representation:)` / `.sec1Representation` handle that bare SEC 1 form
- **ECPublicKey[C]** - `init(x:, y:) throws` (JWK `x`, `y`), `init(x963Representation:) throws` from `04 ‖ x ‖ y`; both throw `.InvalidKey` for a point off the curve. `Hashable`
- **ECDSASigningKey[C, H]**, **ECDSAVerifyingKey[C, H]** (FIPS 186-5) - a key bound to a hash. Signing is deterministic (RFC 6979): the nonce comes from the key and the message, so there is no random nonce to repeat or bias. `derSignature(for:)` and `isValidSignature(der:, for:)` use the DER form. `s` is not normalized to the low half, and verification accepts both halves, as the standard says

P-256 is much the fastest of the three. P-384 and P-521 are there for standards that ask for them.

### `crypto.rsa` — RSA

- **RSAPrivateKey** - `random(bitCount: = 3072)` generates a two-prime key, which takes seconds; `init(modulus:, exponent:, privateExponent:, prime1:, prime2:, exponent1:, exponent2:, coefficient:)` takes the fields of a JWK. PEM and DER are PKCS #8, or PKCS #1 (`RSA PRIVATE KEY`). Loading validates the key, which costs about ten signatures, so keep the loaded key
- **RSAPublicKey** - `init(modulus:, exponent:)`, `.modulus`, `.exponent`, `.bitCount`. 2048 to 16384 bits
- **RSAPKCS1SigningKey[H]** / **RSAPKCS1VerifyingKey[H]** (deterministic) and **RSAPSSSigningKey[H]** / **RSAPSSVerifyingKey[H]** (`saltLength:` defaults to the digest size, with a fresh salt for each signature)
- **RSAOAEPEncryptingKey[H]** / **RSAOAEPDecryptingKey[H]** - `encrypt(message, label: = [])` and `decrypt(ciphertext, label: = [])`, for messages up to `maximumMessageCount`. For new designs prefer HPKE. PKCS #1 v1.5 encryption is left out on purpose: it is what Bleichenbacher's attack breaks

About 3 ms per signature at 2048 bits and 11 ms at 3072 (`-O 2`), against well under 1 ms to verify.

### `crypto.agreement` — key agreement

- **KeyAgreementKey** - protocol: `type PublicKey: KeyAgreementPublicKey`, `var publicKey`, `func sharedSecret(with: peer) -> SharedSecret throws CryptoError`. X25519 and the NIST curves conform, so a protocol can be generic over the curve
- **KeyAgreementPublicKey** - `init(wireBytes:) throws` and `.wireBytes`, the form a key is sent in
- **SharedSecret** - what both sides computed. It is not a key: derive one with `HKDF[H].deriveKey(from: secret, length:, salt:, info:)`. It has no `bytes` or formatting; `unsafeRawBytes` is there for standards that prescribe another KDF. Constant-time `==`

```kestrel
import crypto.curve25519.(X25519PrivateKey)
import crypto.kdf.(HKDF)
import crypto.digest.(SHA256)

let mine = X25519PrivateKey.random();
send(mine.publicKey.wireBytes);
let secret = try mine.sharedSecret(with: theirPublicKey);
let key = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: "chat v1".bytes);
```

### `crypto.kem`, `crypto.mlkem` — post-quantum key exchange

- **KEMKey** - protocol: `type PublicKey: KEMPublicKey`, `var publicKey`, `func decapsulate(ciphertext) -> SymmetricKey throws CryptoError`. An altered ciphertext gives another key rather than an error
- **KEMPublicKey** - `encapsulate() -> EncapsulatedKey throws CryptoError` makes a fresh key and encrypts it: `.sharedKey` and `.ciphertext`. `init(wireBytes:) throws` and `.wireBytes`
- **XWingPrivateKey**, **XWingPublicKey** (draft-connolly-cfrg-xwing-kem) - ML-KEM-768 and X25519 combined, safe as long as one of them is. The one to use when nothing prescribes another. A 32-byte seed, 1,216-byte public keys, 1,120-byte ciphertexts
- **MLKEMPrivateKey[P]**, **MLKEMPublicKey[P]** (FIPS 203) - `P` is **MLKEM768** or **MLKEM1024**. A key is its 64-byte seed; files that hold only the expanded key are refused with `.UnsupportedAlgorithm`

```kestrel
import crypto.kem.(XWingPrivateKey, XWingPublicKey)

let mine = XWingPrivateKey.random();
send(mine.publicKey.wireBytes);
let made = try theirPublicKey.encapsulate();   // send made.ciphertext, use made.sharedKey
let key = try mine.decapsulate(receive());
```

### `crypto.mldsa` — post-quantum signatures

- **MLDSAPrivateKey[P]**, **MLDSAPublicKey[P]** (FIPS 204) - `P` is **MLDSA44**, **MLDSA65** (the usual choice) or **MLDSA87**. A key is its 32-byte seed. They are a `SigningKey` and a `VerifyingKey`; `signature(for:, context:) throws` and `isValidSignature(_, for:, context:)` also bind a signature to a named use

Public keys take 1,312 to 2,592 bytes and signatures 2,420 to 4,627, against 32 and 64 for Ed25519. The variant that signs a hash (HashML-DSA) is not supported.

### `crypto.der`, `crypto.pem` — key formats

- **DERRepresentable** - protocol on every asymmetric key: `init(derRepresentation:) throws`, `.derRepresentation`, `init(pemRepresentation:) throws`, `.pemRepresentation`. Public keys are X.509 SubjectPublicKeyInfo (`PUBLIC KEY`), private keys PKCS #8 (`PRIVATE KEY`), which is what `openssl genpkey` and `openssl pkey -pubout` write. `RSAPublicKey` also reads the older `RSA PUBLIC KEY`, `RSAPrivateKey` the older `RSA PRIVATE KEY`, and `ECPrivateKey` the older `EC PRIVATE KEY`. A key of another algorithm throws `.UnsupportedAlgorithm`
- **PrivateKeyRepresentable** - private keys, which can also be encrypted with a password: `encryptedPEMRepresentation(password:, iterations: = 600000) throws` writes `ENCRYPTED PRIVATE KEY` (PBES2, AES-256), and `init(pemRepresentation:, password:) throws` reads it, including the PBKDF2 and scrypt forms that OpenSSL writes. A key without encryption loads as well. Costs are limited: 2 million iterations or 1 GiB
- **PEMDocument** - one PEM block (RFC 7468): `init(parsing:) throws`, `init(label:bytes:)`, `.label`, `.bytes`, `.text`; `PEMDocument.all(in:) throws` reads every block in a file. Strict: one block, matching labels, standard base64, no encrypted-PEM headers
- **DERReader**, **DER** - a strict DER reader (`readSequence`, `readUnsignedInteger`, `readObjectIdentifier`, `readBitString`, `readOctetString`, `readBoolean`, `finish`, …) and element builders, for formats this package doesn't model. X.509 certificates are in the [`x509`](../x509) package. Non-canonical DER throws `.InvalidEncoding`
- JWK is JSON, so it lives in the `jwt` package; the `modulus:exponent:` and `x:y:` initializers above take JWK's fields directly

### `crypto.password` — password hashing

- **PasswordHash** - a salted hash carrying its scheme and costs. `static func hash(password)` uses `PasswordScheme.recommended` (Argon2id, 19 MiB, 2 passes — about 0.13 s at `-O1`); `hash(password, with: scheme) throws CryptoError` picks another. `verify(password) -> Bool` (constant-time compare), `.scheme`, `needsRehash(for: = .recommended)`, and `.encoded` / `init(encoded:)?` for storage
- **PasswordScheme** - `.Argon2id(memory:iterations:parallelism:)`, `.Scrypt(logN:blockSize:parallelism:)`, `.PBKDF2(iterations:)` (HMAC-SHA256), `.Bcrypt(cost:)`. Costs that need more than 1 GiB or about a minute are refused, both when hashing and in `init(encoded:)?`. bcrypt reads only 72 bytes of password, so hashing a longer one throws `.InvalidLength` (and one containing NUL throws `.InvalidParameter`); verifying existing bcrypt hashes follows the usual truncation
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

- **PasswordBox** - encrypts data with a password: `seal(message, password:, authenticating: aad = [])` and `open(sealed, password:, authenticating: aad = [])`. Argon2id (64 MiB, 3 passes) and XChaCha20-Poly1305. `open` throws `.IncorrectPassword` for a wrong password. For data that only programs read, a random key is better

```kestrel
let sealed = try PasswordBox.seal(document, password: password);
let document = try PasswordBox.open(sealed, password: password);
```

### `crypto.error` — errors

- **CryptoError** - `.AuthenticationFailure`, `.InvalidKeySize`, `.InvalidLength`, `.InvalidIterationCount`, `.InvalidParameter`, `.InvalidEncoding` (malformed DER, PEM or key bytes), `.UnexpectedPEMLabel`, `.PasswordRequired` (the key is encrypted), `.IncorrectPassword`, `.UnsupportedAlgorithm` (a key for another algorithm or curve), `.InvalidKey` (well-formed but unusable: off the curve, too small, low-order)

### `crypto.random` — secure randomness

- **SecureRandom** - `RandomNumberGenerator` backed by the OS (`arc4random_buf`); `nextUInt64()`
- **Token** - random token for sessions, API keys, reset links; `init(bytes:)`, plus `ByteValue`; `Hashable`
- **randomBytes(count: Int64) -> Array[UInt8]**

## Testing

`lang/crypto/tests/run.sh [path/to/kestrel] [opt-level]` builds and runs the check programs against the in-repo compiler (`-O 1` by default) and fails if any check fails:

- `core.ks`: the core API (SHA-2, MD5, BLAKE2b, HMAC, HKDF, PBKDF2, ChaCha20-Poly1305, hex/base64, defaults)
- `digests.ks`: every digest across lengths that straddle block boundaries
- `passwords.ks`: Argon2id, scrypt, bcrypt and `PasswordHash` encoding
- `publickey.ks`: Ed25519, X25519, ECDSA and ECDH on P-256, RSA verification, DER and PEM, including forged and malformed inputs
- `aead.ks`: AES-GCM at every key size, XChaCha20-Poly1305, and the `AEAD` protocol across all five ciphers
- `modular.ks`: the constant-time arithmetic under P-256: Montgomery multiplication, the field, the point formulas at their edge cases, scalars mod n
- `rsa.ks`: RSA signing at 2048, 2050, 2056 and 3072 bits, byte for byte against OpenSSL for PKCS #1 v1.5 and against fixed-salt vectors for PSS, plus key generation, OAEP, private key formats and inconsistent keys
- `ec.ks`: P-384 and P-521 against OpenSSL and the vectors of RFC 6979 and RFC 5903
- `keys.ks`: encrypted private keys in the forms OpenSSL writes, `AnyPrivateKey` and `AnyPublicKey`
- `convenience.ks`: key sets, encryption with a password, hashing streams and files
- `hpke.ks`: the streaming AEAD, and HPKE against the vectors of RFC 9180
- `kem.ks`: ML-KEM against NIST's vectors, X-Wing against its draft's, and HPKE with both
- `mldsa.ks`: ML-DSA against NIST's vectors, and altered signatures

Expected values come from the RFCs (8032, 7748, 6979, 5903, 8439, 9180), FIPS 197, the GCM specification, Python `hashlib`/`hmac`, OpenSSL, `htpasswd` and the BLAKE3 C reference.
