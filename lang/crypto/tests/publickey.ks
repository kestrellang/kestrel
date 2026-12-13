// Known-answer and behavior checks for crypto's public-key API: Ed25519
// (RFC 8032), X25519 (RFC 7748), RSA PKCS #1 v1.5 and PSS verification,
// ECDSA P-256 signing and verification (RFC 6979 vectors), P-256 ECDH
// (RFC 5903), and the DER / PEM key formats.
// Vectors are the RFCs' own where one exists; the rest were produced by
// OpenSSL 3 through Python's `cryptography` package.

module crypto_tests_publickey

import crypto.signature.(Signature, VerifyingKey, SigningKey, Ed25519PrivateKey, Ed25519PublicKey)
import crypto.signature.(RSAPublicKey, RSAPKCS1VerifyingKey, RSAPSSVerifyingKey, ECDSAVerifyingKey, ECDSASigningKey)
import crypto.p256.(P256PublicKey, P256PrivateKey)
import crypto.agreement.(SharedSecret, KeyAgreementKey, X25519PrivateKey, X25519PublicKey)
import crypto.der.(DERRepresentable, DERReader, DER, DERTag)
import crypto.pem.(PEMDocument)
import crypto.digest.(Digest, DigestOutput, SHA1, SHA224, SHA256, SHA384, SHA512)
import crypto.kdf.(HKDF)
import crypto.error.(CryptoError)

func bytes(s: String) -> Array[UInt8] { s.toBytes() }
func hex(b: Array[UInt8]) -> String { DigestOutput(bytes: b).hexString }
func unhex(s: String) -> Array[UInt8] { DigestOutput(hex: s).expect("hex").bytes }
func sliceOf(s: &Slice[UInt8]) -> Array[UInt8] { var out: [UInt8] = []; out.append(contentsOf: s); out }

