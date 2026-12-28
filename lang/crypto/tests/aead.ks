// Known-answer and behavior checks for crypto's AEAD ciphers beyond the
// ChaCha20-Poly1305 checks in core.ks: AES-GCM with every key size
// (the GCM specification's test cases, plus vectors from OpenSSL 3),
// XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha-03 §A.3.1), the AES block
// function (FIPS 197 Appendix C), and the `AEAD` protocol itself.

module crypto.tests.aead

import crypto.bytes.(ByteValue)
import crypto.random.(RandomlyGenerated)
import crypto.aead.(AEAD, AEADNonce, SealedBox, Nonce, XNonce, ChaCha20Poly1305, XChaCha20Poly1305)
import crypto.aead.(AES128GCM, AES192GCM, AES256GCM, AESKey)
import crypto.key.(SymmetricKey)
import crypto.digest.(DigestOutput, SHA256)
import crypto.error.(CryptoError)

func bytes(s: String) -> Array[UInt8] { s.toBytes() }
func hex(b: Array[UInt8]) -> String { DigestOutput(bytes: b).hexString }
func unhex(s: String) -> Array[UInt8] { DigestOutput(hex: s).expect("hex").bytes }
func sliceOf(s: &Slice[UInt8]) -> Array[UInt8] { var out: [UInt8] = []; out.append(contentsOf: s); out }

