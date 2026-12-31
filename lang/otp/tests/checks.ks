// Checks for the otp package: the vectors of RFC 4226 appendix D and RFC
// 6238 appendix B, and provisioning links.

module otp_checks

import crypto.key.(SymmetricKey)
import otp.(HOTP, TOTP, OTPAlgorithm)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func key(text: String) -> SymmetricKey { SymmetricKey(bytes: text.bytes) }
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

    check("hotp verify exact", number(hotp.verify("755224", counter: 0)), "1");
    check("hotp verify ahead", number(hotp.verify("969429", counter: 0)), "4");
    check("hotp verify too far ahead", number(hotp.verify("338314", counter: 0)), "null");
    check("hotp verify behind", number(hotp.verify("755224", counter: 1)), "null");
    check("hotp verify wrong length", number(hotp.verify("75522", counter: 0)), "null");

    let totp = TOTP(secret: key("12345678901234567890")).expect("totp");
    let code = totp.code(at: 1000000000);
    check("totp verify now", number(totp.verify(code, at: 1000000000, after: null)), "33333333");
    check("totp verify one period late", number(totp.verify(code, at: 1000000030, after: null)), "33333333");
    check("totp verify one period early", number(totp.verify(code, at: 999999980, after: null)), "33333333");
    check("totp verify two periods late", number(totp.verify(code, at: 1000000060, after: null)), "null");
    check("totp verify again", number(totp.verify(code, at: 1000000000, after: 33333333)), "null");
    check("totp verify after an earlier one", number(totp.verify(code, at: 1000000000, after: 33333332)), "33333333");
    check("totp current code verifies", "\(totp.verify(totp.code(), after: null).isSome)", "true");
    check("totp URI", totp.provisioningURI(issuer: "Ex & Co", account: "ana@example.com"),
        "otpauth://totp/Ex%20%26%20Co:ana%40example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Ex%20%26%20Co&algorithm=SHA1&digits=6&period=30");
    check("hotp URI", hotp.provisioningURI(issuer: "A", account: "b", counter: 7),
        "otpauth://hotp/A:b?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=A&algorithm=SHA1&digits=6&counter=7");
    check("five digits refused", "\(TOTP(secret: key("1234567890"), digits: 5).isSome)", "false");
    check("short secret refused", "\(HOTP(secret: key("123456789")).isSome) \(HOTP(secret: key("1234567890")).isSome)", "false true");
    check("spaces ignored", number(hotp.verify(" 755 224", counter: 0)), "1");
    check("zero period refused", "\(TOTP(secret: key("1234567890"), period: 0).isSome)", "false");
}
