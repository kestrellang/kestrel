// Known-answer checks for the constant-time arithmetic under the P-256
// code: generic Montgomery arithmetic (`crypto.modular`), the unrolled
// P-256 field, the complete point formulas at their edge cases, and
// scalars mod n. Expected values come from Python integers and from
// OpenSSL through Python's `cryptography` package.
//
// The module is under `crypto` so it can reach the package's internals.

module crypto.tests.modular

import crypto.digest.(DigestOutput)
import crypto.modular.(Modulus, limbsFromBytes, bytesFromLimbs, limbsAreLess, limbsAreEqual, limbsAreZero, selectLimbs)
import crypto.ec.(P256, P256Field, CurvePoint, CurveScalar)

func hex(b: Array[UInt8]) -> String { DigestOutput(bytes: b).hexString }
func unhex(s: String) -> Array[UInt8] { DigestOutput(hex: s).expect("hex").bytes }

func pass(name: String) { print("PASS \(name)\n"); }
func check(name: String, got: String, want: String) {
    if got == want { pass(name); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func expect(name: String, got: Bool, want: Bool) {
    if got == want { pass(name); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

/// a·b, a+b, a-b and a⁻¹ modulo `m`, each against the expected value.
func modularCase(name: String, m: Modulus, a: String, b: String, product: String, sum: String, difference: String, inverse: String) {
    let x = m.encoded(limbsFromBytes(unhex(a), m.count));
    let y = m.encoded(limbsFromBytes(unhex(b), m.count));
    check("modulus \(name): round trip", hex(bytesFromLimbs(m.decoded(x))), a);
    check("modulus \(name): product", hex(bytesFromLimbs(m.decoded(m.multiplied(x, y)))), product);
    check("modulus \(name): sum", hex(bytesFromLimbs(m.decoded(m.added(x, y)))), sum);
    check("modulus \(name): difference", hex(bytesFromLimbs(m.decoded(m.subtracted(x, y)))), difference);
    check("modulus \(name): inverse", hex(bytesFromLimbs(m.decoded(m.inverted(x)))), inverse);
}

func fieldCase(name: String, a: String, b: String, product: String, sum: String, difference: String, inverse: String) {
    let x = P256Field(bytes: unhex(a));
    let y = P256Field(bytes: unhex(b));
    check("field \(name): round trip", hex(x.toBytes()), a);
    check("field \(name): product", hex(x.multiplied(by: y).toBytes()), product);
    check("field \(name): sum", hex(x.added(to: y).toBytes()), sum);
    check("field \(name): difference", hex(x.subtracting(y).toBytes()), difference);
    check("field \(name): inverse", hex(x.inverted().toBytes()), inverse);
    expect("field \(name): equal to itself", x.isEqual(to: x) == 1, true);
    expect("field \(name): select", x.selected(y, when: 1).isEqual(to: y) == 1 and x.selected(y, when: 0).isEqual(to: x) == 1, true);
}

/// k · G for a 32-byte big-endian scalar in hex.
func scaled(k: String) -> CurvePoint[P256] { CurvePoint[P256].generator.multiplied(by: unhex(k)) }

/// Affine x ‖ y in hex.
func affineHex(point: CurvePoint[P256]) -> String {
    let (x, y) = point.affine();
    hex(x) + hex(y)
}

func pointCase(name: String, k: String, want: String) {
    let point = scaled(k);
    check("point \(name) · G", affineHex(point), want);
    let (x, y) = point.affine();
    expect("point \(name) · G is on the curve", CurvePoint[P256].decoding(x: x, y: y).isSome, true);
}

@main
func main() {
    // --- generic Montgomery arithmetic, checked against Python integers ---
    let primeModulus = Modulus.fromBytes(unhex("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff"));
    modularCase("p256 prime, random", primeModulus, "a05b372408af022066402c3af4e57c3a4ccf4019c7018dc5907476a50dc99a9c", "28a34374e48d5bd54769afafe0ff88aadbd16ea7767336a7f49ab5025106bf1e", "1d409f8ed1c73c43ca74c7b91f434a42993e15481d397e5b38204247f1ffef30", "c8fe7a98ed3c5df5ada9dbead5e504e528a0aec13d74c46d850f2ba75ed059ba", "77b7f3af2421a64b1ed67c8b13e5f38f70fdd172508e571d9bd9c1a2bcc2db7e", "28ec44e4fd7ced143988a3293807b30af9cab076852bf2b564e54511bc6e14fd");
    modularCase("p256 prime, largest", primeModulus, "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffd", "0000000000000000000000000000000000000000000000000000000000000000", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe");
    modularCase("p256 prime, zero and one", primeModulus, "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000000");
    modularCase("p256 prime, one and largest", primeModulus, "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000002", "0000000000000000000000000000000000000000000000000000000000000001");
    let orderModulus = Modulus.fromBytes(unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"));
    modularCase("p256 order, random", orderModulus, "97e7f752df024581bc011dfbc79a11e62e2c880f4a3ebdc4fb845bf6b3e5431a", "5356d1397429ca10c4352fe90cfbc21bf47a5be1ab3ad409380a14d34cffbd6d", "484d92a492236e137e1ea82821ad7adc88c7aadbd92df4a9c28665ffc336875e", "eb3ec88c532c0f9280364de4d495d40222a6e3f0f57991ce338e70ca00e50087", "449126196ad87b70f7cbee12ba9e4fca39b22c2d9f03e9bbc37a472366e585ad", "f0a3d26998fce4a71c179432fcd77a3ff4c64349f7956e37b74d827ae8e42053");
    modularCase("p256 order, largest", orderModulus, "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc63254f", "0000000000000000000000000000000000000000000000000000000000000000", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550");
    modularCase("p256 order, zero and one", orderModulus, "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "0000000000000000000000000000000000000000000000000000000000000000");
    modularCase("p256 order, one and largest", orderModulus, "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000002", "0000000000000000000000000000000000000000000000000000000000000001");
    let big = Modulus.fromBytes(unhex("fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff9eb"));
    let bigBase = big.encoded(limbsFromBytes(unhex("0000000000c2fdc55bcda6436587bc5b8e3437c44e80fbdd7a20b60b330d19ee2f24bcba06a710213acc4321445746f26b8ce615ec579b2080f4fabf027115c53b77148d400000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000009225b916768c9d224ca68a3c74052617df0f59f85647fdd88e2b130d29a60bb8b66a94b0a10812c7ef2b94326eeb71f73e309f76e16f5110bc4472b706c11731"), 32));
    check("2048-bit power", hex(bytesFromLimbs(big.decoded(big.power(bigBase, limbsFromBytes(unhex("c4dfe10b5eacc24322cbd2e328f35af55a0ff0d09faf5d47364b95f269068740f2ff2d223ee31e8c5a0d299e0e07ff9406818a3b56ffab127ccfe35c0bae05c60000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000162b3d0c6ab296bdfc09cc5c84ef6ad134a5eab32064f783a2747e5f9387f5485bed6a94e2792664507a3d093ddd2b07abe55b4f068e2ee51b1a852f58d60894"), 32))))), "8df6681b165b750dda863fed7ae4d49cfadfa363254e71f94ad89030d748d71747f9a573ada9da0ce9b42b74f3e129a049a8d7c492e8b5ea9ac3bdebd0594d069eed80d6c5812792df792e2af17bd2a9e7af556e31b9917ff2a2535098008ad21e706cf47a227ce83b0536aa94f9b5ee05a5e918e841bf3ea3b62cfaeeedaa22f6915c3a480a2e5d6410762fc4cb10e0747c2b2e76a2aadc322a0673047a84d4f7f4435e7bb5afefa6ea45babbae9285b674f5fbcd12edf3a0534fb7abaa07cf237bf72e4cf84373a49199426026795f7f5fa777d6ed365f029a0eeb85c46c69661d752cc126e3f615410e54a17c644d9687c59294bb228b6c883e419caf7c02");
    check("2048-bit product", hex(bytesFromLimbs(big.decoded(big.multiplied(bigBase, bigBase)))), "1b9567a24d967ed86294713e36981027a7439bf08aa560c528bc93d69989ccc801d69f3039e343a3614c96c70b31511468e33711e8052e4bcab3825205da2d5107d1939a9b868f88a93b5b16567e69372b44fbaf199e7ccb5ab39e879f01c234a98fa8604280055a239616695da6ac82e201ae757a82531eb7e6217fe8df894a711f2ee3969d1d372d84a096a6daff374516db160ea3b8106712bd0f18e2427f9af1c786a3cc685441913b4f9811294b85b3fa75c10772fcb1e1a7cd044bf314d2ac2de5804995de5f9c9f50001fc01f44cf1173910d586151c9d68f105a22e8842f12407d30449ddb9e048e61bb2ef96db0d40f7146f50e06e5c98e11dfdd4a");
    check("2048-bit power of zero exponent", hex(bytesFromLimbs(big.decoded(big.power(bigBase, Array[UInt64](repeating: 0, count: 32))))), "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001");
    check("encoded reduces a value above the modulus", hex(bytesFromLimbs(primeModulus.decoded(primeModulus.encoded(limbsFromBytes(unhex("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"), 4))))), "00000000fffffffeffffffffffffffffffffffff000000000000000000000000");

    // --- the unrolled P-256 field ---
    fieldCase("random", "121ae19f886165e4475e2d616022445d9fb19eca1a3bafcb2b5f407bfd74a24a", "0088801c5824510e4d7eed425b48c4e7fb12ecf2dae460cbaf99d2a1ea005d15", "a8bed2964198880b6cfc008fa6a646b019b633dd9ffbbf09c0a4671fe2244ebd", "12a361bbe085b6f294dd1aa3bb6b09459ac48bbcf5201096daf9131de774ff5f", "11926183303d14d5f9df401f04d97f75a49eb1d73f574eff7bc56dda13744535", "781e0dbcc03d37e91ca5e7776d395b6967495a8b8783f69b30084176694c7dbc");
    fieldCase("largest", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffd", "0000000000000000000000000000000000000000000000000000000000000000", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe");
    fieldCase("zero and one", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000000");
    fieldCase("one and largest", "0000000000000000000000000000000000000000000000000000000000000001", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe", "0000000000000000000000000000000000000000000000000000000000000000", "0000000000000000000000000000000000000000000000000000000000000002", "0000000000000000000000000000000000000000000000000000000000000001");
    fieldCase("2^255 and 2^255", "8000000000000000000000000000000000000000000000000000000000000000", "8000000000000000000000000000000000000000000000000000000000000000", "c0000000800000003fffffffffffffffbfffffffbfffffffc000000000000000", "00000000fffffffeffffffffffffffffffffffff000000000000000000000001", "0000000000000000000000000000000000000000000000000000000000000000", "fffffffd00000006fffffffa0000000400000002fffffffc0000000600000001");
    check("field bytes above p reduce", hex(P256Field(bytes: unhex("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")).toBytes()), "00000000fffffffeffffffffffffffffffffffff000000000000000000000000");
    expect("field decoding rejects p", P256Field.decoding(unhex("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")).isSome, false);
    expect("field decoding accepts p - 1", P256Field.decoding(unhex("ffffffff00000001000000000000000000000000fffffffffffffffffffffffe")).isSome, true);
    expect("field decoding rejects 31 bytes", P256Field.decoding(unhex("00000000000000000000000000000000000000000000000000000000000005")).isSome, false);

    // --- curve points ---
    pointCase("1", "0000000000000000000000000000000000000000000000000000000000000001", "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5");
    pointCase("2", "0000000000000000000000000000000000000000000000000000000000000002", "7cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1");
    pointCase("3", "0000000000000000000000000000000000000000000000000000000000000003", "5ecbe4d1a6330a44c8f7ef951d4bf165e6c6b721efada985fb41661bc6e7fd6c8734640c4998ff7e374b06ce1a64a2ecd82ab036384fb83d9a79b127a27d5032");
    pointCase("15", "000000000000000000000000000000000000000000000000000000000000000f", "f0454dc6971abae7adfb378999888265ae03af92de3a0ef163668c63e59b9d5fb5b93ee3592e2d1f4e6594e51f9643e62a3b21ce75b5fa3f47e59cde0d034f36");
    pointCase("16", "0000000000000000000000000000000000000000000000000000000000000010", "76a94d138a6b41858b821c629836315fcd28392eff6ca038a5eb4787e1277c6ea985fe61341f260e6cb0a1b5e11e87208599a0040fc78baa0e9ddd724b8c5110");
    pointCase("17", "0000000000000000000000000000000000000000000000000000000000000011", "47776904c0f1cc3a9c0984b66f75301a5fa68678f0d64af8ba1abce34738a73eaa005ee6b5b957286231856577648e8381b2804428d5733f32f787ff71f1fcdc");
    pointCase("bde13a4d…", "bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce", "214bb4eb1fe2dbd2dbb0a735242e508b8232c194877a30d5fee3e6d69757c6bf937b1d899af9c3246b190f1901184b4ed37f3ae6fb6fd61a37f26ee7a8b4c0a0");
    pointCase("522b2639…", "522b2639b00f6248e95ff0761ea70f457bb2fc0f5699b3e0473594bd4508c72d", "92923ea46915cd7038e08cba27362f6f680dd348567163426552e9ded59281e1fe2dbf5215eafaf97d2d1d24f1ad856f53d72c93946b46d813baf6757756c1bb");
    pointCase("ffffffff…", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc63254f", "7cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978f888aaee24712fc0d6c26539608bcf244582521ac3167dd661fb4862dd878c2e");
    pointCase("ffffffff…", "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550", "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a");
    check("P + Q", affineHex(scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").added(to: scaled("522b2639b00f6248e95ff0761ea70f457bb2fc0f5699b3e0473594bd4508c72d"))), "a1045ce68d2daaf06d222b658eb54f89848d6d5e19567c282cd910067774f8ab784f40d559f72edd9ddb62a5387bd149347b3ba1927da16a47a6bc82f5f02fa8");
    check("P + P by the addition formula", affineHex(scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").added(to: scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce"))), "2a9544e7553dd089152b83472decbefafbdf5855a1e92569d39983dd03b85413969cc8a1eda0f7bc8664bb401b6d9e4b85362c8196f1a69d8f6cd0f22b7733b8");
    check("2P by the doubling formula", affineHex(scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").doubled()), "2a9544e7553dd089152b83472decbefafbdf5855a1e92569d39983dd03b85413969cc8a1eda0f7bc8664bb401b6d9e4b85362c8196f1a69d8f6cd0f22b7733b8");
    check("P + infinity", affineHex(scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").added(to: CurvePoint[P256].infinity)), "214bb4eb1fe2dbd2dbb0a735242e508b8232c194877a30d5fee3e6d69757c6bf937b1d899af9c3246b190f1901184b4ed37f3ae6fb6fd61a37f26ee7a8b4c0a0");
    check("infinity + P", affineHex(CurvePoint[P256].infinity.added(to: scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce"))), "214bb4eb1fe2dbd2dbb0a735242e508b8232c194877a30d5fee3e6d69757c6bf937b1d899af9c3246b190f1901184b4ed37f3ae6fb6fd61a37f26ee7a8b4c0a0");
    expect("P + (-P) is infinity", scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").added(to: scaled("421ec5b16d9e20ee6cc86ba02db61255ee145322dead36ac0a091026abae9c83")).isInfinity == 1, true);
    expect("infinity + infinity is infinity", CurvePoint[P256].infinity.added(to: CurvePoint[P256].infinity).isInfinity == 1, true);
    expect("2 · infinity is infinity", CurvePoint[P256].infinity.doubled().isInfinity == 1, true);
    expect("0 · G is infinity", scaled("0000000000000000000000000000000000000000000000000000000000000000").isInfinity == 1, true);
    expect("n · G is infinity", scaled("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551").isInfinity == 1, true);
    expect("k · infinity is infinity", CurvePoint[P256].infinity.multiplied(by: unhex("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce")).isInfinity == 1, true);
    check("k2 · (k1 · G)", affineHex(scaled("bde13a4d9261df129337945fd249eda9ced2a78ac86a67d8e9b0ba9c50b488ce").multiplied(by: unhex("522b2639b00f6248e95ff0761ea70f457bb2fc0f5699b3e0473594bd4508c72d"))), "40f308d0779bfae687cb3c88cdb0251c955efcd97c33c57f5bc572df6ef3cd668e16586d0cb5b18302a33a0fd60d4887741887d12b0191805be92f900a56fddb");
    check("(n + 1) · G wraps to G", affineHex(scaled("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632552")), "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5");

    // --- scalars mod n ---
    check("scalar product", hex(CurveScalar[P256](reducing: unhex("bb5eb375e63f97c6016529d120a77e3fdcc5d2c6c43f264c0a0bf4981ad350d9")).multiplied(by: CurveScalar[P256](reducing: unhex("4569a4c10c7f16bc6061891fa721cb4c2d81e0effa51d7bc9c972d32227e79ba"))).toBytes()), "f9d5dcec411eefaf7323efa413e6a571fe934490a83e26e97941c0a08516512a");
    check("scalar sum", hex(CurveScalar[P256](reducing: unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")).added(to: CurveScalar[P256](reducing: unhex("4569a4c10c7f16bc6061891fa721cb4c2d81e0effa51d7bc9c972d32227e79ba"))).toBytes()), "4569a4c10c7f16bc6061891fa721cb4c2d81e0effa51d7bc9c972d32227e79b9");
    check("scalar inverse", hex(CurveScalar[P256](reducing: unhex("bb5eb375e63f97c6016529d120a77e3fdcc5d2c6c43f264c0a0bf4981ad350d9")).inverted().toBytes()), "ca6ab16552411979972e794a42d0184aa5eb582a5e1e285391db0c0a9105f037");
    check("scalar reduces a value above n", hex(CurveScalar[P256](reducing: unhex("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")).toBytes()), "00000000ffffffff00000000000000004319055258e8617b0c46353d039cdaae");
    check("scalar from 20 bytes", hex(CurveScalar[P256](reducing: unhex("abababababababababababababababababababab")).toBytes()), "000000000000000000000000abababababababababababababababababababab");
    expect("scalar n reduces to zero", CurveScalar[P256](reducing: unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")).isZero, true);
    expect("scalar canonical: 1", CurveScalar[P256].isCanonical(unhex("0000000000000000000000000000000000000000000000000000000000000001")), true);
    expect("scalar canonical: n - 1", CurveScalar[P256].isCanonical(unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")), true);
    expect("scalar canonical: 0", CurveScalar[P256].isCanonical(unhex("0000000000000000000000000000000000000000000000000000000000000000")), false);
    expect("scalar canonical: n", CurveScalar[P256].isCanonical(unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")), false);

    // --- limb helpers and the precomputed order ---
    let small: [UInt64] = [5, 0, 0, 0];
    let large: [UInt64] = [0, 0, 0, 1];
    expect("limbsAreLess", limbsAreLess(small, large) == 1 and limbsAreLess(large, small) == 0 and limbsAreLess(small, small) == 0, true);
    expect("limbsAreEqual", limbsAreEqual(small, small) == 1 and limbsAreEqual(small, large) == 0, true);
    expect("limbsAreZero", limbsAreZero(Array[UInt64](repeating: 0, count: 4)) == 1 and limbsAreZero(large) == 0, true);
    expect("selectLimbs", limbsAreEqual(selectLimbs(small, large, 1), large) == 1 and limbsAreEqual(selectLimbs(small, large, 0), small) == 1, true);
    let computed = Modulus(limbs: P256.order.limbs);
    expect("precomputed order constants match the computed ones", computed.negativeInverse == P256.order.negativeInverse and limbsAreEqual(computed.one, P256.order.one) == 1 and limbsAreEqual(computed.rSquared, P256.order.rSquared) == 1, true);
    let off = unhex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296");
    expect("point decoding rejects (Gx, Gx)", CurvePoint[P256].decoding(x: off, y: off).isSome, false);
}
