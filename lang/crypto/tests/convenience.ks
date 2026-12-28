// Checks for the parts of crypto that put its primitives together: key sets,
// encryption with a password, and hashing streams and files. Expected values
// were made with Python's `cryptography`, `hashlib` and `hmac`.

module crypto.tests.convenience

import crypto.aead.(AEADKeySet, AES128GCM, XChaCha20Poly1305)
import crypto.digest.(DigestOutput, SHA256, SHA3_256)
import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)
import crypto.password.(PasswordBox)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func unhex(text: String) -> Array[UInt8] { DigestOutput(hex: text).expect("hex").bytes }
func text(result: Array[UInt8] throws CryptoError) -> String {
    match result { .Ok(bytes) => String(fromUtf8: bytes) ?? "not text", .Err(error) => "\(error)" }
}
func flipped(bytes: Array[UInt8], at: Int64) -> Array[UInt8] {
    var out = bytes;
    out(at) = out(at) ^ 1;
    out
}

func keySets() {
    var counting: [UInt8] = [];
    for i in 0..<32 { counting.append(UInt8(truncating: i)); }
    let old = SymmetricKey(bytes: counting);
    let fresh = XChaCha20Poly1305.randomKey();
    let fromPython = unhex("08a712e66465666768696a6b6c6d6e6f707172737475767778797a7b131f9d90924bfaf1e657f8c33c536c0bce01371cd7ce97dd32c35a");

    var keys = AEADKeySet[XChaCha20Poly1305](current: old).expect("set");
    check("key set format", text(keys.open(fromPython)), "old message");
    check("key set current", "\(keys.isCurrent(fromPython))", "true");
    check("key set rotates", "\(keys.rotate(to: fresh).isOk)", "true");
    check("key set opens older", text(keys.open(fromPython)), "old message");
    check("key set older isn't current", "\(keys.isCurrent(fromPython))", "false");
    let sealed = keys.seal("new".bytes, authenticating: "a".bytes).expect("seal");
    check("key set round trip", text(keys.open(sealed, authenticating: "a".bytes)), "new");
    check("key set other aad", text(keys.open(sealed)), "authentication failed");
    check("key set seals with the new key", "\(keys.isCurrent(sealed))", "true");
    let before = AEADKeySet[XChaCha20Poly1305](current: old).expect("set");
    check("key set without the new key", text(before.open(sealed, authenticating: "a".bytes)), "authentication failed");
    let rollout = AEADKeySet[XChaCha20Poly1305](current: old, older: [fresh]).expect("set");
    check("key set during a rollout", text(rollout.open(sealed, authenticating: "a".bytes)), "new");
    check("key set rollout still seals with the old", "\(rollout.isCurrent(fromPython))", "true");
    var stepwise = AEADKeySet[XChaCha20Poly1305](current: old).expect("set");
    check("key set adds an older key", "\(stepwise.add(older: fresh).isOk) \(stepwise.isCurrent(fromPython)) \(text(stepwise.open(sealed, authenticating: "a".bytes)))", "true true new");
    check("key set keeps the current key", "\(stepwise.remove(old))", "false");
    check("key set removes an older key", "\(stepwise.remove(fresh)) \(stepwise.remove(fresh)) \(text(stepwise.open(sealed, authenticating: "a".bytes)))", "true false authentication failed");
    check("key set adds the wrong size", "\(stepwise.add(older: AES128GCM.randomKey()).isOk)", "false");
    check("key set damaged", text(keys.open(flipped(sealed, 40), authenticating: "a".bytes)), "authentication failed");
    check("key set too short", text(keys.open(sealed(0..<43))), "invalid encoding");
    check("key set empty input", text(keys.open(Array[UInt8]())), "invalid encoding");
    check("key set wrong size", "\(AEADKeySet[AES128GCM](current: old).isOk)", "false");
    check("key set wrong older size", "\(AEADKeySet[AES128GCM](current: AES128GCM.randomKey(), older: [old]).isOk)", "false");
    check("key set rotate to wrong size", "\(keys.rotate(to: AES128GCM.randomKey()).isOk)", "false");
}

func passwordBoxes() {
    let fromPython = unhex("01000000400000000200000001000102030405060708090a0b0c0d0e0f98e461f11ef2b924243145eb98816653628ebf85583ab1ab6b270debc6918c5f6465666768696a6b6c6d6e6f707172737475767778797a7b2b1482c41718bbb9ea9f321a7b9bfdf59c6f590e0b9388fe8cf74bb1");
    check("password box format", text(PasswordBox.open(fromPython, password: "hunter2", authenticating: "aad".bytes)), "secret plans");
    check("password box wrong password", text(PasswordBox.open(fromPython, password: "hunter3", authenticating: "aad".bytes)), "incorrect password");
    check("password box other aad", text(PasswordBox.open(fromPython, password: "hunter2")), "authentication failed");
    check("password box damaged end", text(PasswordBox.open(flipped(fromPython, fromPython.count - 1), password: "hunter2", authenticating: "aad".bytes)), "authentication failed");
    check("password box damaged salt", text(PasswordBox.open(flipped(fromPython, 14), password: "hunter2", authenticating: "aad".bytes)), "incorrect password");
    check("password box unknown version", text(PasswordBox.open(flipped(fromPython, 0), password: "hunter2")), "invalid encoding");
    check("password box too short", text(PasswordBox.open(fromPython(0..<100), password: "hunter2")), "invalid encoding");
    var greedy = fromPython;
    greedy(1) = UInt8(truncating: 255);
    check("password box too expensive", text(PasswordBox.open(greedy, password: "hunter2")), "invalid cost parameter");
    var endless = fromPython;
    endless(5) = UInt8(truncating: 255);
    check("password box too slow", text(PasswordBox.open(endless, password: "hunter2")), "invalid cost parameter");

    let sealed = PasswordBox.seal("mine".bytes, password: "pw").expect("seal");
    check("password box length", "\(sealed.count)", "105");
    check("password box round trip", text(PasswordBox.open(sealed, password: "pw")), "mine");
}

func streamsAndFiles() {
    var data: [UInt8] = [];
    for i in 0..<200000 { data.append(UInt8(truncating: i * 7 + i / 256)); }
    let path = "\(Environment.variable("TMPDIR") ?? "/tmp")/kestrel-crypto-\(XChaCha20Poly1305.randomKey().hexString)";
    let _ = File.writeBytes(Path(path), data.asSlice()).expect("write");
    check("hash of a file", SHA256.hash(contentsOfFile: Path(path)).expect("read").hexString, "df0f6306fcfb22cadc19e9868af0728ea9444c363c55ac205c4782a827176d9e");
    var file = File.open(Path(path)).expect("open");
    check("hash of a stream", SHA3_256.hash(contentsOf: file).expect("read").hexString, SHA3_256.hash(data).hexString);
    var again = File.open(Path(path)).expect("open");
    var mac = HMAC[SHA256](key: SymmetricKey(bytes: Array[UInt8](repeating: 0x6b, count: 32)));
    let _ = mac.update(contentsOf: again).expect("read");
    check("hmac of a stream", mac.finalize().hexString, "0260ac53f88e1765c339c8ef400acec50d2b01f394289055b7fe2354e2e949e1");
    let _ = File.remove(Path(path));
    check("hash of a missing file", "\(SHA256.hash(contentsOfFile: Path(path)).isOk)", "false");
}

@main
func main() {
    keySets();
    passwordBoxes();
    streamsAndFiles();
}