func pass(name: String) { print("PASS \(name)\n"); }
func failed(name: String) { print("FAIL \(name)\n"); }
func check(name: String, got: String, want: String) {
    if got == want { pass(name); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

/// Seals with cipher `A` under a fixed nonce and compares
/// ciphertext ‖ tag, then opens the result again.
func sealVector[A](name: String, key: SymmetricKey, nonce: A.Nonce, message: Array[UInt8], aad: Array[UInt8], want: String) where A: AEAD {
    match A.seal(message, using: key, nonce: nonce, authenticating: aad) {
        .Ok(box) => {
            check("\(name) seal", hex(box.ciphertext) + hex(box.tag), want);
            match A.open(box, using: key, authenticating: aad) {
                .Ok(opened) => check("\(name) open", hex(opened), hex(message)),
                .Err(_) => failed("\(name) open")
            };
        },
        .Err(_) => failed("\(name) seal")
    };
}

/// Picks the AES-GCM variant by key length.
func aesVector(name: String, key: String, nonce: String, message: String, aad: String, want: String) {
    let k = SymmetricKey(bytes: unhex(key));
    let n = Nonce(bytes: unhex(nonce)).expect("nonce");
    if k.count == 16 { sealVector[AES128GCM](name, k, n, unhex(message), unhex(aad), want); }
    if k.count == 24 { sealVector[AES192GCM](name, k, n, unhex(message), unhex(aad), want); }
    if k.count == 32 { sealVector[AES256GCM](name, k, n, unhex(message), unhex(aad), want); }
}

/// The behavior every cipher must share, exercised through the protocol.
func protocolChecks[A](name: String) where A: AEAD {
    let key = SymmetricKey.random(count: A.keySize).expect("key");
    let message = bytes("attack at dawn");
    let aad = bytes("header");
    let box = A.seal(message, using: key, authenticating: aad).expect("seal");
    check("\(name) sizes", "\(box.nonce.bytes.count) \(box.ciphertext.count) \(box.tag.count)", "\(A.nonceSize) 14 \(A.tagSize)");
    match A.open(box, using: key, authenticating: aad) { .Ok(p) => check("\(name) round trip", hex(p), hex(message)), .Err(_) => failed("\(name) round trip") };
    match A.open(box, using: key) { .Err(.AuthenticationFailure) => pass("\(name) missing aad rejected"), _ => failed("\(name) missing aad accepted") };
    match A.open(box, using: SymmetricKey.random(count: A.keySize).expect("k2"), authenticating: aad) { .Err(.AuthenticationFailure) => pass("\(name) wrong key rejected"), _ => failed("\(name) wrong key accepted") };
    match A.seal(message, using: SymmetricKey(bytes: bytes("short"))) { .Err(.InvalidKeySize) => pass("\(name) seal with 5-byte key -> InvalidKeySize"), _ => failed("\(name) seal with 5-byte key") };
    match A.open(box, using: SymmetricKey(bytes: bytes("short"))) { .Err(.InvalidKeySize) => pass("\(name) open with 5-byte key -> InvalidKeySize"), _ => failed("\(name) open with 5-byte key") };

    // Flip one bit in each part.
    var ciphertext = box.ciphertext;
    ciphertext(3) = ciphertext(3) ^ 0x10;
    match A.open(SealedBox[A](nonce: box.nonce, ciphertext: ciphertext, tag: box.tag).expect("box"), using: key, authenticating: aad) { .Err(.AuthenticationFailure) => pass("\(name) tampered ciphertext rejected"), _ => failed("\(name) tampered ciphertext accepted") };
    var tag = box.tag;
    tag(15) = tag(15) ^ 0x01;
    match A.open(SealedBox[A](nonce: box.nonce, ciphertext: box.ciphertext, tag: tag).expect("box"), using: key, authenticating: aad) { .Err(.AuthenticationFailure) => pass("\(name) tampered tag rejected"), _ => failed("\(name) tampered tag accepted") };
    match A.open(SealedBox[A](nonce: A.Nonce.random(), ciphertext: box.ciphertext, tag: box.tag).expect("box"), using: key, authenticating: aad) { .Err(.AuthenticationFailure) => pass("\(name) wrong nonce rejected"), _ => failed("\(name) wrong nonce accepted") };

    // combined = nonce ‖ ciphertext ‖ tag
    let combined = box.combined;
    check("\(name) combined length", "\(combined.count)", "\(A.nonceSize + 14 + 16)");
    match A.open(SealedBox[A](combined: combined).expect("combined"), using: key, authenticating: aad) { .Ok(p) => check("\(name) combined round trip", hex(p), hex(message)), .Err(_) => failed("\(name) combined round trip") };
    check("\(name) combined too short -> null", "\(SealedBox[A](combined: Array[UInt8](repeating: 0, count: A.nonceSize + 15)).isSome)", "false");
    check("\(name) 15-byte tag -> null", "\(SealedBox[A](nonce: box.nonce, ciphertext: [], tag: Array[UInt8](repeating: 0, count: 15)).isSome)", "false");

    // Fresh nonce per seal; empty and multi-block messages.
    let again = A.seal(message, using: key, authenticating: aad).expect("again");
    check("\(name) random nonces differ", "\(hex(again.nonce.bytes) == hex(box.nonce.bytes))", "false");
    let empty = A.seal(bytes(""), using: key).expect("empty");
    match A.open(empty, using: key) { .Ok(p) => check("\(name) empty message", "\(p.count)", "0"), .Err(_) => failed("\(name) empty message") };
    var large: [UInt8] = [];
    for i in 0..<1000 { large.append(UInt8(truncating: i * 7)); }
    match A.open(A.seal(large, using: key).expect("large"), using: key) { .Ok(p) => check("\(name) 1000-byte round trip", hex(p), hex(large)), .Err(_) => failed("\(name) 1000-byte round trip") };
}

/// Bytes that don't repeat with the block size.
func patterned(count: Int64, start: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    for i in 0..<count { out.append(UInt8(truncating: i * 7 + start + i / 256)); }
    out
}

/// AES-GCM for every length around the eight blocks that are done at once,
/// all outputs in one hash. Expected values from Python's `cryptography`.
func gcmLengths[A](name: String, want: String) where A: AEAD {
    let key = SymmetricKey(bytes: patterned(A.keySize, 1));
    var all = SHA256();
    var lengths: [Int64] = [];
    for n in 0..<290 { lengths.append(n); }
    for n in [1000, 4096, 4097] { lengths.append(n); }
    var opened = true;
    for n in lengths {
        let message = patterned(n, 3);
        let aad = patterned(if n < 290 { n % 50 } else { n }, 5);
        var bytes = Array[UInt8](repeating: 0, count: 10);
        bytes.append(UInt8(truncating: n / 256));
        bytes.append(UInt8(truncating: n));
        let nonce = A.Nonce(bytes: bytes).expect("nonce");
        let (ciphertext, tag) = A.encrypt(message, using: key, nonce: nonce, authenticating: aad).expect("encrypt");
        all.update(ciphertext);
        all.update(tag);
        opened = opened and A.decrypt(ciphertext, tag: tag, using: key, nonce: nonce, authenticating: aad).expect("decrypt") == message;
    }
    check("\(name) at every length", all.finalize().hexString, want);
    check("\(name) opens at every length", "\(opened)", "true");
}

@main
func main() {
    gcmLengths[AES128GCM]("aes-128-gcm", "b9fe7fc88ae810d02524910c4090b32640a10d5db59ae966c423cd08106c77d7");
    gcmLengths[AES192GCM]("aes-192-gcm", "d497ca46a5eb7e6cee2e8587a498d671eac04508a21588375e0f13cac5d47f55");
    gcmLengths[AES256GCM]("aes-256-gcm", "98fd4bbbfe343d8f00af81b9685c5b17592b3b6a5aec7c91ed3d2ff5bac35490");

    // AES block function: FIPS 197 Appendix C.1–C.3. `encrypting` takes
    // four blocks; the other three are zero.
    var block = unhex("00112233445566778899aabbccddeeff");
    block.append(contentsOf: Array[UInt8](repeating: 0, count: 48));
    check("aes-128 block fips197 C.1", hex(sliceOf(AESKey(bytes: unhex("000102030405060708090a0b0c0d0e0f")).encrypting(block)(0..<16))), "69c4e0d86a7b0430d8cdb78070b4c55a");
    check("aes-192 block fips197 C.2", hex(sliceOf(AESKey(bytes: unhex("000102030405060708090a0b0c0d0e0f1011121314151617")).encrypting(block)(0..<16))), "dda97ca4864cdfe06eaf70a0ec0d7191");
    check("aes-256 block fips197 C.3", hex(sliceOf(AESKey(bytes: unhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")).encrypting(block)(0..<16))), "8ea2b7ca516745bfeafc49904b496089");
    // The same block in all four positions encrypts the same way.
    var four: [UInt8] = [];
    for _ in 0..<4 { four.append(contentsOf: unhex("00112233445566778899aabbccddeeff")); }
    let fourOut = AESKey(bytes: unhex("000102030405060708090a0b0c0d0e0f")).encrypting(four);
    check("aes four-block batch", hex(sliceOf(fourOut(48..<64))), "69c4e0d86a7b0430d8cdb78070b4c55a");

    // AES-GCM: the GCM specification's test cases 1–4 (AES-128) and 13, 14, 16 (AES-256),
    // each confirmed against OpenSSL 3
    aesVector("gcm spec 1", "00000000000000000000000000000000", "000000000000000000000000", "", "", "58e2fccefa7e3061367f1d57a4e7455a");
    aesVector("gcm spec 2", "00000000000000000000000000000000", "000000000000000000000000", "00000000000000000000000000000000", "", "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf");
    aesVector("gcm spec 3", "feffe9928665731c6d6a8f9467308308", "cafebabefacedbaddecaf888", "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255", "", "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091473f59854d5c2af327cd64a62cf35abd2ba6fab4");
    aesVector("gcm spec 4", "feffe9928665731c6d6a8f9467308308", "cafebabefacedbaddecaf888", "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39", "feedfacedeadbeeffeedfacedeadbeefabaddad2", "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e0915bc94fbc3221a5db94fae95ae7121a47");
    aesVector("gcm spec 13", "0000000000000000000000000000000000000000000000000000000000000000", "000000000000000000000000", "", "", "530f8afbc74536b9a963b4f1c4cb738b");
    aesVector("gcm spec 14", "0000000000000000000000000000000000000000000000000000000000000000", "000000000000000000000000", "00000000000000000000000000000000", "", "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919");
    aesVector("gcm spec 16", "feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308", "cafebabefacedbaddecaf888", "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39", "feedfacedeadbeeffeedfacedeadbeefabaddad2", "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f66276fc6ece0f4e1768cddf8853bb2d551b");
    // Every key size across block boundaries (expected values from OpenSSL 3)
    aesVector("aes-128-gcm 1-byte message, 0-byte aad", "10171e252c333a41484f565d646b7279", "000306090c0f1215181b1e21", "01", "", "a8f75168b0cd76b84a1fda647603dc00ae");
    aesVector("aes-128-gcm 15-byte message, 3-byte aad", "11181f262d343b424950575e656c737a", "0104070a0d101316191c1f22", "01060b10151a1f24292e33383d4247", "020d18", "ac70dbd5a6860333ce1d3fc40964a970ed41308310ba9eb89f48ce083856bd");
    aesVector("aes-128-gcm 17-byte message, 16-byte aad", "121920272e353c434a51585f666d747b", "0205080b0e1114171a1d2023", "01060b10151a1f24292e33383d42474c51", "020d18232e39444f5a65707b86919ca7", "8ce37a688909f5362ff453edf02a630d3f45107038225b3d78598b049b3d1b40d3");
    aesVector("aes-128-gcm 63-byte message, 20-byte aad", "131a21282f363d444b525960676e757c", "0306090c0f1215181b1e2124", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d3237", "020d18232e39444f5a65707b86919ca7b2bdc8d3", "5db3f1059b3c65edddef61ce186f3bdbb09805a3f05331e5f6c69f2d6630f933645fd0fd185ab483891f2e64a0352637d3c4ffb395ad8665c224681bfbc6e70d99546e0bf81ae3cd971dab4aed7ac4");
    aesVector("aes-128-gcm 64-byte message, 0-byte aad", "141b222930373e454c535a61686f767d", "04070a0d101316191c1f2225", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c", "", "aee7574e239f0e8a2a38e60ea7f8a72c33faace8a685d9123551bad97efc2fc27bef8feb89bdee219b8b7bded68611f2caa479b8f0a20300ad9d3f979f937683350145db919df0179bd4490c66113dd1");
    aesVector("aes-128-gcm 65-byte message, 13-byte aad", "151c232a31383f464d545b626970777e", "05080b0e1114171a1d202326", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41", "020d18232e39444f5a65707b86", "869899b1cb7d8e83b2820c7f4c6aad96b346728f3f69f0cdd51ec4e560beabf02f193416525e1226732a062e447416564ec472376cc0cbffd5a56e8eb5f8a8af642d746447a839c2fafcdb53d894151436");
    aesVector("aes-128-gcm 200-byte message, 33-byte aad", "161d242b323940474e555c636a71787f", "06090c0f1215181b1e212427", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4", "020d18232e39444f5a65707b86919ca7b2bdc8d3dee9f4ff0a15202b36414c5762", "b3b69b13e1e1d8fa565d1d28cb3b86339fbd241d6180364e71fda18c0ffa3ff908029d7ceacda64b9aeb2e0b2e3e19476ed01fb6b1343563452dc1d26525bfc4837778718a4024cd7a598719602caee493af6c10c7e5ea1deade7564da795b587a2b35e6e0204e7cab0b23ec38d28ebaad6487ee0db2dd46109f2414c65afb8e1f01d3fe39f76f99b2f0d3ad17b64448b1534f01b83240c522bb15e6c71a0b922730355ec42a6d95e99e9970ce8f7180127aa6a4faefd28e9aba8f64f79590ddc777165da6921ecf7533396fba33a5946220c1d9f39130c0");
    aesVector("aes-128-gcm 257-byte message, 1-byte aad", "171e252c333a41484f565d646b727980", "070a0d101316191c1f222528", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4e9eef3f8fd02070c11161b20252a2f34393e43484d52575c61666b70757a7f84898e93989da2a7acb1b6bbc0c5cacfd4d9dee3e8edf2f7fc01", "02", "1f0f4033f574bfc662833324eaa48d13bd05c678aef979fe63796fbdf42a626b721ad2f5e5e9f71a244166ef9ec243b286bdb2187b0195b84203e839e10785e9a886f1a0d8d0b617871bf88a82bb5669442a4e22cd3c32898b8d19af9977acfdd20eefbc46596768f1f3e7bd033a051fa97001cd1793ce73db8f35c636f4d8e74d5f46167307f660ccbef887bc62d72a329325630a1ea03b77d616716a2adc361404ca5663ef092ada44db81761e627e0b3b0c40dc326e4e53537ad8c673cb8019d9177fad26e88b5a98c0ce0d85f9190b86f0add8528b17a9ed97d6c4ee46a24d95ee3df38f872fa42b0c1335b48995123cd455eb39f67d26be5876a7d80108c49ec3f22d18cf4529b23e31337ea735e7");
    aesVector("aes-192-gcm 1-byte message, 0-byte aad", "181f262d343b424950575e656c737a81888f969da4abb2b9", "000306090c0f1215181b1e21", "01", "", "8d7d35bb98eb8c93f8a9e8ea581844c037");
    aesVector("aes-192-gcm 15-byte message, 3-byte aad", "1920272e353c434a51585f666d747b828990979ea5acb3ba", "0104070a0d101316191c1f22", "01060b10151a1f24292e33383d4247", "020d18", "a8a9491462edc2c8413d20d8f675dc80af2c7dbbea77d97c5c94c0890a0aa8");
    aesVector("aes-192-gcm 17-byte message, 16-byte aad", "1a21282f363d444b525960676e757c838a91989fa6adb4bb", "0205080b0e1114171a1d2023", "01060b10151a1f24292e33383d42474c51", "020d18232e39444f5a65707b86919ca7", "4136779d41a8aca3bbd71a2bd34b9a098180a679aa5f46d28d942e1ba3a02dd620");
    aesVector("aes-192-gcm 63-byte message, 20-byte aad", "1b222930373e454c535a61686f767d848b9299a0a7aeb5bc", "0306090c0f1215181b1e2124", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d3237", "020d18232e39444f5a65707b86919ca7b2bdc8d3", "f53739c9bd5224c31347df2bda7f4e3bcb8b2f1cc5a9f201016c161aad6aa10b35760f220f2d3fade795324df27df84ac9e3d391457509ff34ea1cb5ae9e45bd70697b6536c2a1c654cbc2abf3592a");
    aesVector("aes-192-gcm 64-byte message, 0-byte aad", "1c232a31383f464d545b626970777e858c939aa1a8afb6bd", "04070a0d101316191c1f2225", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c", "", "a4387c3edad8eacd41853fd924cd2e6e54987cd35f2cf6effe9aecb098f7a705fd56e2fd0bf0b61ad6d5ff6967d913d79ff9228bd79bd066bd09e79682636dc3bd39e67dc4274579ef7a2e845028642c");
    aesVector("aes-192-gcm 65-byte message, 13-byte aad", "1d242b323940474e555c636a71787f868d949ba2a9b0b7be", "05080b0e1114171a1d202326", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41", "020d18232e39444f5a65707b86", "9ccbdd08f86fb9d70eb35208c00ba0cac62f185f0b3b28b3fa63e7933c701ffcc281eab43a89c8cc8e9d1d03c10c9d84a86878f7486284e03902cd118cfe3bedd047bfccef76fab9653929a946794101cd");
    aesVector("aes-192-gcm 200-byte message, 33-byte aad", "1e252c333a41484f565d646b727980878e959ca3aab1b8bf", "06090c0f1215181b1e212427", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4", "020d18232e39444f5a65707b86919ca7b2bdc8d3dee9f4ff0a15202b36414c5762", "83f6ac2e62dbb1343cf9f997cd496dd16211125800cd14c28f6bdeab73238a9864b3576d3d3481e85813c43cedac462a6788ed189ba4668e6c6f11e7fab3eadf2c672967d8a73e3b23fa39df6db16ee73acea917b4c626952645d81d765f0743e06a0ba8ca62480442f0c2c9f124afd4843a81697b33b86151f163bb01efdbc7387363da5974cee00b85ba97a5548f4da32a555c303935fbe4b1d72f2408e3f717448396dc143d66d64686eb52bfcaa1b583512cd1a15a92258e61a6ee118e4b0678cefae9a76060258db35da509984e7cf467b7df3471fa");
    aesVector("aes-192-gcm 257-byte message, 1-byte aad", "1f262d343b424950575e656c737a81888f969da4abb2b9c0", "070a0d101316191c1f222528", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4e9eef3f8fd02070c11161b20252a2f34393e43484d52575c61666b70757a7f84898e93989da2a7acb1b6bbc0c5cacfd4d9dee3e8edf2f7fc01", "02", "b4007e1fd7fee7c6c4588d020cea7cd9f3aa16d13bd9b0e98ca7daf3025258df5c4768cdf70d57d331f378a4478dc02fa45c7df2d5c5b1b0e99b6957724ee64092466256d8582a94523c5d0b858dad21584bc146b5b786ed23ef7fba4784a495155e8c382269278b23183a57fd78a970929e4db8f1590eb515d7f897912b65e54efab0aaee2359e5088c4cb25d38235f49eecbf47488c077190008969aed410b42cf6838e7100810cf02327250dc682dab98bcbb049f0226794e9f6bf741f662c02afa311939d347d9c07967fddef75a6c59914e5ecbd53c6b2ddb50c69b8ef23b6acb1a6fb53693b7754747038d872771ae62872ea98de5e81bdc64d156f79bf072904dce5252be87e819e7539a67c92b");
    aesVector("aes-256-gcm 1-byte message, 0-byte aad", "20272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f9", "000306090c0f1215181b1e21", "01", "", "c4266ffd1b6b1c0d3ec7c77faf4bc390ec");
    aesVector("aes-256-gcm 15-byte message, 3-byte aad", "21282f363d444b525960676e757c838a91989fa6adb4bbc2c9d0d7dee5ecf3fa", "0104070a0d101316191c1f22", "01060b10151a1f24292e33383d4247", "020d18", "a1c319df8cac73dfc2ee267e8f7ab6e75ee5eb9bc57d979ba19f8835ccee0e");
    aesVector("aes-256-gcm 17-byte message, 16-byte aad", "222930373e454c535a61686f767d848b9299a0a7aeb5bcc3cad1d8dfe6edf4fb", "0205080b0e1114171a1d2023", "01060b10151a1f24292e33383d42474c51", "020d18232e39444f5a65707b86919ca7", "76773512d1508265eec15e5dcb74353445c2515aa175f2b5e755f5d8392bcd6da1");
    aesVector("aes-256-gcm 63-byte message, 20-byte aad", "232a31383f464d545b626970777e858c939aa1a8afb6bdc4cbd2d9e0e7eef5fc", "0306090c0f1215181b1e2124", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d3237", "020d18232e39444f5a65707b86919ca7b2bdc8d3", "591cf9f80f78c7376f94c57f611816033c0cec4f6ba9941be38e0dd5d793b24479fc9050c34ec5bab1343bba0d7dc26c5b9d48ab01732f3b9bc67091e90f3166820169096d2ee4ae3a83aa5e172210");
    aesVector("aes-256-gcm 64-byte message, 0-byte aad", "242b323940474e555c636a71787f868d949ba2a9b0b7bec5ccd3dae1e8eff6fd", "04070a0d101316191c1f2225", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c", "", "00d72a15425e43191fa93efcf0e9c78e6d60d0076e985e6d661ddf9275da4af2044f86cc541f3fffbba592d87e39c12fa5dc9510a364bf4b795c491c70fcd0d995864339744f5d1b027085b78b8565b7");
    aesVector("aes-256-gcm 65-byte message, 13-byte aad", "252c333a41484f565d646b727980878e959ca3aab1b8bfc6cdd4dbe2e9f0f7fe", "05080b0e1114171a1d202326", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41", "020d18232e39444f5a65707b86", "3a9c310b1cb21f6fa1c59b9f5cae3039a94111cd10b1e788792d893706f05484486b78742b78a9905273a32198fa8700f2419ee9fa2ca45941e096a20d4727caa1835407edcbd6c8a9f709f522a617bb05");
    aesVector("aes-256-gcm 200-byte message, 33-byte aad", "262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff", "06090c0f1215181b1e212427", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4", "020d18232e39444f5a65707b86919ca7b2bdc8d3dee9f4ff0a15202b36414c5762", "9b2a28aa0c4e0df4f142d533ef88ba20ca70f1ea138569f36c43892967e938bda7c2e08a1bb7ec08b1cd5b0118be2e4224186f1b066886c2214d3d759d9bde74017a3e783b7e537ed29d7ba39cb6b7d3c90f6629d63f0885cadda8d4c52486362fed0d076e69f4ceeac39c071e0dd46c08bcebf59f49db33536285bf3bab14d2c7e8f04d2432c574b2936214d7c6bc66a493de481c0cafc1113ef67da570c86d60d6d13a64e71ecf3ea8f9886243586967a5c2a2e76af00ef09ca69c984a766868d4b7ef7faefdf76a1470aaf5ed1b657cf395bb4f6eef23");
    aesVector("aes-256-gcm 257-byte message, 1-byte aad", "272e353c434a51585f666d747b828990979ea5acb3bac1c8cfd6dde4ebf2f900", "070a0d101316191c1f222528", "01060b10151a1f24292e33383d42474c51565b60656a6f74797e83888d92979ca1a6abb0b5babfc4c9ced3d8dde2e7ecf1f6fb00050a0f14191e23282d32373c41464b50555a5f64696e73787d82878c91969ba0a5aaafb4b9bec3c8cdd2d7dce1e6ebf0f5faff04090e13181d22272c31363b40454a4f54595e63686d72777c81868b90959a9fa4a9aeb3b8bdc2c7ccd1d6dbe0e5eaeff4f9fe03080d12171c21262b30353a3f44494e53585d62676c71767b80858a8f94999ea3a8adb2b7bcc1c6cbd0d5dadfe4e9eef3f8fd02070c11161b20252a2f34393e43484d52575c61666b70757a7f84898e93989da2a7acb1b6bbc0c5cacfd4d9dee3e8edf2f7fc01", "02", "5931c2ed439356fdef028aa43d6e2ab320ce475b6bb72d670e00b33a07dd4a6b4c49904807d38b9f56546dcdfaad7bef187c3c6a6faedd61a250ffddc6ec214b37b1a3fe582477b98073d7ad1615bb0d37a3e42282c5e67678363910d117ea3648bfc2ab91cb8fce15d0378d4b4fa95f8ed2ba5408101b265734edfc55ca737b258687042d9a4b2eb6e4521e99b98cf3e6e29cad395c2b82ff1d3a72be7ea3b23271f48b86d62d273ebb0045da9c8a44973edf60241453df19de2319e34f50d94798f452f5771960a27247b396c1cb9fcf4eadfbcf8920689d922b1d1f99b246c1d0153932076ce5dbbaca71d2d0283c724abca966d409fa7eb42555252cdd881c214d010a09938da9f3e92c81ad61e946");

    // XChaCha20-Poly1305: draft-irtf-cfrg-xchacha-03 §A.3.1
    let xKey = SymmetricKey(bytes: unhex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"));
    let xNonce = XNonce(bytes: unhex("404142434445464748494a4b4c4d4e4f5051525354555657")).expect("xnonce");
    sealVector[XChaCha20Poly1305]("xchacha20-poly1305 draft A.3.1", xKey, xNonce,
        bytes("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."),
        unhex("50515253c0c1c2c3c4c5c6c7"),
        "bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff921f9664c97637da9768812f615c68b13b52ec0875924c1c7987947deafd8780acf49");
    check("xnonce is 24 bytes", "\(XNonce.random().bytes.count) \(XNonce(bytes: Array[UInt8](repeating: 0, count: 12)).isSome)", "24 false");

    protocolChecks[ChaCha20Poly1305]("chacha20-poly1305");
    protocolChecks[XChaCha20Poly1305]("xchacha20-poly1305");
    protocolChecks[AES128GCM]("aes-128-gcm");
    protocolChecks[AES192GCM]("aes-192-gcm");
    protocolChecks[AES256GCM]("aes-256-gcm");
}