func pass(name: String) { print("PASS \(name)\n"); }
func failed(name: String) { print("FAIL \(name)\n"); }
func fail(name: String, error: CryptoError) { print("FAIL \(name)\n  error \(error)\n"); }
func check(name: String, got: String, want: String) {
    if got == want { pass(name); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func expect(name: String, got: Bool, want: Bool) {
    if got == want { pass(name); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func expectError(name: String, isError: Bool) {
    if isError { pass(name); } else { failed(name); }
}

/// Derives the public key, signs, compares with the expected signature,
/// and verifies it.
func ed25519Vector(name: String, secret: String, publicKey: String, message: String, signature: String) {
    let key = Ed25519PrivateKey(hex: secret).expect("secret");
    let m = unhex(message);
    check("ed25519 \(name) public key", key.publicKey.hexString, publicKey);
    let made = key.signature(for: m);
    check("ed25519 \(name) signature", made.hexString, signature);
    expect("ed25519 \(name) verifies", key.publicKey.isValidSignature(made, for: m), true);
}

func x25519Vector(name: String, scalar: String, u: String, want: String) {
    let key = X25519PrivateKey(hex: scalar).expect("scalar");
    let peer = X25519PublicKey(hex: u).expect("u");
    check("x25519 \(name)", hex(key.sharedSecret(with: peer).expect("x25519").unsafeRawBytes), want);
}

/// RFC 7748 §5.2: start with k = u = 9, then repeat k, u = X25519(k, u), k.
func x25519Iterated(name: String, count: Int64, want: String) {
    var k = unhex("0900000000000000000000000000000000000000000000000000000000000000");
    var u = k;
    for _ in 0..<count {
        let next = X25519PrivateKey(bytes: k).expect("k").sharedSecret(with: X25519PublicKey(bytes: u).expect("u")).expect("x").unsafeRawBytes;
        u = k;
        k = next;
    }
    check("x25519 \(name)", hex(k), want);
}

/// Verifies through the protocol existential, as a JWT key set would.
func verifyAny(key: any VerifyingKey, signature: Signature, message: Array[UInt8]) -> Bool {
    key.isValidSignature(signature, for: message)
}

/// Signs and verifies through the protocols only.
func roundTrip[K](key: K, message: Array[UInt8]) -> Bool where K: SigningKey {
    key.publicKey.isValidSignature(key.signature(for: message), for: message)
}

/// Signs deterministically, compares with the expected `r ‖ s`, and
/// verifies it.
func ecdsaVector[H](name: String, key: P256PrivateKey, message: String, signature: String) where H: Digest {
    let signer = ECDSASigningKey[H](key: key);
    let made = signer.signature(for: bytes(message));
    check("ecdsa \(name) signature", made.hexString, signature);
    expect("ecdsa \(name) verifies", signer.publicKey.isValidSignature(made, for: bytes(message)), true);
}

/// Agrees through the protocol only.
func agree[K](key: K, peer: K.PublicKey) -> String where K: KeyAgreementKey {
    match key.sharedSecret(with: peer) { .Ok(secret) => hex(secret.unsafeRawBytes), .Err(_) => "error" }
}

/// P-256 private keys: RFC 6979 signing, key formats, ECDH.
func p256PrivateKeyChecks() {
    let rfcKey = P256PrivateKey(hex: "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721").expect("rfc key");
    check("p256 public key from private", hex(rfcKey.publicKey.x963Representation), "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299");
    // RFC 6979 §A.2.5: deterministic signatures for the messages "sample" and "test"
    ecdsaVector[SHA1]("rfc6979 sha1 sample", rfcKey, "sample", "61340c88c3aaebeb4f6d667f672ca9759a6ccaa9fa8811313039ee4a35471d326d7f147dac089441bb2e2fe8f7a3fa264b9c475098fdcf6e00d7c996e1b8b7eb");
    ecdsaVector[SHA224]("rfc6979 sha224 sample", rfcKey, "sample", "53b2fff5d1752b2c689df257c04c40a587fababb3f6fc2702f1343af7ca9aa3fb9afb64fdc03dc1a131c7d2386d11e349f070aa432a4acc918bea988bf75c74c");
    ecdsaVector[SHA256]("rfc6979 sha256 sample", rfcKey, "sample", "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    ecdsaVector[SHA384]("rfc6979 sha384 sample", rfcKey, "sample", "0eafea039b20e9b42309fb1d89e213057cbf973dc0cfc8f129edddc800ef77194861f0491e6998b9455193e34e7b0d284ddd7149a74b95b9261f13abde940954");
    ecdsaVector[SHA512]("rfc6979 sha512 sample", rfcKey, "sample", "8496a60b5e9b47c825488827e0495b0e3fa109ec4568fd3f8d1097678eb97f002362ab1adbe2b8adf9cb9edab740ea6049c028114f2460f96554f61fae3302fe");
    ecdsaVector[SHA1]("rfc6979 sha1 test", rfcKey, "test", "0cbcc86fd6abd1d99e703e1ec50069ee5c0b4ba4b9ac60e409e8ec5910d81a8901b9d7b73dfaa60d5651ec4591a0136f87653e0fd780c3b1bc872ffdeae479b1");
    ecdsaVector[SHA224]("rfc6979 sha224 test", rfcKey, "test", "c37edb6f0ae79d47c3c27e962fa269bb4f441770357e114ee511f662ec34a692c820053a05791e521fcaad6042d40aea1d6b1a540138558f47d0719800e18f2d");
    ecdsaVector[SHA256]("rfc6979 sha256 test", rfcKey, "test", "f1abb023518351cd71d881567b1ea663ed3efcf6c5132b354f28d3b0b7d38367019f4113742a2b14bd25926b49c649155f267e60d3814b4c0cc84250e46f0083");
    ecdsaVector[SHA384]("rfc6979 sha384 test", rfcKey, "test", "83910e8b48bb0c74244ebdf7f07a1c5413d61472bd941ef3920e623fbccebeb68ddbec54cf8cd5874883841d712142a56a8d0f218f5003cb0296b6b509619f2c");
    ecdsaVector[SHA512]("rfc6979 sha512 test", rfcKey, "test", "461d93f31b6540894788fd206c07cfa0cc35f46fa3c91816fff1040ad1581a0439af9f15de0db8d97e72719c74820d304ce5226e32dedae67519e840d1194e55");
    let formatScalar = "e41c527cc8615eea35557bb9743776e3c965fa5bb079abcc70df46fc2a10c908";
    let formatX963 = "04a7d4031227540a29224e900fcd4ed59af884318eba7f232eeefe34a8be9b645b0afff4aed939b9abfb13bbea62002876e92655b14b73befe38ae825a264eb9a7";
    let pkcs8PEM = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg5BxSfMhhXuo1VXu5\ndDd248ll+luweavMcN9G/CoQyQihRANCAASn1AMSJ1QKKSJOkA/NTtWa+IQxjrp/\nIy7u/jSovptkWwr/9K7ZObmr+xO76mIAKHbpJlWxS3O+/jiuglomTrmn\n-----END PRIVATE KEY-----\n";
    let sec1PEM = "-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEIOQcUnzIYV7qNVV7uXQ3duPJZfpbsHmrzHDfRvwqEMkIoAoGCCqGSM49\nAwEHoUQDQgAEp9QDEidUCikiTpAPzU7VmviEMY66fyMu7v40qL6bZFsK//Su2Tm5\nq/sTu+piACh26SZVsUtzvv44roJaJk65pw==\n-----END EC PRIVATE KEY-----\n";
    let pkcs8DER = "308187020100301306072a8648ce3d020106082a8648ce3d030107046d306b0201010420e41c527cc8615eea35557bb9743776e3c965fa5bb079abcc70df46fc2a10c908a14403420004a7d4031227540a29224e900fcd4ed59af884318eba7f232eeefe34a8be9b645b0afff4aed939b9abfb13bbea62002876e92655b14b73befe38ae825a264eb9a7";
    let sec1DER = "30770201010420e41c527cc8615eea35557bb9743776e3c965fa5bb079abcc70df46fc2a10c908a00a06082a8648ce3d030107a14403420004a7d4031227540a29224e900fcd4ed59af884318eba7f232eeefe34a8be9b645b0afff4aed939b9abfb13bbea62002876e92655b14b73befe38ae825a264eb9a7";
    let sec1Minimal = "30250201010420e41c527cc8615eea35557bb9743776e3c965fa5bb079abcc70df46fc2a10c908";
    let sec1WrongPublic = "30770201010420e41c527cc8615eea35557bb9743776e3c965fa5bb079abcc70df46fc2a10c908a00a06082a8648ce3d030107a144034200046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5";
    let p384PKCS8 = "-----BEGIN PRIVATE KEY-----\nMIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDDJdR10bbR2eS23t7Nq\n5vOn4LO7Z7wmlNcLqJTfBKn0QkEAKb3hVZ94vzJn5UncUz6hZANiAARox0IymWyR\nxZwAyEV+LhQgM4IMIfyoUhTDabxzpq6aMu8qgdV1WwBeczOZwvcU3bWLAch/1mJe\nbMYXJJxojA6VMm30mZyBUIMgHyysn5VgiQXaDvmj0oBYtY7poZKvRvI=\n-----END PRIVATE KEY-----\n";
    let p384SEC1 = "-----BEGIN EC PRIVATE KEY-----\nMIGkAgEBBDDJdR10bbR2eS23t7Nq5vOn4LO7Z7wmlNcLqJTfBKn0QkEAKb3hVZ94\nvzJn5UncUz6gBwYFK4EEACKhZANiAARox0IymWyRxZwAyEV+LhQgM4IMIfyoUhTD\nabxzpq6aMu8qgdV1WwBeczOZwvcU3bWLAch/1mJebMYXJJxojA6VMm30mZyBUIMg\nHyysn5VgiQXaDvmj0oBYtY7poZKvRvI=\n-----END EC PRIVATE KEY-----\n";
    let peerScalar = "d15e4b135aebc1c56b95b0d10390414bfd29ddd2e623547ad8a434afa1f14e5b";
    let peerX963 = "04dc36360e535e294dde976357cee78534664d38ded8eda2ff892e67bbffccf5d3f0fdf7083c46632c8d97c6a72b75805fd295fdc2d298dbf947e62f00da945213";
    let ecdhShared = "1573be3e5d8500fa8845a24c4e63df9c5c49c4c551027c370f69a35a4612984b";
    let rfc5903Initiator = "c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433";
    let rfc5903ResponderX963 = "04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab";
    let rfc5903Shared = "d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de";
    let osslSignature = "b716bff92a69ed1a8351d2b1505829e0298b562bf0f5567ac13fcd4787172a1acbd31a77ffe53c0976ba898025a9983ed4e4cfaf882e81a7fd114d67a58fb280";
    let formatSignature = "17845077b9eb9b28c72b4b7a25f2d43c24ce9d0048c72235a7c9cbf0c5f33013f17780fe7a6388dd7f74ca357ac08ac1eaf630c2b6e4bd781ab4f24e9e531618";
    let formatSignatureDER = "3045022017845077b9eb9b28c72b4b7a25f2d43c24ce9d0048c72235a7c9cbf0c5f33013022100f17780fe7a6388dd7f74ca357ac08ac1eaf630c2b6e4bd781ab4f24e9e531618";
    let nMinusOnePublic = "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a";

    // Scalar range: [1, n-1]
    expect("p256 scalar 0 rejected", P256PrivateKey(hex: "0000000000000000000000000000000000000000000000000000000000000000").isSome, false);
    expect("p256 scalar n rejected", P256PrivateKey(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551").isSome, false);
    expect("p256 scalar n + 1 rejected", P256PrivateKey(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632552").isSome, false);
    expect("p256 scalar 2^256 - 1 rejected", P256PrivateKey(hex: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff").isSome, false);
    expect("p256 31-byte scalar rejected", P256PrivateKey(hex: "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f67").isSome, false);
    expect("p256 33-byte scalar rejected", P256PrivateKey(hex: "00c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721").isSome, false);
    check("p256 scalar 1 gives the generator", hex(P256PrivateKey(hex: "0000000000000000000000000000000000000000000000000000000000000001").expect("one").publicKey.x963Representation), "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5");
    check("p256 scalar n - 1 public key", hex(P256PrivateKey(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550").expect("n-1").publicKey.x963Representation), nMinusOnePublic);

    // Key formats, against OpenSSL's own encodings of the same key
    let formatKey = P256PrivateKey(hex: formatScalar).expect("format key");
    check("p256 format key public", hex(formatKey.publicKey.x963Representation), formatX963);
    check("p256 private key to PKCS #8 DER", hex(formatKey.derRepresentation), pkcs8DER);
    check("p256 private key to PKCS #8 PEM", formatKey.pemRepresentation, pkcs8PEM);
    check("p256 private key to SEC 1 DER", hex(formatKey.sec1Representation), sec1DER);
    check("p256 private key to SEC 1 PEM", PEMDocument(label: "EC PRIVATE KEY", bytes: formatKey.sec1Representation).text, sec1PEM);
    match P256PrivateKey(pemRepresentation: pkcs8PEM) { .Ok(k) => expect("p256 private key from PKCS #8 PEM", k == formatKey, true), .Err(e) => fail("p256 private key from PKCS #8 PEM", e) };
    match P256PrivateKey(pemRepresentation: sec1PEM) { .Ok(k) => expect("p256 private key from EC PRIVATE KEY PEM", k == formatKey, true), .Err(e) => fail("p256 private key from EC PRIVATE KEY PEM", e) };
    match P256PrivateKey(derRepresentation: unhex(pkcs8DER)) { .Ok(k) => expect("p256 private key from PKCS #8 DER", k == formatKey, true), .Err(e) => fail("p256 private key from PKCS #8 DER", e) };
    match P256PrivateKey(sec1Representation: unhex(sec1DER)) { .Ok(k) => expect("p256 private key from SEC 1 DER", k == formatKey, true), .Err(e) => fail("p256 private key from SEC 1 DER", e) };
    match P256PrivateKey(sec1Representation: unhex(sec1Minimal)) { .Ok(k) => expect("p256 SEC 1 without optional fields", k == formatKey, true), .Err(e) => fail("p256 SEC 1 without optional fields", e) };
    match P256PrivateKey(sec1Representation: unhex(sec1WrongPublic)) { .Err(.InvalidKey) => pass("p256 SEC 1 with another key's public point -> InvalidKey"), _ => failed("p256 SEC 1 with another key's public point") };
    match P256PrivateKey(sec1Representation: unhex(pkcs8DER)) { .Err(.InvalidEncoding) => pass("p256 PKCS #8 as SEC 1 -> InvalidEncoding"), _ => failed("p256 PKCS #8 as SEC 1") };
    match P256PrivateKey(derRepresentation: unhex(sec1DER)) { .Err(.InvalidEncoding) => pass("p256 SEC 1 as PKCS #8 -> InvalidEncoding"), _ => failed("p256 SEC 1 as PKCS #8") };
    match P256PrivateKey(pemRepresentation: p384PKCS8) { .Err(.UnsupportedAlgorithm) => pass("p384 PKCS #8 as p256 key -> UnsupportedAlgorithm"), _ => failed("p384 PKCS #8 as p256 key") };
    match P256PrivateKey(pemRepresentation: p384SEC1) { .Err(.InvalidEncoding) => pass("p384 SEC 1 as p256 key -> InvalidEncoding"), _ => failed("p384 SEC 1 as p256 key") };
    match P256PrivateKey(pemRepresentation: Ed25519PrivateKey.random().pemRepresentation) { .Err(.UnsupportedAlgorithm) => pass("ed25519 PKCS #8 as p256 key -> UnsupportedAlgorithm"), _ => failed("ed25519 PKCS #8 as p256 key") };
    match Ed25519PrivateKey(pemRepresentation: pkcs8PEM) { .Err(.UnsupportedAlgorithm) => pass("p256 PKCS #8 as ed25519 key -> UnsupportedAlgorithm"), _ => failed("p256 PKCS #8 as ed25519 key") };
    match P256PrivateKey(pemRepresentation: formatKey.publicKey.pemRepresentation) { .Err(.InvalidEncoding) => pass("p256 public PEM as private key -> InvalidEncoding"), _ => failed("p256 public PEM as private key") };
    match P256PrivateKey(derRepresentation: unhex(pkcs8DER + "00")) { .Err(.InvalidEncoding) => pass("p256 PKCS #8 with trailing byte -> InvalidEncoding"), _ => failed("p256 PKCS #8 with trailing byte") };

    // Signing: OpenSSL's signature verifies, ours matches RFC 6979 and
    // was checked by OpenSSL when the vector was made.
    let formatSigner = ECDSASigningKey[SHA256](key: formatKey);
    let osslMessage = bytes("signed by openssl");
    expect("ecdsa openssl signature under generated key", formatSigner.publicKey.isValidSignature(Signature(hex: osslSignature).expect("s"), for: osslMessage), true);
    check("ecdsa deterministic signature", formatSigner.signature(for: osslMessage).hexString, formatSignature);
    check("ecdsa signature as DER", hex(formatSigner.signature(for: osslMessage).ecdsaDERRepresentation.expect("der")), formatSignatureDER);
    expect("ecdsa signature under another key rejected", ECDSAVerifyingKey[SHA256](key: rfcKey.publicKey).isValidSignature(formatSigner.signature(for: osslMessage), for: osslMessage), false);
    expect("ecdsa empty message round trip", roundTrip(formatSigner, bytes("")), true);
    expect("ecdsa 1000-byte message round trip", roundTrip(ECDSASigningKey[SHA512](key: formatKey), Array[UInt8](repeating: 0x61, count: 1000)), true);
    let freshKey = P256PrivateKey.random();
    expect("p256 random keys differ", P256PrivateKey.random() == freshKey, false);
    expect("generic SigningKey round trip: ecdsa", roundTrip(ECDSASigningKey[SHA256](key: freshKey), bytes("generic")), true);
    expect("ecdsa signing key exposes its key", ECDSASigningKey[SHA256](key: freshKey).key == freshKey, true);
    match P256PrivateKey(pemRepresentation: freshKey.pemRepresentation) { .Ok(k) => expect("p256 random key PEM round trip", k == freshKey, true), .Err(e) => fail("p256 random key PEM round trip", e) };

    // ECDH
    let peerKey = P256PrivateKey(hex: peerScalar).expect("peer");
    check("p256 ecdh peer public", hex(peerKey.publicKey.x963Representation), peerX963);
    check("p256 ecdh matches openssl", agree(formatKey, peerKey.publicKey), ecdhShared);
    check("p256 ecdh is symmetric", agree(peerKey, formatKey.publicKey), ecdhShared);
    check("p256 ecdh rfc5903 §8.1", agree(P256PrivateKey(hex: rfc5903Initiator).expect("i"), P256PublicKey(x963Representation: unhex(rfc5903ResponderX963)).expect("r")), rfc5903Shared);
    let freshPeer = P256PrivateKey.random();
    check("p256 ecdh random keys agree", agree(freshKey, freshPeer.publicKey), agree(freshPeer, freshKey.publicKey));
    let derived = HKDF[SHA256].deriveKey(from: formatKey.sharedSecret(with: peerKey.publicKey).expect("ecdh"), length: 32, salt: bytes(""), info: bytes("p256")).expect("hkdf");
    let derivedBack = HKDF[SHA256].deriveKey(from: peerKey.sharedSecret(with: formatKey.publicKey).expect("ecdh"), length: 32, salt: bytes(""), info: bytes("p256")).expect("hkdf");
    expect("p256 ecdh feeds hkdf", derived == derivedBack, true);
}

@main
func main() {
    // Ed25519: RFC 8032 §7.1 tests 1–3 (key, public key, message, signature)
    ed25519Vector("rfc8032 test 1", "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "", "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    ed25519Vector("rfc8032 test 2", "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72", "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00");
    ed25519Vector("rfc8032 test 3", "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7", "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82", "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a");
    // 1023-byte message (signature from Python cryptography / OpenSSL)
    ed25519Vector("1023-byte message", "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8", "030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e757c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3dae1e8eff6fd040b121920272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f900070e151c232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef5fc030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e757c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3dae1e8eff6fd040b121920272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f900070e151c232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef5fc030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e757c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3dae1e8eff6fd040b121920272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f900070e151c232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef5fc030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb020910171e252c333a41484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe050c131a21282f363d444b525960676e757c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa01080f161d242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3dae1e8eff6fd040b121920272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f900070e151c232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef5", "2a9b2aaf45fc9eabf91b1f9abbb2736dd9ebb91f29d788ec6f38b4f9bf1e283b585f4dd6511d2684a0cd87e25da95d6c834e7c2ac121896199181467debd740e");
    let pk2 = Ed25519PublicKey(hex: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c").expect("pk2");
    let sig2 = Signature(hex: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00").expect("sig2");
    let msg2 = unhex("72");
    expect("ed25519 wrong message rejected", pk2.isValidSignature(sig2, for: unhex("73")), false);
    expect("ed25519 empty message rejected", pk2.isValidSignature(sig2, for: unhex("")), false);
    expect("ed25519 S + L (non-canonical) rejected", pk2.isValidSignature(Signature(hex: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69daf52db7415978abc61b2c2eb6aeebfca0387b2eaeb4302aeeb00d291612bb0c10").expect("s"), for: msg2), false);
    expect("ed25519 flipped R bit rejected", pk2.isValidSignature(Signature(hex: "92a009a9f0d5cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00").expect("s"), for: msg2), false);
    expect("ed25519 flipped S bit rejected", pk2.isValidSignature(Signature(hex: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e448f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00").expect("s"), for: msg2), false);
    expect("ed25519 63-byte signature rejected", pk2.isValidSignature(Signature(hex: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c").expect("s"), for: msg2), false);
    expect("ed25519 wrong key rejected", Ed25519PublicKey(hex: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a").expect("pk1").isValidSignature(sig2, for: msg2), false);
    expect("ed25519 public key y >= p rejected", Ed25519PublicKey(hex: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f").isSome, false);
    expect("ed25519 public key y = p (non-canonical 0) rejected", Ed25519PublicKey(hex: "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f").isSome, false);
    expect("ed25519 public key off the curve rejected", Ed25519PublicKey(hex: "0200000000000000000000000000000000000000000000000000000000000000").isSome, false);
    expect("ed25519 public key x = 0 with sign bit rejected", Ed25519PublicKey(hex: "0100000000000000000000000000000000000000000000000000000000000080").isSome, false);
    expect("ed25519 31-byte public key rejected", Ed25519PublicKey(hex: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f70751").isSome, false);
    expect("ed25519 31-byte private key rejected", Ed25519PrivateKey(hex: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f").isSome, false);
    // PKCS #8 and SubjectPublicKeyInfo PEM as OpenSSL writes them (RFC 8410)
    let edPrivatePEM = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g\n-----END PRIVATE KEY-----\n";
    let edPublicPEM = "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n-----END PUBLIC KEY-----\n";
    let edKey = Ed25519PrivateKey(hex: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60").expect("edKey");
    check("ed25519 private key to PEM", edKey.pemRepresentation, edPrivatePEM);
    check("ed25519 public key to PEM", edKey.publicKey.pemRepresentation, edPublicPEM);
    match Ed25519PrivateKey(pemRepresentation: edPrivatePEM) { .Ok(k) => expect("ed25519 private key from PEM", k == edKey, true), .Err(e) => fail("ed25519 private key from PEM", e) };
    match Ed25519PublicKey(pemRepresentation: edPublicPEM) { .Ok(k) => expect("ed25519 public key from PEM", k == edKey.publicKey, true), .Err(e) => fail("ed25519 public key from PEM", e) };
    match Ed25519PublicKey(derRepresentation: edKey.publicKey.derRepresentation) { .Ok(k) => expect("ed25519 public key DER round trip", k == edKey.publicKey, true), .Err(e) => fail("ed25519 DER round trip", e) };
    expectError("ed25519 public PEM as private key", Ed25519PrivateKey(pemRepresentation: edPublicPEM).isErr);
    expectError("ed25519 private PEM as public key", Ed25519PublicKey(pemRepresentation: edPrivatePEM).isErr);
    // X25519: RFC 7748 §5.2 (scalar, u coordinate, output)
    x25519Vector("rfc7748 5.2 vector 1", "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4", "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c", "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552");
    x25519Vector("rfc7748 5.2 vector 2", "4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d", "e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493", "95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957");
    // RFC 7748 §5.2 iteration test: k, u = X25519(k, u), k
    x25519Iterated("rfc7748 after 1 iteration", 1, "422c8e7a6227d7bca1350b3e2bb7279f7897b87bb6854b783c60e80311ae3079");
    x25519Iterated("rfc7748 after 1000 iterations", 1000, "684cf59ba83309552800ef566f2f4d3c1c3887c49360e3875f2eb94d99532c51");
    // RFC 7748 §6.1 Diffie-Hellman
    let alice = X25519PrivateKey(hex: "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a").expect("alice");
    let bob = X25519PrivateKey(hex: "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb").expect("bob");
    check("x25519 alice public key", alice.publicKey.hexString, "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a");
    check("x25519 bob public key", bob.publicKey.hexString, "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
    check("x25519 alice shared secret", hex(alice.sharedSecret(with: bob.publicKey).expect("a").unsafeRawBytes), "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742");
    check("x25519 bob shared secret", hex(bob.sharedSecret(with: alice.publicKey).expect("b").unsafeRawBytes), "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742");
    expect("x25519 shared secrets equal", alice.sharedSecret(with: bob.publicKey).expect("a") == bob.sharedSecret(with: alice.publicKey).expect("b"), true);
    match alice.sharedSecret(with: X25519PublicKey(hex: "0000000000000000000000000000000000000000000000000000000000000000").expect("low")) { .Err(.InvalidKey) => pass("x25519 low-order point (zero) -> InvalidKey"), _ => failed("x25519 low-order point (zero) accepted") };
    match alice.sharedSecret(with: X25519PublicKey(hex: "0100000000000000000000000000000000000000000000000000000000000000").expect("low")) { .Err(.InvalidKey) => pass("x25519 low-order point (one) -> InvalidKey"), _ => failed("x25519 low-order point (one) accepted") };
    match alice.sharedSecret(with: X25519PublicKey(hex: "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800").expect("low")) { .Err(.InvalidKey) => pass("x25519 low-order point (order 8) -> InvalidKey"), _ => failed("x25519 low-order point (order 8) accepted") };
    check("hkdf from shared secret", hex(HKDF[SHA256].deriveKey(from: alice.sharedSecret(with: bob.publicKey).expect("a"), length: 32, salt: bytes("salt"), info: bytes("info")).expect("hkdf").bytes), "dfdf3ce5d8a064972e2c7033de0f29798e773efba52a80c07250c458c7c315a6");
    let xPrivatePEM = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VuBCIEIHcHbQpzGKV9PBbBclGyZkXfTC+H68CZKrF3+6UduSwq\n-----END PRIVATE KEY-----\n";
    let xPublicPEM = "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VuAyEAhSDwCYkwp1R0i33ctD73Wg2/Og0mOBr066SpjqqbTmo=\n-----END PUBLIC KEY-----\n";
    check("x25519 private key to PEM", alice.pemRepresentation, xPrivatePEM);
    check("x25519 public key to PEM", alice.publicKey.pemRepresentation, xPublicPEM);
    match X25519PrivateKey(pemRepresentation: xPrivatePEM) { .Ok(k) => expect("x25519 private key from PEM", k == alice, true), .Err(e) => fail("x25519 private key from PEM", e) };
    match X25519PublicKey(pemRepresentation: xPublicPEM) { .Ok(k) => expect("x25519 public key from PEM", k == alice.publicKey, true), .Err(e) => fail("x25519 public key from PEM", e) };
    match X25519PublicKey(pemRepresentation: edPublicPEM) { .Err(.UnsupportedAlgorithm) => pass("ed25519 PEM as x25519 key -> UnsupportedAlgorithm"), _ => failed("ed25519 PEM as x25519 key") };
    match Ed25519PrivateKey(pemRepresentation: xPrivatePEM) { .Err(.UnsupportedAlgorithm) => pass("x25519 PEM as ed25519 key -> UnsupportedAlgorithm"), _ => failed("x25519 PEM as ed25519 key") };
    // RSA: a 2048-bit key and signatures made by OpenSSL 3 (Python cryptography)
    let rsaPEM = "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAphFGKTkRfgKB/fRYd7fk\nwMkuautTwn7iW1ORbykJ54fGO2nk7+8l4jBtOxNXlaheUxOvTxM4PBaa73CQI+u8\nV0E9UCO0k5qdiCqEGgAo76G35+dtNpZivxi3CV79wzFzwggfpR+gAOp07bBJfNTh\n5AxViXk0Hm0sBwgzlE1QakoIAPMdHKsJsY1vz49K/YK5G+ge5hS0zQnezmSCFNdI\nLP1lH32n23abzo8GJBgprMzqgymbV3Yslf3AN+OE0I1/tjp/KVfB96Lvc+2N3QqA\nC770HBux7FMqxNHZoU5HcrOjfKIFju25ml86WkK7l5EB1hmRXqVXJTblHrVNXTmK\nKQIDAQAB\n-----END PUBLIC KEY-----\n";
    let rsaPKCS1PEM = "-----BEGIN RSA PUBLIC KEY-----\nMIIBCgKCAQEAphFGKTkRfgKB/fRYd7fkwMkuautTwn7iW1ORbykJ54fGO2nk7+8l\n4jBtOxNXlaheUxOvTxM4PBaa73CQI+u8V0E9UCO0k5qdiCqEGgAo76G35+dtNpZi\nvxi3CV79wzFzwggfpR+gAOp07bBJfNTh5AxViXk0Hm0sBwgzlE1QakoIAPMdHKsJ\nsY1vz49K/YK5G+ge5hS0zQnezmSCFNdILP1lH32n23abzo8GJBgprMzqgymbV3Ys\nlf3AN+OE0I1/tjp/KVfB96Lvc+2N3QqAC770HBux7FMqxNHZoU5HcrOjfKIFju25\nml86WkK7l5EB1hmRXqVXJTblHrVNXTmKKQIDAQAB\n-----END RSA PUBLIC KEY-----\n";
    let rsaMessage = bytes("The quick brown fox jumps over the lazy dog");
    let rsaKey = RSAPublicKey(pemRepresentation: rsaPEM).expect("rsa pem");
    expect("rsa bit count", rsaKey.bitCount == 2048 and rsaKey.byteCount == 256, true);
    check("rsa PEM round trip", rsaKey.pemRepresentation, rsaPEM);
    match RSAPublicKey(pemRepresentation: rsaPKCS1PEM) { .Ok(k) => expect("rsa PKCS #1 PEM gives the same key", k == rsaKey, true), .Err(e) => fail("rsa PKCS #1 PEM", e) };
    match RSAPublicKey(modulus: unhex("a611462939117e0281fdf45877b7e4c0c92e6aeb53c27ee25b53916f2909e787c63b69e4efef25e2306d3b135795a85e5313af4f13383c169aef709023ebbc57413d5023b4939a9d882a841a0028efa1b7e7e76d369662bf18b7095efdc33173c2081fa51fa000ea74edb0497cd4e1e40c558979341e6d2c070833944d506a4a0800f31d1cab09b18d6fcf8f4afd82b91be81ee614b4cd09dece648214d7482cfd651f7da7db769bce8f06241829acccea83299b57762c95fdc037e384d08d7fb63a7f2957c1f7a2ef73ed8ddd0a800bbef41c1bb1ec532ac4d1d9a14e4772b3a37ca2058eedb99a5f3a5a42bb979101d619915ea5572536e51eb54d5d398a29"), exponent: unhex("010001")) { .Ok(k) => expect("rsa from modulus and exponent (JWK n, e)", k == rsaKey, true), .Err(e) => fail("rsa from modulus and exponent", e) };
    check("rsa exponent", hex(rsaKey.exponent), "010001");
    let rs256 = Signature(hex: "4c809044e093814ca716caafe66f1602ca5a5f543d4309e0374dc3d8bba4d56893f8b9afb4f826c75bef835b66e304c0d46f3a76adba4b9b3758e3393dee8cd1cfe64e6016ed02f97a908e90476caa407afe44d9e9d419f56743b425fb19b18b2f5ee23693f5502539e4bb284848a66c1f5ed1985618fd33172096658c9e8b7e1604f7a09d7d88b44d2f6f35cd7b858dda2c1a3cd9d53e962262983e0d4b7674a90bdd7ba09d7b91f806ec2b1512766b634d47bca1b6a9669a096e97903ede95b09084a320709f80efa98e0b348763fb42f2f0400fde81a9cec9deffc9b0f8fad70ee36e1258ec3e3a0315e89cd1e453d2a188a9b4380675fcd96ca8e905ba5d").expect("rs256");
    expect("rsa pkcs1 sha256 (RS256)", RSAPKCS1VerifyingKey[SHA256](key: rsaKey).isValidSignature(rs256, for: rsaMessage), true);
    let ps256 = Signature(hex: "675f7e952c3cdd3827f747985597c06f423e27e3090590eedb5fd74ee1054ae481aba1a0480aea5c16bcb04d6bfd3eb475d0037e6acdd5a9d8be44055b48779491c9b89397029b65e2914a6d73be56a6899a1846cc6e3898bc808bc80a168d50cb267ba5c6ba5f208d256acbf649a2de89ce52fafb1d99269102022e7b977a9ee1c9617cebcbdc1a0e4a0bdffc019adc4306d24547402fbdb886b26d475400927a80f327ea01ade44dcd3aab041c1cc9bd3bd6db8599ff9244171fd4386fa6ca2ac25949400bc9dc0de66f4290c01763f2ca47a9b50d619f599a3f07757b68c4855dc4894b7eaae5f9fa17d31bb2315577410ed2b85d8fb7c7495a0cedb303ab").expect("ps256");
    expect("rsa pss sha256 (PS256)", RSAPSSVerifyingKey[SHA256](key: rsaKey).isValidSignature(ps256, for: rsaMessage), true);
    let rs384 = Signature(hex: "54d3105fccdcc4d423a41108d4769b39897b279d0362748ad63be09f2b7248c8b24e6babc77e302e399d98ce292aaaade0b8931878f2a2c3712a7b2631f4e5b32c927faa59b8f66829a4f2cad5c4f4ba0e7344fbe470d3d422346e8f0efff616f56d9b9f414bfeed387b01a33bf7d056a680346647e834bc3f1f7c090a2a7a601c9775012c5e3e0115b6006c816b5987da8fc9dbc66feada5ba27d67047be5b125838c601f869bf0c04ef442328b78b7c5d8860ccdaa074ea3a4efae3a309790d1a81f59ed76ad9b85a6b8fed92a5dd2f589ee35c783c654b4e8a13b470e9c91ce6d2aac533361f2d27bbf924408b76701fb6048f1bbdb3647f8c443d503f8de").expect("rs384");
    expect("rsa pkcs1 sha384 (RS384)", RSAPKCS1VerifyingKey[SHA384](key: rsaKey).isValidSignature(rs384, for: rsaMessage), true);
    let ps384 = Signature(hex: "3c81b71c0b49b94790098324b70fcb6845c0aed68e9e994f806039dc9da782ebb7544f2f24a4ee39f840d8e7092a179997ceba85132ab828ba98d78af3906bdb3ddbe008afc15f0b40a377d1a427f68cd38735f15480bd788c9aed10f270539da9878bf87235293a22a37b8baf4a2618c28e061ab1dc9f73a20be5d8f7f3c99d97598b82459c42858290d03e17d9df0301c34a3291ad2228da82907ca55a2d38b8cb72972d0eb26de64c61ecf147eabf52e1061a3cd30ecda791e1d411d0f197faea3f7667440169fa4e5b0fa5f50b9f785238effe862e60b02c7113fe706d0743ec4d30890e6e875edfe56eef19d14aa48e3f57f877308580db3a21099b39db").expect("ps384");
    expect("rsa pss sha384 (PS384)", RSAPSSVerifyingKey[SHA384](key: rsaKey).isValidSignature(ps384, for: rsaMessage), true);
    let rs512 = Signature(hex: "879ab01eef6110f80142f5e19b9b031b4a1c4d55c1447ee0d8ecc992997752215b5f9e84d6643449c38b0a6de788ad948e6766dea21d73aaeb84dd59f94bc13d8bb3f28ee7004fccbfcb3fcad4ef7face9b9b928c0ac6c9c89926951a5271eb16740435be919c04499a21b44d34c439e78edad39efd9456a5af6160586e4734f1a4f13d93a9b7b51d2cbd820efdc780872dcdb37db5688a3abeb182662b0e46412433d5a51b677fc8afaf061df6b2669845e049ec2e8b49d471f8a47e476dc535b8e217fe6a208d3205f3aee64b46fe6572e900656b64b31d44953c6254c6a236cdcfda7ac3fc6219b2b0c088a63511282fbd866ade4a9fd26cc398a9b64639a").expect("rs512");
    expect("rsa pkcs1 sha512 (RS512)", RSAPKCS1VerifyingKey[SHA512](key: rsaKey).isValidSignature(rs512, for: rsaMessage), true);
    let ps512 = Signature(hex: "80dae27ea86a9cf6479636d27c007ff93b8af393e8fb100451729610787fba816be178ed93039dedfc57e2793bf3efedaed059ee9d2f5ead7997e0b52588307eafcc4406a8429e57133cc00db843f6222704a7306224395b2aebdf25e40aa93311ba1c576a15566ca5d87308109405eb4dac4a8c8d646d2a90c245eac87c2275b5be7acc0d91d08d9d7393ab3c2a89f95068424090bae7175c0815b179e0bc7faa813b57b72019b35f403459b834fcf2cbf141d7f37a81a701a09ca0db96b6e9f65f87f2e1929044778bee6d12242dad891fe5a41fa96fc4074ad50bbbbd343f1777f54dde1d2f61b47f57d35acb5c03f84df52965a4ef53ad7212617ab0cc90").expect("ps512");
    expect("rsa pss sha512 (PS512)", RSAPSSVerifyingKey[SHA512](key: rsaKey).isValidSignature(ps512, for: rsaMessage), true);
    let pssSalt20 = Signature(hex: "687fb74823c0308ab33d19f1e23a5836a97ff7b98cf8dd03913a0cf50e0c28dae0d993bc2908768263095b3e5ce5413656501753474be216c63ac7b8a3e20725b49e2086c59eb30f25cdb46293fa20f584ceb92ae3e2238912c8e60114f54e93de594eb3e2ffdf794ae582a66f79c403b1c6cd0be818fcc3eaff6cc0dee7076167969c07f609c6d90be6a092e8fbfeb04d28c62b7a76594cad5c2e4b5285f8da649e7ae38ea437cc0c855223802cce8c78241d7bf5d85cc82bfc64bdbc27eb7fce25e18c331db340251f603437f960978fdff94cff6b51d76c302bcfe109cf124d220e8dc4fd47fb768e2eb8eb1376d7ccf1926ba34d30fe7fbcd5351083d53c").expect("salt20");
    expect("rsa pss salt length 20, expected 20", RSAPSSVerifyingKey[SHA256](key: rsaKey, saltLength: 20).isValidSignature(pssSalt20, for: rsaMessage), true);
    expect("rsa pss salt length 20, expected 32 rejected", RSAPSSVerifyingKey[SHA256](key: rsaKey).isValidSignature(pssSalt20, for: rsaMessage), false);
    expect("rsa pss salt length 0", RSAPSSVerifyingKey[SHA256](key: rsaKey, saltLength: 0).isValidSignature(Signature(hex: "097f839697f0fd827c45f47ad4dec3328b81605d0c15428c5e316db36d70d1efc054b98898b6d32a5446603de7744ec7fdffaca49c3c922280c11ef18f2f82b29f94217558cb369e364655d41090ec497cc19460e744ffc23f889b0d893d486f13a3a806598b8a3f64364aa2bca8d51427b3164f0cfc6daeea0fbdc4b9699018e4a588f30415d1f8dafc03b07be0d1423779f82ac42e0d8dd62ba67d58561a57b503c295ed6ad49867416cc2d76e30af4a6b6f450093c1d60ba5d38f66db259d9dde08d346672b4a87cffdeed5258ed4e26a8dfeda73f1883c80519c2af86d87ee63e6785b8f149a730219da4751c999436b01853320a567a5300efad127d528").expect("salt0"), for: rsaMessage), true);
    let rs256Key = RSAPKCS1VerifyingKey[SHA256](key: rsaKey);
    let ps256Key = RSAPSSVerifyingKey[SHA256](key: rsaKey);
    expect("rsa pkcs1 wrong message rejected", rs256Key.isValidSignature(rs256, for: bytes("The quick brown fox jumps over the lazy cog")), false);
    expect("rsa pkcs1 sha256 signature under sha384 key rejected", RSAPKCS1VerifyingKey[SHA384](key: rsaKey).isValidSignature(rs256, for: rsaMessage), false);
    expect("rsa pss signature under pkcs1 key rejected", rs256Key.isValidSignature(ps256, for: rsaMessage), false);
    expect("rsa pkcs1 signature under pss key rejected", ps256Key.isValidSignature(rs256, for: rsaMessage), false);
    expect("rsa pss sha512 signature under sha256 key rejected", ps256Key.isValidSignature(ps512, for: rsaMessage), false);
    expect("rsa pss wrong message rejected", ps256Key.isValidSignature(ps256, for: bytes("x")), false);
    expect("rsa pkcs1 flipped bit rejected", rs256Key.isValidSignature(Signature(hex: "4c809044e093814ca716caafe66f1602ca5a5f543d4309e0374dc3d8bba4d56893f8b9afb4f826c75bef835b66e304c0d46f3a76adba4b9b3758e3393dee8cd1cfe64e6016ed02f97a908e90476caa407afe44d9e9d419f56743b425fb19b18b2f5ee23697f5502539e4bb284848a66c1f5ed1985618fd33172096658c9e8b7e1604f7a09d7d88b44d2f6f35cd7b858dda2c1a3cd9d53e962262983e0d4b7674a90bdd7ba09d7b91f806ec2b1512766b634d47bca1b6a9669a096e97903ede95b09084a320709f80efa98e0b348763fb42f2f0400fde81a9cec9deffc9b0f8fad70ee36e1258ec3e3a0315e89cd1e453d2a188a9b4380675fcd96ca8e905ba5d").expect("s"), for: rsaMessage), false);
    expect("rsa signature one byte short rejected", rs256Key.isValidSignature(Signature(hex: "809044e093814ca716caafe66f1602ca5a5f543d4309e0374dc3d8bba4d56893f8b9afb4f826c75bef835b66e304c0d46f3a76adba4b9b3758e3393dee8cd1cfe64e6016ed02f97a908e90476caa407afe44d9e9d419f56743b425fb19b18b2f5ee23693f5502539e4bb284848a66c1f5ed1985618fd33172096658c9e8b7e1604f7a09d7d88b44d2f6f35cd7b858dda2c1a3cd9d53e962262983e0d4b7674a90bdd7ba09d7b91f806ec2b1512766b634d47bca1b6a9669a096e97903ede95b09084a320709f80efa98e0b348763fb42f2f0400fde81a9cec9deffc9b0f8fad70ee36e1258ec3e3a0315e89cd1e453d2a188a9b4380675fcd96ca8e905ba5d").expect("s"), for: rsaMessage), false);
    expect("rsa signature with extra leading zero rejected", rs256Key.isValidSignature(Signature(hex: "004c809044e093814ca716caafe66f1602ca5a5f543d4309e0374dc3d8bba4d56893f8b9afb4f826c75bef835b66e304c0d46f3a76adba4b9b3758e3393dee8cd1cfe64e6016ed02f97a908e90476caa407afe44d9e9d419f56743b425fb19b18b2f5ee23693f5502539e4bb284848a66c1f5ed1985618fd33172096658c9e8b7e1604f7a09d7d88b44d2f6f35cd7b858dda2c1a3cd9d53e962262983e0d4b7674a90bdd7ba09d7b91f806ec2b1512766b634d47bca1b6a9669a096e97903ede95b09084a320709f80efa98e0b348763fb42f2f0400fde81a9cec9deffc9b0f8fad70ee36e1258ec3e3a0315e89cd1e453d2a188a9b4380675fcd96ca8e905ba5d").expect("s"), for: rsaMessage), false);
    expect("rsa signature + n (not below modulus) rejected", rs256Key.isValidSignature(Signature(hex: "f291d66e19a4ff4f2914bf085e26fac39388ca3f910588c292a15547e4aebcf05a342394a4e74ca98c5cbe6ebe78ad1f2782e9c5c0f287b1d24853c961da492911239e83cb809d9702bb12aa479599e232e62c47206a7cb47ffabd84f8dce2fef16701dbb395510faed26b71c51d88502bb45b118a376a5f1e28c9f9d9eef5c81e05eabdba289265da9f3ec518790846f6143922ee8a0ba00130fcc02222bea1a670fcf94878f22dc695f24f2d3c23384dd07157f92cd5fc97c9a67b150f6c1566cb03cc78329723df1d7b991191e40701e70c5bc1cad4d4939bb8a117f86bae7a8b8573a146a5d8993d702b58697555a8bb1a08598f2bace1f821f6463f4486").expect("s"), for: rsaMessage), false);
    expect("rsa signature equal to modulus rejected", rs256Key.isValidSignature(Signature(hex: "a611462939117e0281fdf45877b7e4c0c92e6aeb53c27ee25b53916f2909e787c63b69e4efef25e2306d3b135795a85e5313af4f13383c169aef709023ebbc57413d5023b4939a9d882a841a0028efa1b7e7e76d369662bf18b7095efdc33173c2081fa51fa000ea74edb0497cd4e1e40c558979341e6d2c070833944d506a4a0800f31d1cab09b18d6fcf8f4afd82b91be81ee614b4cd09dece648214d7482cfd651f7da7db769bce8f06241829acccea83299b57762c95fdc037e384d08d7fb63a7f2957c1f7a2ef73ed8ddd0a800bbef41c1bb1ec532ac4d1d9a14e4772b3a37ca2058eedb99a5f3a5a42bb979101d619915ea5572536e51eb54d5d398a29").expect("s"), for: rsaMessage), false);
    expect("rsa empty signature rejected", rs256Key.isValidSignature(Signature(bytes: []), for: rsaMessage), false);
    match RSAPublicKey(pemRepresentation: "-----BEGIN PUBLIC KEY-----\nMIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCuc4wuLeccqqe1v7Kq1JllXxXQ\nQzyvBc9u3+dyg3tPlCKf9Kx1Wz74GejkMONlV1jmxay0Z3S866fHsdLoyGFjQfel\nTz3lI3y01TfTk9Xbp0wPgAC65ee0XSQBb5VlHJ0pM/vVIXvXVToeiMXNvSuCLJxt\nuU6W6uqgTiB7hWDgOQIDAQAB\n-----END PUBLIC KEY-----\n") { .Err(.InvalidKey) => pass("rsa 1024-bit key -> InvalidKey"), _ => failed("rsa 1024-bit key accepted") };
    match RSAPublicKey(modulus: unhex("a611462939117e0281fdf45877b7e4c0c92e6aeb53c27ee25b53916f2909e787c63b69e4efef25e2306d3b135795a85e5313af4f13383c169aef709023ebbc57413d5023b4939a9d882a841a0028efa1b7e7e76d369662bf18b7095efdc33173c2081fa51fa000ea74edb0497cd4e1e40c558979341e6d2c070833944d506a4a0800f31d1cab09b18d6fcf8f4afd82b91be81ee614b4cd09dece648214d7482cfd651f7da7db769bce8f06241829acccea83299b57762c95fdc037e384d08d7fb63a7f2957c1f7a2ef73ed8ddd0a800bbef41c1bb1ec532ac4d1d9a14e4772b3a37ca2058eedb99a5f3a5a42bb979101d619915ea5572536e51eb54d5d398a2a"), exponent: unhex("010001")) { .Err(.InvalidKey) => pass("rsa even modulus -> InvalidKey"), _ => failed("rsa even modulus accepted") };
    match RSAPublicKey(modulus: rsaKey.modulus, exponent: unhex("02")) { .Err(.InvalidKey) => pass("rsa even exponent -> InvalidKey"), _ => failed("rsa even exponent accepted") };
    match RSAPublicKey(modulus: rsaKey.modulus, exponent: unhex("01")) { .Err(.InvalidKey) => pass("rsa exponent 1 -> InvalidKey"), _ => failed("rsa exponent 1 accepted") };
    match RSAPublicKey(pemRepresentation: edPublicPEM) { .Err(.UnsupportedAlgorithm) => pass("ed25519 PEM as rsa key -> UnsupportedAlgorithm"), _ => failed("ed25519 PEM as rsa key") };
    match Ed25519PublicKey(pemRepresentation: rsaPEM) { .Err(.UnsupportedAlgorithm) => pass("rsa PEM as ed25519 key -> UnsupportedAlgorithm"), _ => failed("rsa PEM as ed25519 key") };
    let rsaE3 = RSAPublicKey(pemRepresentation: "-----BEGIN PUBLIC KEY-----\nMIIBIDANBgkqhkiG9w0BAQEFAAOCAQ0AMIIBCAKCAQEA3satPX7KgalI/N+FFEDa\nIYOHOshaaDDF2E4UKWjJSCdpfQP3wDhUTuCW3w8Qd3PZcZXQ7u3DxY1wkqqgsZlR\nksnQwRdY+l60QHuUMjIoQnOBU9wHgYIOJb/CvEGKr1q103y26fq8UROc0YNMmZkv\n4VpFatR3nCY6Z78hzWo3o+E00Y4lFIfX2CBWvLYJ2YiBeUvi21i+p1EiQPF0QMn7\ntDLX4c27agLVOvcH7DH0/gHatV5RxVS/2E06meOCC+8d/JynDMhVq65Fnog2FLJl\nIkMpsrna96qDVmWKr8V7PqnTnsSiWKN9JfpjwPzTDEPM8LnXuTJwmfab4aP20wTT\n3QIBAw==\n-----END PUBLIC KEY-----\n").expect("e3");
    expect("rsa pkcs1 with exponent 3", RSAPKCS1VerifyingKey[SHA256](key: rsaE3).isValidSignature(Signature(hex: "92a956ca9b4c03b13552129237a2b71e8acade5328813f9fe67ab5f13343f82119793a729bbda1ac61b24409338e0312b6b0aacf371ac550a84c794302b0c774cfb8cff7cc2013f7c85e13de094c39dc625cfea4c3da5363c7bf014cab062ae088d8c95aa0de49dc2234d264047ec13093c295b8fc4c3bb4465307013a09756ec299bb3e26d27886ff0b8099e20740a8ea16b559c3b22d3da1603a1a748cd812211b89d17041097f63ffdf4be10991b856cb7b87825c532c1294d7aa39cde34bf809f15e9525a1278e211d3270a248da774dd3cf4e3b13b638ab7fc5b5bab6d4c65b353ece85ea0a1964610321c366a1f1221962f69ac17a74b77416d3ff9fa4").expect("s"), for: rsaMessage), true);
    // Bleichenbacher's 2006 forgery: with e = 3, a cube root gives a valid-looking
    // prefix followed by garbage. A verifier that parses instead of comparing accepts it.
    expect("rsa pkcs1 e=3 cube-root forgery rejected", RSAPKCS1VerifyingKey[SHA256](key: rsaE3).isValidSignature(Signature(hex: "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000032cbfd4a7adc7905583d767520f51640759176d37826f2ef63ae3dc7ad3fb642faa0753aa915dd1f3f182f883c1ac9914681c895eea6f109bccc13ed845b7f677909da861b2e2df8525e692c38ed080387014373e1").expect("s"), for: rsaMessage), false);
    // ECDSA P-256: RFC 6979 §A.2.5, message "sample"
    let p256Key = P256PublicKey(x: unhex("60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"), y: unhex("7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299")).expect("p256");
    let sample = bytes("sample");
    expect("ecdsa p256 sha256 rfc6979", ECDSAVerifyingKey[SHA256](key: p256Key).isValidSignature(Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8").expect("s"), for: sample), true);
    expect("ecdsa p256 sha384 rfc6979", ECDSAVerifyingKey[SHA384](key: p256Key).isValidSignature(Signature(hex: "0eafea039b20e9b42309fb1d89e213057cbf973dc0cfc8f129edddc800ef77194861f0491e6998b9455193e34e7b0d284ddd7149a74b95b9261f13abde940954").expect("s"), for: sample), true);
    expect("ecdsa p256 sha512 rfc6979", ECDSAVerifyingKey[SHA512](key: p256Key).isValidSignature(Signature(hex: "8496a60b5e9b47c825488827e0495b0e3fa109ec4568fd3f8d1097678eb97f002362ab1adbe2b8adf9cb9edab740ea6049c028114f2460f96554f61fae3302fe").expect("s"), for: sample), true);
    let es256 = ECDSAVerifyingKey[SHA256](key: p256Key);
    let es256Signature = Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8").expect("s");
    expect("ecdsa wrong message rejected", es256.isValidSignature(es256Signature, for: bytes("sampl")), false);
    expect("ecdsa sha256 signature under sha384 key rejected", ECDSAVerifyingKey[SHA384](key: p256Key).isValidSignature(es256Signature, for: sample), false);
    expect("ecdsa n - s also verifies", es256.isValidSignature(Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf37160834e36ad29a83bf2bc9385e491d6099c8fdf9d1ed67aa7ea5f51f93782857a9").expect("s"), for: sample), true);
    expect("ecdsa r = 0 rejected", es256.isValidSignature(Signature(hex: "0000000000000000000000000000000000000000000000000000000000000000f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8").expect("s"), for: sample), false);
    expect("ecdsa s = 0 rejected", es256.isValidSignature(Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf37160000000000000000000000000000000000000000000000000000000000000000").expect("s"), for: sample), false);
    expect("ecdsa s = n rejected", es256.isValidSignature(Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551").expect("s"), for: sample), false);
    expect("ecdsa r + n rejected", es256.isValidSignature(Signature(hex: "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8").expect("s"), for: sample), false);
    expect("ecdsa r and s swapped rejected", es256.isValidSignature(Signature(hex: "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716").expect("s"), for: sample), false);
    expect("ecdsa 63-byte signature rejected", es256.isValidSignature(Signature(hex: "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acd").expect("s"), for: sample), false);
    check("ecdsa signature from DER", Signature(ecdsaDERRepresentation: unhex("3046022100efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8")).expect("der").hexString, "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    check("ecdsa signature to DER", hex(es256Signature.ecdsaDERRepresentation.expect("der")), "3046022100efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    check("ecdsa short r is left-padded from DER", Signature(ecdsaDERRepresentation: unhex("3026020105022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8")).expect("der").hexString, "0000000000000000000000000000000000000000000000000000000000000005f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    expect("ecdsa DER with trailing byte rejected", Signature(ecdsaDERRepresentation: unhex("3046022100efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda800")).isSome, false);
    let p256PEM = "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYP7UuiVanTHJYet0xjVtaMBJuJI7\nYfps5mliLmDyn7Z5A/4QCLi8maQa6elWKLxk8vGyDC1+n1F3o8KU1EYimQ==\n-----END PUBLIC KEY-----\n";
    check("p256 key to PEM", p256Key.pemRepresentation, p256PEM);
    match P256PublicKey(pemRepresentation: p256PEM) { .Ok(k) => expect("p256 key from PEM", k == p256Key, true), .Err(e) => fail("p256 key from PEM", e) };
    check("p256 x963 representation", hex(p256Key.x963Representation), "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299");
    match P256PublicKey(x963Representation: unhex("0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299")) { .Ok(k) => expect("p256 key from x963", k == p256Key, true), .Err(e) => fail("p256 key from x963", e) };
    match P256PublicKey(x: unhex("60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"), y: unhex("7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462298")) { .Err(.InvalidKey) => pass("p256 point off the curve -> InvalidKey"), _ => failed("p256 point off the curve accepted") };
    match P256PublicKey(x: unhex("0000000000000000000000000000000000000000000000000000000000000000"), y: unhex("0000000000000000000000000000000000000000000000000000000000000000")) { .Err(.InvalidKey) => pass("p256 (0, 0) -> InvalidKey"), _ => failed("p256 (0, 0) accepted") };
    match P256PublicKey(x963Representation: unhex("0260fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6")) { .Err(.InvalidEncoding) => pass("p256 compressed point -> InvalidEncoding"), _ => failed("p256 compressed point accepted") };
    match P256PublicKey(pemRepresentation: "-----BEGIN PUBLIC KEY-----\nMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEAUYBRnGzWVDqSEV4N6nJg0Pxqegne1iJ\n3SEXXJxPLPDI+K369K8ZU4pp3qq5FmQYeImGzL5Fewf1Xo/rY0CekRvXlEe4PpcG\nDy5GWozSpidFGi1EIIT0b1oYeQS5+6c/\n-----END PUBLIC KEY-----\n") { .Err(.UnsupportedAlgorithm) => pass("p384 PEM as p256 key -> UnsupportedAlgorithm"), _ => failed("p384 PEM as p256 key") };
    match P256PublicKey(pemRepresentation: rsaPEM) { .Err(.UnsupportedAlgorithm) => pass("rsa PEM as p256 key -> UnsupportedAlgorithm"), _ => failed("rsa PEM as p256 key") };
    // Signatures made by OpenSSL 3 with a fresh key
    let osslKey = ECDSAVerifyingKey[SHA256](key: P256PublicKey(pemRepresentation: "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqnaUNfsWKzLnRGk+Ce202PFwB2GZ\n4RalxQR0cVzZ0eMSIktW1bQiBWQ0JnQjSh6UHgxZu+Cmu6t90SuuWZd5tQ==\n-----END PUBLIC KEY-----\n").expect("ossl"));
    expect("ecdsa openssl signature 1", osslKey.isValidSignature(Signature(hex: "0b732c8466ffa6d0eaf6a1ac48b169ac9011e52d6128305b967796a74cfe138d3a37ccfe2e0784dc8a2ec9e615569a903dc3e370c03fd1902a9f2674d96bacb6").expect("s"), for: unhex("00010203040506070809")), true);
    expect("ecdsa openssl signature 2", osslKey.isValidSignature(Signature(hex: "009dc194155c0ce5d9a24762b9fb4f9e7ea5dadce3439b6308ecc2702fa52eda6b1f3beaa125f58fb6b23fb37ed1a607af3cec46647ac7bae68dfa6f1ea31c35").expect("s"), for: unhex("1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f505152535455565758595a")), true);
    expect("ecdsa openssl signature 3", osslKey.isValidSignature(Signature(hex: "4a6b1413fa3dc132cc651ba9152faff25731bbef66b71e7346b4200c8ac4dab4cfef1a3b2eaa6bb11e0a5db93f20b69b65e917fa7ef3e307328e58b0f3019616").expect("s"), for: unhex("3e3f404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9fa0a1a2a3a4a5a6a7a8a9aaab")), true);

    // --- protocols ---
    let fresh = Ed25519PrivateKey.random();
    expect("generic SigningKey round trip", roundTrip(fresh, bytes("generic")), true);
    expect("ed25519 signing is deterministic", fresh.signature(for: bytes("m")) == fresh.signature(for: bytes("m")), true);
    expect("ed25519 random keys differ", Ed25519PrivateKey.random() == fresh, false);
    let anyKeys: Array[any VerifyingKey] = [pk2, rs256Key, ps256Key, es256];
    expect("any VerifyingKey: ed25519", verifyAny(anyKeys(0), sig2, msg2), true);
    expect("any VerifyingKey: rsa pkcs1", verifyAny(anyKeys(1), rs256, rsaMessage), true);
    expect("any VerifyingKey: rsa pss", verifyAny(anyKeys(2), ps256, rsaMessage), true);
    expect("any VerifyingKey: ecdsa", verifyAny(anyKeys(3), es256Signature, sample), true);
    expect("ed25519 signature under an rsa key rejected", verifyAny(anyKeys(1), sig2, msg2), false);
    expect("ed25519 signature under an ecdsa key rejected", verifyAny(anyKeys(3), sig2, msg2), false);
    expect("ecdsa signature under an ed25519 key rejected", verifyAny(anyKeys(0), es256Signature, sample), false);
    let freshX = X25519PrivateKey.random();
    let otherX = X25519PrivateKey.random();
    expect("x25519 random keys agree", freshX.sharedSecret(with: otherX.publicKey).expect("a") == otherX.sharedSecret(with: freshX.publicKey).expect("b"), true);

    // --- DER strictness ---
    var good = DERReader(bytes: unhex("3006020101020102"));
    var goodFields = good.readSequence().expect("seq");
    check("der small integers", "\(goodFields.readSmallInteger().expect("a")) \(goodFields.readSmallInteger().expect("b"))", "1 2");
    expect("der finish at end", goodFields.finish().isOk and good.finish().isOk, true);
    var trailing = DERReader(bytes: unhex("300302010100"));
    let _ = trailing.readSequence();
    expectError("der trailing byte", trailing.finish().isErr);
    var longForm = DERReader(bytes: unhex("308103020101"));
    expectError("der non-minimal length (0x81 for 3)", longForm.readSequence().isErr);
    var indefinite = DERReader(bytes: unhex("30800201010000"));
    expectError("der indefinite length", indefinite.readSequence().isErr);
    var truncated = DERReader(bytes: unhex("30050201"));
    expectError("der length past the end", truncated.readSequence().isErr);
    var negative = DERReader(bytes: unhex("020180"));
    expectError("der negative integer", negative.readUnsignedInteger().isErr);
    var padded = DERReader(bytes: unhex("02020001"));
    expectError("der zero-padded integer", padded.readUnsignedInteger().isErr);
    var highBit = DERReader(bytes: unhex("02020080"));
    check("der sign-padding zero is dropped", hex(highBit.readUnsignedInteger().expect("i")), "80");
    var emptyInteger = DERReader(bytes: unhex("0200"));
    expectError("der empty integer", emptyInteger.readUnsignedInteger().isErr);
    var wrongTag = DERReader(bytes: unhex("0401ff"));
    expectError("der wrong tag", wrongTag.readUnsignedInteger().isErr);
    var unusedBits = DERReader(bytes: unhex("030201ff"));
    expectError("der bit string with unused bits", unusedBits.readBitString().isErr);
    check("der integer adds sign padding", hex(DER.unsignedInteger(unhex("80"))), "02020080");
    check("der integer drops leading zeros", hex(DER.unsignedInteger(unhex("000001"))), "020101");
    check("der integer zero", hex(DER.unsignedInteger(unhex("00"))), "020100");
    check("der long-form length", hex(sliceOf(DER.octetString(Array[UInt8](repeating: 0, count: 200))(0..<3))), "0481c8");
    check("der two-byte length", hex(sliceOf(DER.octetString(Array[UInt8](repeating: 0, count: 300))(0..<4))), "0482012c");
    var bigElement = DERReader(bytes: DER.octetString(Array[UInt8](repeating: 7, count: 300)));
    check("der 300-byte element round trip", "\(bigElement.readOctetString().expect("o").count)", "300");

    // --- PEM strictness ---
    let document = PEMDocument(parsing: edPublicPEM).expect("pem");
    check("pem label", document.label, "PUBLIC KEY");
    check("pem text round trip", document.text, edPublicPEM);
    expect("pem surrounding whitespace allowed", PEMDocument(parsing: "\n  " + edPublicPEM + "\n\n").isOk, true);
    expect("pem CRLF line endings allowed", PEMDocument(parsing: edPublicPEM.replaced("\n", with: "\r\n")).isOk, true);
    expectError("pem mismatched END label", PEMDocument(parsing: edPublicPEM.replaced("END PUBLIC", with: "END PRIVATE")).isErr);
    expectError("pem text before the block", PEMDocument(parsing: "key: " + edPublicPEM).isErr);
    expectError("pem two blocks", PEMDocument(parsing: edPublicPEM + edPublicPEM).isErr);
    expectError("pem bad base64 character", PEMDocument(parsing: edPublicPEM.replaced("MCow", with: "MC*w")).isErr);
    expectError("pem url-safe base64", PEMDocument(parsing: "-----BEGIN X-----\nAA-_\n-----END X-----\n").isErr);
    expectError("pem missing END", PEMDocument(parsing: "-----BEGIN X-----\nAAAA\n").isErr);
    expectError("pem empty input", PEMDocument(parsing: "").isErr);
    let long = PEMDocument(label: "X", bytes: Array[UInt8](repeating: 0xab, count: 100));
    var lineLengths = "";
    for line in long.text.split(by: "\n") { lineLengths = lineLengths + "\(line.bytes.count) "; }
    check("pem wraps at 64 characters", lineLengths, "17 64 64 8 15 0 ");
    match PEMDocument(parsing: long.text) { .Ok(d) => check("pem 100-byte round trip", hex(d.bytes), hex(long.bytes)), .Err(e) => fail("pem 100-byte round trip", e) };
    match Ed25519PublicKey(derRepresentation: unhex("302a300506032b6570032100")) { .Err(.InvalidEncoding) => pass("truncated key DER -> InvalidEncoding"), _ => failed("truncated key DER") };

    p256PrivateKeyChecks();
}
