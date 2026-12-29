// Checks for HPKE and the streaming ciphers. The HPKE vectors are those of
// RFC 9180 appendix A (base and PSK modes); the rest come from Python's
// `cryptography`.

module crypto.tests.hpke

import crypto.aead.(AEAD, AES128GCM, AES256GCM, ChaCha20Poly1305, XChaCha20Poly1305, SealingStream, OpeningStream)
import crypto.curve25519.(X25519PrivateKey, X25519PublicKey)
import crypto.digest.(SHA256, SHA384, SHA512, DigestOutput)
import crypto.ec.(P256, P384, P521, ECPrivateKey)
import crypto.error.(CryptoError)
import crypto.hpke.(HPKE, HPKESender, HPKERecipient, HPKEPreSharedKey)
import crypto.key.(SymmetricKey)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func expect(name: String, got: Bool, want: Bool) { check(name, "\(got)", "\(want)"); }
func hex(bytes: Array[UInt8]) -> String { DigestOutput(bytes: bytes).hexString }
func unhex(text: String) -> Array[UInt8] { DigestOutput(hex: text).expect("hex").bytes }

func failure[T](result: &(T throws CryptoError)) -> String where T: not Copyable {
    match result {
        .Ok(_) => "accepted",
        .Err(.AuthenticationFailure) => "AuthenticationFailure",
        .Err(.InvalidEncoding) => "InvalidEncoding",
        .Err(.InvalidKey) => "InvalidKey",
        .Err(.InvalidKeySize) => "InvalidKeySize",
        .Err(.InvalidLength) => "InvalidLength",
        .Err(_) => "another error"
    }
}

/// Seals `message` in pieces of `step` bytes.
func sealedStream[A](key: SymmetricKey, aad: String, message: Array[UInt8], step: Int64) -> Array[UInt8] where A: AEAD {
    var stream = SealingStream[A](key: key, authenticating: aad.bytes).expect("start");
    var out: [UInt8] = [];
    var i: Int64 = 0;
    while i < message.count {
        let end = if i + step < message.count { i + step } else { message.count };
        out.append(contentsOf: stream.update(message(i..<end)).expect("update"));
        i = end;
    }
    out.append(contentsOf: stream.finish().expect("finish"));
    out
}

func openStream[A](key: SymmetricKey, aad: String, sealed: Array[UInt8], step: Int64) -> Array[UInt8] throws CryptoError where A: AEAD {
    var stream = try OpeningStream[A](key: key, authenticating: aad.bytes);
    var out: [UInt8] = [];
    var i: Int64 = 0;
    while i < sealed.count {
        let end = if i + step < sealed.count { i + step } else { sealed.count };
        out.append(contentsOf: try stream.update(sealed(i..<end)));
        i = end;
    }
    out.append(contentsOf: try stream.finish());
    return .Ok(out);
}

func openedStream[A](key: SymmetricKey, aad: String, sealed: Array[UInt8], step: Int64) -> String where A: AEAD {
    match openStream[A](key, aad, sealed, step) { .Ok(message) => hex(message), .Err(_) => "rejected" }
}

func joined(a: &Slice[UInt8], b: &Slice[UInt8]) -> Array[UInt8] {
    var out = a.toOwned();
    out.append(contentsOf: b);
    out
}

