// Checks for the otp package: the vectors of RFC 4226 appendix D and RFC
// 6238 appendix B, and base32 against Python.

module otp_checks

import crypto.digest.(DigestOutput)
import crypto.key.(SymmetricKey)
import otp.(HOTP, TOTP, Base32, OTPAlgorithm)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func key(text: String) -> SymmetricKey { SymmetricKey(bytes: text.bytes) }
func unhex(text: String) -> Array[UInt8] { DigestOutput(hex: text).expect("hex").bytes }
func decoded(text: String) -> String {
    match Base32.decode(text) { some bytes => DigestOutput(bytes: bytes).hexString, null => "null" }
}
func number(value: Int64?) -> String { match value { some n => "\(n)", null => "null" } }

@main
func main() {
    let hotp = HOTP(secret: key("12345678901234567890")).expect("hotp");
    check("rfc4226 0", hotp.code(for: 0), "755224");
    check("rfc4226 1", hotp.code(for: 1), "287082");
    check("rfc4226 2", hotp.code(for: 2), "359152");
    check("rfc4226 3", hotp.code(for: 3), "969429");
    check("rfc4226 4", hotp.code(for: 4), "338314");
    check("rfc4226 5", hotp.code(for: 5), "254676");
    check("rfc4226 6", hotp.code(for: 6), "287922");
    check("rfc4226 7", hotp.code(for: 7), "162583");
    check("rfc4226 8", hotp.code(for: 8), "399871");
    check("rfc4226 9", hotp.code(for: 9), "520489");
    let tSHA1 = TOTP(secret: key("12345678901234567890"), algorithm: .SHA1, digits: 8).expect("totp");
    check("rfc6238 SHA1 59", tSHA1.code(at: 59), "94287082");
    check("rfc6238 SHA1 1111111109", tSHA1.code(at: 1111111109), "07081804");
    check("rfc6238 SHA1 1111111111", tSHA1.code(at: 1111111111), "14050471");
    check("rfc6238 SHA1 1234567890", tSHA1.code(at: 1234567890), "89005924");
    check("rfc6238 SHA1 2000000000", tSHA1.code(at: 2000000000), "69279037");
    check("rfc6238 SHA1 20000000000", tSHA1.code(at: 20000000000), "65353130");
    let tSHA256 = TOTP(secret: key("12345678901234567890123456789012"), algorithm: .SHA256, digits: 8).expect("totp");
    check("rfc6238 SHA256 59", tSHA256.code(at: 59), "46119246");
    check("rfc6238 SHA256 1111111109", tSHA256.code(at: 1111111109), "68084774");
    check("rfc6238 SHA256 1111111111", tSHA256.code(at: 1111111111), "67062674");
    check("rfc6238 SHA256 1234567890", tSHA256.code(at: 1234567890), "91819424");
    check("rfc6238 SHA256 2000000000", tSHA256.code(at: 2000000000), "90698825");
    check("rfc6238 SHA256 20000000000", tSHA256.code(at: 20000000000), "77737706");
    let tSHA512 = TOTP(secret: key("1234567890123456789012345678901234567890123456789012345678901234"), algorithm: .SHA512, digits: 8).expect("totp");
    check("rfc6238 SHA512 59", tSHA512.code(at: 59), "90693936");
    check("rfc6238 SHA512 1111111109", tSHA512.code(at: 1111111109), "25091201");
    check("rfc6238 SHA512 1111111111", tSHA512.code(at: 1111111111), "99943326");
    check("rfc6238 SHA512 1234567890", tSHA512.code(at: 1234567890), "93441116");
    check("rfc6238 SHA512 2000000000", tSHA512.code(at: 2000000000), "38618901");
    check("rfc6238 SHA512 20000000000", tSHA512.code(at: 20000000000), "47863826");
    check("base32 encode 0", Base32.encode(unhex("")), "");
    check("base32 decode 0", decoded(""), "");
    check("base32 encode 1", Base32.encode(unhex("c8")), "ZA");
    check("base32 decode 1", decoded("ZA======"), "c8");
    check("base32 encode 2", Base32.encode(unhex("c8c9")), "ZDEQ");
    check("base32 decode 2", decoded("ZDEQ===="), "c8c9");
    check("base32 encode 3", Base32.encode(unhex("c8c9ca")), "ZDE4U");
    check("base32 decode 3", decoded("ZDE4U==="), "c8c9ca");
    check("base32 encode 4", Base32.encode(unhex("c8c9cacb")), "ZDE4VSY");
    check("base32 decode 4", decoded("ZDE4VSY="), "c8c9cacb");
    check("base32 encode 5", Base32.encode(unhex("c8c9cacbcc")), "ZDE4VS6M");
    check("base32 decode 5", decoded("ZDE4VS6M"), "c8c9cacbcc");
    check("base32 encode 6", Base32.encode(unhex("c8c9cacbcccd")), "ZDE4VS6MZU");
    check("base32 decode 6", decoded("ZDE4VS6MZU======"), "c8c9cacbcccd");
    check("base32 encode 7", Base32.encode(unhex("c8c9cacbcccdce")), "ZDE4VS6MZXHA");
    check("base32 decode 7", decoded("ZDE4VS6MZXHA===="), "c8c9cacbcccdce");
    check("base32 encode 8", Base32.encode(unhex("c8c9cacbcccdcecf")), "ZDE4VS6MZXHM6");
    check("base32 decode 8", decoded("ZDE4VS6MZXHM6==="), "c8c9cacbcccdcecf");

    check("base32 as typed", decoded("jbsw y3dp-ehpk 3pxp"), "48656c6c6f21deadbeef");
    check("base32 bad character", decoded("JBSW1"), "null");
    check("base32 bad length", decoded("J"), "null");
    check("base32 text after padding", decoded("JA==JA"), "null");

    check("hotp verify exact", number(hotp.verify("755224", counter: 0)), "1");
    check("hotp verify ahead", number(hotp.verify("969429", counter: 0)), "4");
    check("hotp verify too far ahead", number(hotp.verify("338314", counter: 0)), "null");
    check("hotp verify behind", number(hotp.verify("755224", counter: 1)), "null");
    check("hotp verify wrong length", number(hotp.verify("75522", counter: 0)), "null");

    let totp = TOTP(secret: key("12345678901234567890")).expect("totp");
    let code = totp.code(at: 1000000000);
    check("totp verify now", number(totp.verify(code, at: 1000000000)), "33333333");
    check("totp verify one period late", number(totp.verify(code, at: 1000000030)), "33333333");
    check("totp verify one period early", number(totp.verify(code, at: 999999980)), "33333333");
    check("totp verify two periods late", number(totp.verify(code, at: 1000000060)), "null");
    check("totp verify again", number(totp.verify(code, at: 1000000000, after: 33333333)), "null");
    check("totp verify after an earlier one", number(totp.verify(code, at: 1000000000, after: 33333332)), "33333333");
    check("totp current code verifies", "\(totp.verify(totp.code()).isSome)", "true");
    check("totp URI", totp.provisioningURI(issuer: "Ex & Co", account: "ana@example.com"),
        "otpauth://totp/Ex%20%26%20Co:ana%40example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Ex%20%26%20Co&algorithm=SHA1&digits=6&period=30");
    check("hotp URI", hotp.provisioningURI(issuer: "A", account: "b", counter: 7),
        "otpauth://hotp/A:b?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=A&algorithm=SHA1&digits=6&counter=7");
    check("five digits refused", "\(TOTP(secret: key("x"), digits: 5).isSome)", "false");
    check("empty secret refused", "\(HOTP(secret: key("")).isSome)", "false");
    check("zero period refused", "\(TOTP(secret: key("x"), period: 0).isSome)", "false");
}