func streams() {
    let key = ChaCha20Poly1305.randomKey();
    let chunk: Int64 = 65552;
    for size in [0, 1, 65535, 65536, 65537, 131072, 131073] {
        var message: [UInt8] = [];
        for i in 0..<size { message.append(UInt8(truncating: i * 7 + i / 256)); }
        for step in [1000, 65536, 200000] {
            let sealed = sealedStream[ChaCha20Poly1305](key, "a", message, step);
            let chunks = if size == 0 { 1 } else { (size + 65535) / 65536 };
            check("stream \(size) by \(step) length", "\(sealed.count)", "\(48 + size + 16 * chunks)");
            expect("stream \(size) by \(step) round trip", openStream[ChaCha20Poly1305](key, "a", sealed, step + 1).expect("open") == message, true);
        }
    }
    let message = Array[UInt8](repeating: 9, count: 65536 * 2 + 5);
    let sealed = sealedStream[ChaCha20Poly1305](key, "a", message, 50000);
    let again = sealedStream[ChaCha20Poly1305](key, "a", message, 50000);
    expect("streams are salted", sealed == again, false);
    let first = 48 + chunk;
    let second = first + chunk;
    check("stream cut at a chunk boundary", failure(openStream[ChaCha20Poly1305](key, "a", sealed(0..<second).toOwned(), 5000)), "AuthenticationFailure");
    check("stream cut after the header", failure(openStream[ChaCha20Poly1305](key, "a", sealed(0..<48).toOwned(), 5000)), "AuthenticationFailure");
    check("stream cut inside the header", failure(openStream[ChaCha20Poly1305](key, "a", sealed(0..<20).toOwned(), 5000)), "AuthenticationFailure");
    check("empty input is no stream", failure(openStream[ChaCha20Poly1305](key, "a", Array[UInt8](), 5000)), "AuthenticationFailure");
    check("stream with a byte added", failure(openStream[ChaCha20Poly1305](key, "a", joined(sealed, Array[UInt8](repeating: 0, count: 1)), 5000)), "AuthenticationFailure");
    let swapped = joined(joined(sealed(0..<48), sealed(first..<second)), joined(sealed(48..<first), sealed(second..<sealed.count)));
    check("stream with chunks swapped", failure(openStream[ChaCha20Poly1305](key, "a", swapped, 5000)), "AuthenticationFailure");
    check("stream with a chunk dropped", failure(openStream[ChaCha20Poly1305](key, "a", joined(sealed(0..<first), sealed(second..<sealed.count)), 5000)), "AuthenticationFailure");
    check("stream with another stream's end", failure(openStream[ChaCha20Poly1305](key, "a", joined(sealed(0..<second), again(second..<again.count)), 5000)), "AuthenticationFailure");
    check("stream under another key", failure(openStream[ChaCha20Poly1305](ChaCha20Poly1305.randomKey(), "a", sealed, 5000)), "AuthenticationFailure");
    check("stream with other associated data", failure(openStream[ChaCha20Poly1305](key, "b", sealed, 5000)), "AuthenticationFailure");
    check("stream of another cipher", failure(openStream[XChaCha20Poly1305](key, "a", sealed, 5000)), "AuthenticationFailure");
    check("stream key of the wrong size", failure(SealingStream[AES128GCM](key: key)), "InvalidKeySize");
    var damaged = sealed;
    damaged(100) = damaged(100) ^ 1;
    var stream = OpeningStream[ChaCha20Poly1305](key: key, authenticating: "a".bytes).expect("start");
    check("damaged stream fails", failure(stream.update(damaged)), "AuthenticationFailure");
    check("and stays failed", failure(stream.update(Array[UInt8]())), "AuthenticationFailure");
    check("to the end", failure(stream.finish()), "AuthenticationFailure");
}

func misuse() {
    let key = X25519PrivateKey.random();
    let sealed = HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].seal("m".bytes, to: key.publicKey, info: "i".bytes, authenticating: "a".bytes).expect("seal");
    check("hpke other info", failure(HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].open(sealed, with: key, info: "j".bytes, authenticating: "a".bytes)), "AuthenticationFailure");
    check("hpke other aad", failure(HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].open(sealed, with: key, info: "i".bytes)), "AuthenticationFailure");
    check("hpke other suite", failure(HPKE[X25519PrivateKey, SHA512, ChaCha20Poly1305].open(sealed, with: key, info: "i".bytes, authenticating: "a".bytes)), "AuthenticationFailure");
    check("hpke other key", failure(HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].open(sealed, with: X25519PrivateKey.random(), info: "i".bytes, authenticating: "a".bytes)), "AuthenticationFailure");
    check("hpke too short", failure(HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].open(sealed(0..<47), with: key)), "InvalidEncoding");
    let lowOrder = X25519PublicKey(bytes: Array[UInt8](repeating: 0, count: 32)).expect("key");
    check("hpke low-order key", failure(HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].seal("m".bytes, to: lowOrder)), "InvalidKey");
    let ec = ECPrivateKey[P256].random();
    check("hpke point not on the curve", failure(HPKERecipient[ECPrivateKey[P256], SHA256, AES128GCM](encapsulatedKey: joined("\u{4}".bytes, Array[UInt8](repeating: 1, count: 64)), key: ec)), "InvalidKey");
    expect("psk under 32 bytes", HPKEPreSharedKey(key: SymmetricKey(bytes: Array[UInt8](repeating: 1, count: 31)), identifier: "id".bytes).isSome, false);
    expect("psk without a name", HPKEPreSharedKey(key: SymmetricKey.random(), identifier: Array[UInt8]()).isSome, false);

    var sender = HPKESender[X25519PrivateKey, SHA256, AES128GCM](to: key.publicKey).expect("sender");
    var recipient = HPKERecipient[X25519PrivateKey, SHA256, AES128GCM](encapsulatedKey: sender.encapsulatedKey, key: key).expect("recipient");
    let first = sender.seal("1".bytes).expect("seal");
    let second = sender.seal("2".bytes).expect("seal");
    check("hpke out of order", failure(recipient.open(second)), "AuthenticationFailure");
    check("hpke then in order", hex(recipient.open(first).expect("open")) + hex(recipient.open(second).expect("open")), "3132");
    check("hpke export too long", failure(sender.exportSecret(context: "c".bytes, length: 8161)), "InvalidLength");
    expect("hpke exports agree", sender.exportSecret(context: "c".bytes, length: 20).expect("export") == recipient.exportSecret(context: "c".bytes, length: 20).expect("export"), true);
}

func vectorsA_1_1() {
    let recipientKey = X25519PrivateKey(hex: "4612c550263fc8ad58375df3f557aac531d26850903e55a9f23f21d8534e8ac8").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[X25519PrivateKey, SHA256, AES128GCM](encapsulated: X25519PrivateKey.encapsulateSecret(to: recipientKey.publicKey, ephemeral: X25519PrivateKey(hex: "52c4a758a802cd8b936eceea314432798d5baf2d7e9235dc084ab1b9cfa2f736").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.1.1 encapsulated key", hex(sender.encapsulatedKey), "37fda3567bdbd628e88668c3c8d7e97d1d1253b6d4ea6d44c150f741f1bf4431");
    var recipient = HPKERecipient[X25519PrivateKey, SHA256, AES128GCM](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.1.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "f938558b5d72f1a23810b4be2ab4f84331acc02fc97babc53a52ae8218a355a96d8770ac83d07bea87e13c512a",
            1 => "af2d7e9ac9ae7e270f46ba1f975be53c09f8d875bdc8535458c2494e8a6eab251c03d0c22a56b8ca42c2063b84",
            2 => "498dfcabd92e8acedc281e85af1cb4e3e31c7dc394a1ca20e173cb72516491588d96a19ad4a683518973dcc180",
            4 => "583bd32bc67a5994bb8ceaca813d369bca7b2a42408cddef5e22f880b631215a09fc0012bc69fccaa251c0246d",
            255 => "7175db9717964058640a3a11fb9007941a5d1757fda1a6935c805c21af32505bf106deefec4a49ac38d71c9e0a",
            256 => "957f9800542b0b8891badb026d79cc54597cb2d225b54c00c5238c25d05c30e3fbeda97d2e0e1aba483a2df9f2",
            _ => ""
        };
        if want != "" { check("rfc9180 A.1.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.1.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "3853fe2b4035195a573ffc53856e77058e15d9ea064de3e59f4961d0095250ee");
    check("rfc9180 A.1.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "2e8f0b54673c7029649d4eb9d5e33bf1872cf76d623ff164ac185da9e88c21a5");
    check("rfc9180 A.1.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "e9e43065102c3836401bed8c3c3c75ae46be1639869391d62c61f1ec7af54931");
}

func vectorsA_2_1() {
    let recipientKey = X25519PrivateKey(hex: "8057991eef8f1f1af18f4a9491d16a1ce333f695d4db8e38da75975c4478e0fb").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[X25519PrivateKey, SHA256, ChaCha20Poly1305](encapsulated: X25519PrivateKey.encapsulateSecret(to: recipientKey.publicKey, ephemeral: X25519PrivateKey(hex: "f4ec9b33b792c372c1d2c2063507b684ef925b8c75a42dbcbf57d63ccd381600").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.2.1 encapsulated key", hex(sender.encapsulatedKey), "1afa08d3dec047a643885163f1180476fa7ddb54c6a8029ea33f95796bf2ac4a");
    var recipient = HPKERecipient[X25519PrivateKey, SHA256, ChaCha20Poly1305](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.2.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "1c5250d8034ec2b784ba2cfd69dbdb8af406cfe3ff938e131f0def8c8b60b4db21993c62ce81883d2dd1b51a28",
            1 => "6b53c051e4199c518de79594e1c4ab18b96f081549d45ce015be002090bb119e85285337cc95ba5f59992dc98c",
            2 => "71146bd6795ccc9c49ce25dda112a48f202ad220559502cef1f34271e0cb4b02b4f10ecac6f48c32f878fae86b",
            4 => "63357a2aa291f5a4e5f27db6baa2af8cf77427c7c1a909e0b37214dd47db122bb153495ff0b02e9e54a50dbe16",
            255 => "18ab939d63ddec9f6ac2b60d61d36a7375d2070c9b683861110757062c52b8880a5f6b3936da9cd6c23ef2a95c",
            256 => "7a4a13e9ef23978e2c520fd4d2e757514ae160cd0cd05e556ef692370ca53076214c0c40d4c728d6ed9e727a5b",
            _ => ""
        };
        if want != "" { check("rfc9180 A.2.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.2.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "4bbd6243b8bb54cec311fac9df81841b6fd61f56538a775e7c80a9f40160606e");
    check("rfc9180 A.2.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "8c1df14732580e5501b00f82b10a1647b40713191b7c1240ac80e2b68808ba69");
    check("rfc9180 A.2.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "5acb09211139c43b3090489a9da433e8a30ee7188ba8b0a9a1ccf0c229283e53");
}

func vectorsA_3_1() {
    let recipientKey = ECPrivateKey[P256](hex: "f3ce7fdae57e1a310d87f1ebbde6f328be0a99cdbcadf4d6589cf29de4b8ffd2").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[ECPrivateKey[P256], SHA256, AES128GCM](encapsulated: ECPrivateKey[P256].encapsulateSecret(to: recipientKey.publicKey, ephemeral: ECPrivateKey[P256](hex: "4995788ef4b9d6132b249ce59a77281493eb39af373d236a1fe415cb0c2d7beb").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.3.1 encapsulated key", hex(sender.encapsulatedKey), "04a92719c6195d5085104f469a8b9814d5838ff72b60501e2c4466e5e67b325ac98536d7b61a1af4b78e5b7f951c0900be863c403ce65c9bfcb9382657222d18c4");
    var recipient = HPKERecipient[ECPrivateKey[P256], SHA256, AES128GCM](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.3.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "5ad590bb8baa577f8619db35a36311226a896e7342a6d836d8b7bcd2f20b6c7f9076ac232e3ab2523f39513434",
            1 => "fa6f037b47fc21826b610172ca9637e82d6e5801eb31cbd3748271affd4ecb06646e0329cbdf3c3cd655b28e82",
            2 => "895cabfac50ce6c6eb02ffe6c048bf53b7f7be9a91fc559402cbc5b8dcaeb52b2ccc93e466c28fb55fed7a7fec",
            4 => "8787491ee8df99bc99a246c4b3216d3d57ab5076e18fa27133f520703bc70ec999dd36ce042e44f0c3169a6a8f",
            255 => "2ad71c85bf3f45c6eca301426289854b31448bcf8a8ccb1deef3ebd87f60848aa53c538c30a4dac71d619ee2cd",
            256 => "10f179686aa2caec1758c8e554513f16472bd0a11e2a907dde0b212cbe87d74f367f8ffe5e41cd3e9962a6afb2",
            _ => ""
        };
        if want != "" { check("rfc9180 A.3.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.3.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "5e9bc3d236e1911d95e65b576a8a86d478fb827e8bdfe77b741b289890490d4d");
    check("rfc9180 A.3.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "6cff87658931bda83dc857e6353efe4987a201b849658d9b047aab4cf216e796");
    check("rfc9180 A.3.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "d8f1ea7942adbba7412c6d431c62d01371ea476b823eb697e1f6e6cae1dab85a");
}

func vectorsA_4_1() {
    let recipientKey = ECPrivateKey[P256](hex: "3ac8530ad1b01885960fab38cf3cdc4f7aef121eaa239f222623614b4079fb38").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[ECPrivateKey[P256], SHA512, AES128GCM](encapsulated: ECPrivateKey[P256].encapsulateSecret(to: recipientKey.publicKey, ephemeral: ECPrivateKey[P256](hex: "2292bf14bb6e15b8c81a0f45b7a6e93e32d830e48cca702e0affcfb4d07e1b5c").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.4.1 encapsulated key", hex(sender.encapsulatedKey), "0493ed86735bdfb978cc055c98b45695ad7ce61ce748f4dd63c525a3b8d53a15565c6897888070070c1579db1f86aaa56deb8297e64db7e8924e72866f9a472580");
    var recipient = HPKERecipient[ECPrivateKey[P256], SHA512, AES128GCM](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.4.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "d3cf4984931484a080f74c1bb2a6782700dc1fef9abe8442e44a6f09044c88907200b332003543754eb51917ba",
            1 => "d14414555a47269dfead9fbf26abb303365e40709a4ed16eaefe1f2070f1ddeb1bdd94d9e41186f124e0acc62d",
            2 => "9bba136cade5c4069707ba91a61932e2cbedda2d9c7bdc33515aa01dd0e0f7e9d3579bf4016dec37da4aafa800",
            4 => "a531c0655342be013bf32112951f8df1da643602f1866749519f5dcb09cc68432579de305a77e6864e862a7600",
            255 => "be5da649469efbad0fb950366a82a73fefeda5f652ec7d3731fac6c4ffa21a7004d2ab8a04e13621bd3629547d",
            256 => "62092672f5328a0dde095e57435edf7457ace60b26ee44c9291110ec135cb0e14b85594e4fea11247d937deb62",
            _ => ""
        };
        if want != "" { check("rfc9180 A.4.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.4.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "a32186b8946f61aeead1c093fe614945f85833b165b28c46bf271abf16b57208");
    check("rfc9180 A.4.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "84998b304a0ea2f11809398755f0abd5f9d2c141d1822def79dd15c194803c2a");
    check("rfc9180 A.4.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "93fb9411430b2cfa2cf0bed448c46922a5be9beff20e2e621df7e4655852edbc");
}

func vectorsA_5_1() {
    let recipientKey = ECPrivateKey[P256](hex: "a4d1c55836aa30f9b3fbb6ac98d338c877c2867dd3a77396d13f68d3ab150d3b").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[ECPrivateKey[P256], SHA256, ChaCha20Poly1305](encapsulated: ECPrivateKey[P256].encapsulateSecret(to: recipientKey.publicKey, ephemeral: ECPrivateKey[P256](hex: "7550253e1147aae48839c1f8af80d2770fb7a4c763afe7d0afa7e0f42a5b3689").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.5.1 encapsulated key", hex(sender.encapsulatedKey), "04c07836a0206e04e31d8ae99bfd549380b072a1b1b82e563c935c095827824fc1559eac6fb9e3c70cd3193968994e7fe9781aa103f5b50e934b5b2f387e381291");
    var recipient = HPKERecipient[ECPrivateKey[P256], SHA256, ChaCha20Poly1305](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.5.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "6469c41c5c81d3aa85432531ecf6460ec945bde1eb428cb2fedf7a29f5a685b4ccb0d057f03ea2952a27bb458b",
            1 => "f1564199f7e0e110ec9c1bcdde332177fc35c1adf6e57f8d1df24022227ffa8716862dbda2b1dc546c9d114374",
            2 => "39de89728bcb774269f882af8dc5369e4f3d6322d986e872b3a8d074c7c18e8549ff3f85b6d6592ff87c3f310c",
            4 => "bc104a14fbede0cc79eeb826ea0476ce87b9c928c36e5e34dc9b6905d91473ec369a08b1a25d305dd45c6c5f80",
            255 => "8f2814a2c548b3be50259713c6724009e092d37789f6856553d61df23ebc079235f710e6af3c3ca6eaba7c7c6c",
            256 => "b45b69d419a9be7219d8c94365b89ad6951caf4576ea4774ea40e9b7047a09d6537d1aa2f7c12d6ae4b729b4d0",
            _ => ""
        };
        if want != "" { check("rfc9180 A.5.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.5.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "9b13c510416ac977b553bf1741018809c246a695f45eff6d3b0356dbefe1e660");
    check("rfc9180 A.5.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "6c8b7be3a20a5684edecb4253619d9051ce8583baf850e0cb53c402bdcaf8ebb");
    check("rfc9180 A.5.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "477a50d804c7c51941f69b8e32fe8288386ee1a84905fe4938d58972f24ac938");
}

func vectorsA_6_1() {
    let recipientKey = ECPrivateKey[P521](hex: "01462680369ae375e4b3791070a7458ed527842f6a98a79ff5e0d4cbde83c27196a3916956655523a6a2556a7af62c5cadabe2ef9da3760bb21e005202f7b2462847").expect("skR");
    let psk: HPKEPreSharedKey? = null;
    var sender = HPKESender[ECPrivateKey[P521], SHA512, AES256GCM](encapsulated: ECPrivateKey[P521].encapsulateSecret(to: recipientKey.publicKey, ephemeral: ECPrivateKey[P521](hex: "014784c692da35df6ecde98ee43ac425dbdd0969c0c72b42f2e708ab9d535415a8569bdacfcc0a114c85b8e3f26acf4d68115f8c91a66178cdbd03b7bcc5291e374b").expect("skE")).expect("encapsulate"), info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("sender");
    check("rfc9180 A.6.1 encapsulated key", hex(sender.encapsulatedKey), "040138b385ca16bb0d5fa0c0665fbbd7e69e3ee29f63991d3e9b5fa740aab8900aaeed46ed73a49055758425a0ce36507c54b29cc5b85a5cee6bae0cf1c21f2731ece2013dc3fb7c8d21654bb161b463962ca19e8c654ff24c94dd2898de12051f1ed0692237fb02b2f8d1dc1c73e9b366b529eb436e98a996ee522aef863dd5739d2f29b0");
    var recipient = HPKERecipient[ECPrivateKey[P521], SHA512, AES256GCM](encapsulatedKey: sender.encapsulatedKey, key: recipientKey, info: unhex("4f6465206f6e2061204772656369616e2055726e"), preSharedKey: psk).expect("recipient");
    let message = unhex("4265617574792069732074727574682c20747275746820626561757479");
    for i in 0..<257 {
        let aad = "Count-\(i)".bytes;
        let ciphertext = sender.seal(message, authenticating: aad).expect("seal");
        let opened = hex(recipient.open(ciphertext, authenticating: aad).expect("open"));
        if opened != hex(message) { check("rfc9180 A.6.1 open \(i)", opened, hex(message)); }
        let want = match i {
            0 => "170f8beddfe949b75ef9c387e201baf4132fa7374593dfafa90768788b7b2b200aafcc6d80ea4c795a7c5b841a",
            1 => "d9ee248e220ca24ac00bbbe7e221a832e4f7fa64c4fbab3945b6f3af0c5ecd5e16815b328be4954a05fd352256",
            2 => "142cf1e02d1f58d9285f2af7dcfa44f7c3f2d15c73d460c48c6e0e506a3144bae35284e7e221105b61d24e1c7a",
            4 => "3bb3a5a07100e5a12805327bf3b152df728b1c1be75a9fd2cb2bf5eac0cca1fb80addb37eb2a32938c7268e3e5",
            255 => "4f268d0930f8d50b8fd9d0f26657ba25b5cb08b308c92e33382f369c768b558e113ac95a4c70dd60909ad1adc7",
            256 => "dbbfc44ae037864e75f136e8b4b4123351d480e6619ae0e0ae437f036f2f8f1ef677686323977a1ccbb4b4f16a",
            _ => ""
        };
        if want != "" { check("rfc9180 A.6.1 message \(i)", hex(ciphertext), want); }
    }
    check("rfc9180 A.6.1 export ", hex(recipient.exportSecret(context: unhex(""), length: 32).expect("export").bytes), "05e2e5bd9f0c30832b80a279ff211cc65eceb0d97001524085d609ead60d0412");
    check("rfc9180 A.6.1 export 00", hex(recipient.exportSecret(context: unhex("00"), length: 32).expect("export").bytes), "fca69744bb537f5b7a1596dbf34eaa8d84bf2e3ee7f1a155d41bd3624aa92b63");
    check("rfc9180 A.6.1 export 54657374436f6e74657874", hex(recipient.exportSecret(context: unhex("54657374436f6e74657874"), length: 32).expect("export").bytes), "f389beaac6fcf6c0d9376e20f97e364f0609a88f1bc76d7328e9104df8477013");
}

@main
func main() {
    vectorsA_1_1();
    vectorsA_2_1();
    vectorsA_3_1();
    vectorsA_4_1();
    vectorsA_5_1();
    vectorsA_6_1();
    let key0 = X25519PrivateKey(hex: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f").expect("key");
    check("hpke open from OpenSSL X25519PrivateKey SHA256 AES128GCM", hex(HPKE[X25519PrivateKey, SHA256, AES128GCM].open(unhex("ea87263e59b21db434ff8d845a411f89f1b95f0cbcd963b006e1de0e38939c2d7fac21b318101c23cb9ac4a5d75cc5095840133e3c5918360507e35cf062"), with: key0, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key2 = X25519PrivateKey(hex: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f").expect("key");
    check("hpke open from OpenSSL X25519PrivateKey SHA384 AES256GCM", hex(HPKE[X25519PrivateKey, SHA384, AES256GCM].open(unhex("2dd5c26b87e1fd45eb4af34c961722e7e21ca90f95e83031739ec1f2d055d77a0d684b8f26aa2cff2def51458dd224f67e411ef1cf09e94ac21e3f444b11"), with: key2, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key4 = X25519PrivateKey(hex: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f").expect("key");
    check("hpke open from OpenSSL X25519PrivateKey SHA512 ChaCha20Poly1305", hex(HPKE[X25519PrivateKey, SHA512, ChaCha20Poly1305].open(unhex("4f941e24b928b262692051d842ca8a2a26b4795be88bfc1e490458e4b82ffa03f2aeb7d5cfa5b57e74ea2fdc908074cd2e11dfff181d873aed7dcd62ea55"), with: key4, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key6 = ECPrivateKey[P384](hex: "9531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b439").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P384] SHA256 AES128GCM", hex(HPKE[ECPrivateKey[P384], SHA256, AES128GCM].open(unhex("041a5682d6d0471e196bdeb987fe8b18ad82b97961f721a5d9c753b265110f0daeb657e6edfa2186f9b691c208048ce339706eded79c310a82ca086b026a0e1ca66b75a96e670d235c39f01243ff9b0a5a79fe558896e3958f6e0e98d0b1f3ffd7cee8f252dbea3052a414bc976cc60af7f12162b5c20d51daa9dcdc8d816a"), with: key6, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key8 = ECPrivateKey[P384](hex: "9531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b439").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P384] SHA384 AES256GCM", hex(HPKE[ECPrivateKey[P384], SHA384, AES256GCM].open(unhex("0452fa2d82fe6f1bdf96011ff4fb8763fc9e55801d7c653ebf621d6c386aecfa0537fcd5e7a7fa58c7b511b00d25591cf022183353a0154cd0cbd5cd0ff83127fe8de0a7212a458ab514a9b6636be4403e4c549b0b71417da1e92f9a1bcf58f004ef2bdd6489835c0d37db49dafb284ef597cbd7f1237ad0149036ef349b06"), with: key8, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key10 = ECPrivateKey[P384](hex: "9531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b439").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P384] SHA512 ChaCha20Poly1305", hex(HPKE[ECPrivateKey[P384], SHA512, ChaCha20Poly1305].open(unhex("04b835117401942ba0ba95ca65d265afbec7cb34228d975444758a8fd3feeb4556b7389b77bf6c0039f3be6207a95d824ffe9126188e7862e44192d6e50f66ebbb3a438961cf680b7bc216b24d9b14e976ea2a93e3855b2c666234356bb8ac3ac4b38707483c7314360bc471fd48777d05df271858aa126f6a24f01dcdf13b"), with: key10, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key12 = ECPrivateKey[P521](hex: "003f90c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed90476").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P521] SHA256 AES128GCM", hex(HPKE[ECPrivateKey[P521], SHA256, AES128GCM].open(unhex("04014dca2b0b948721d8464e16d92a7197ea8931f5fa689440dadd49a0a1f06f1c5df52197e88bbc2946273222ad9b06c9942acfed91af58b88b287c2f09bb563a41a701d00dcdd63f9f9769e88037de2aae3634adeb7eb6527111616e2b34385e4a8584f41e63df8728fb6e3940446b7801d27658bb539c7e533645ab9b6c919c1556a53223f8e26ac4377374fd7372ef58d096eaef5f79231e76dc0aacd98f5de8d4"), with: key12, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key14 = ECPrivateKey[P521](hex: "003f90c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed90476").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P521] SHA384 AES256GCM", hex(HPKE[ECPrivateKey[P521], SHA384, AES256GCM].open(unhex("040189d768b092d6dc6db5d1032381f202034139e464cbf3dffb677192c54cc26c9e3301c80d760b6998be3fcecc4195bdf3278cb38539d86809d18576713bc45d4520012be610103bc98757a235628a26a3163635ccba624b3cc5e5a69821becc9dbf5df4cc04d7708d8e4994da82e92c99fa547b65777bb55ba6f589bc43abc2b23b00276e36a12de27767ef7591953d3aa7fb09ca4f2611bf86f4710e88c63b07fe"), with: key14, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    let key16 = ECPrivateKey[P521](hex: "003f90c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed90476").expect("key");
    check("hpke open from OpenSSL ECPrivateKey[P521] SHA512 ChaCha20Poly1305", hex(HPKE[ECPrivateKey[P521], SHA512, ChaCha20Poly1305].open(unhex("0401e3dbb679f637298b12da7a89053b34835095d9899f268546ae778c83723f9810c80d7d71e37f579b84c8dab49d730ecb15ad04f98314c54c2fba2a11d83853c29300bd32c3e217a579801f13584a5e1f8a17707fc550723464e32a17767c86e6265aa53593fa991aec68c07a67f5617e72cde25610624f41b0a4160e18ad12b560de44afa94c76d1de284e3bff14b7c51604ac9479e8c91e6409f2203009994b74"), with: key16, info: "info".bytes).expect("open")), "61747461636b206174206461776e");
    check("stream ChaCha20Poly1305 from Python, 0 bytes", openedStream[ChaCha20Poly1305](SymmetricKey(hex: "5d108cf25930263938b370a1b5769fa0f1483f95a90d9df2f130d60fcf04bd93").expect("key"), "aad", unhex("f50ae69514da8c659ce2b10cccdaebf955e78e329da5f83bc5a2b8da4c6732dff766dff90803df867d628ea7fcd78d2d08ff332ec9eb6e40452150eb14b6e86d"), 7), "");
    check("stream ChaCha20Poly1305 from Python, 9 bytes", openedStream[ChaCha20Poly1305](SymmetricKey(hex: "5d108cf25930263938b370a1b5769fa0f1483f95a90d9df2f130d60fcf04bd93").expect("key"), "aad", unhex("90d19838b0d7ec0b3e97818ecb96c4db5d4d4da2f47fd9a01870a3287b3ee2343ae4307124d8099c3a4b7037687e922ce10803c1588e64c8dc500e588ca526f09c25502119d4dc69b8"), 7), "73747265616d696e67");
    check("stream AES128GCM from Python, 0 bytes", openedStream[AES128GCM](SymmetricKey(hex: "adbe172296d5234a42b24c6ba4e6ed24").expect("key"), "aad", unhex("ec636a8ac0a1271e5866279238aaf84ed2d6fcb89c32bf777021b169882686d738781479957e1bcf55f1c490578a4d55d2cfd8663030cbed8cae55f54c291aac"), 7), "");
    check("stream AES128GCM from Python, 9 bytes", openedStream[AES128GCM](SymmetricKey(hex: "adbe172296d5234a42b24c6ba4e6ed24").expect("key"), "aad", unhex("58056d8f2fa8edd094ba97ae8b15442ec86aedb336427f14126954702ce07b041891e7ab79eabd34d8e145342bcd2027d4cf996c3cd8156cd2941c3bb53ae6543c608d633b9c86a22e"), 7), "73747265616d696e67");
    streams();
    misuse();
}
