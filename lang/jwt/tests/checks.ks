// Checks for the jwt package: the examples of RFC 7515 and RFC 8037, tokens
// made with Python, and tokens that must be refused.

module jwt.tests.checks

import crypto.bytes.(ByteValue)
import crypto.curve25519.(Ed25519PrivateKey)
import crypto.ec.(ECPrivateKey, P256, P384, P521)
import crypto.key.(SymmetricKey)
import crypto.rsa.(RSAPrivateKey)
import jwt.(JWT, JWTClaims, JWTError, JWTExpectations, JWTKeySet, JWTSigningKey, JWTVerifyingKey, decodeBase64URL, base64URL)
import quill.deserialize.(Deserialize, extract, extractOptional)
import quill.error.(DeserializeError, SerializeError)
import quill.object.(Object)
import quill.serialize.(Serialize)
import quill.value.(Value)

// RFC 7515 appendix A and RFC 8037 appendix A
let rfcHS256Key: String = "AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow";
let rfcHS256Token: String = "eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
let rfcRS256Keys: String = "{\"keys\":[{\"kty\":\"RSA\",\"n\":\"ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ\",\"e\":\"AQAB\"}]}";
let rfcRS256Token: String = "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ.cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw";
let rfcES256Keys: String = "{\"keys\":[{\"kty\":\"EC\",\"crv\":\"P-256\",\"x\":\"f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU\",\"y\":\"x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0\"}]}";
let rfcES256Token: String = "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ.DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q";
let rfcEdDSASeed: String = "nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A";
let rfcEdDSAPublic: String = "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo";
let rfcEdDSAToken: String = "eyJhbGciOiJFZERTQSJ9.RXhhbXBsZSBvZiBFZDI1NTE5IHNpZ25pbmc.hgyY0il_MGCjP0JzlnLWG1PPOt7-09PGcvMg3AIbQR6dWbhijcNR4ki4iylGjg5BhVsPt9g7sVvpAr_MuM0KAg";
// Made with Python's cryptography
let pyKeys: String = "{\"keys\": [{\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"RS256\", \"kid\": \"RS256\", \"use\": \"sig\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"RS384\", \"kid\": \"RS384\", \"use\": \"sig\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"RS512\", \"kid\": \"RS512\", \"use\": \"sig\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"PS256\", \"kid\": \"PS256\", \"use\": \"sig\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"PS384\", \"kid\": \"PS384\", \"use\": \"sig\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"PS512\", \"kid\": \"PS512\", \"use\": \"sig\"}, {\"kty\": \"EC\", \"crv\": \"P-256\", \"x\": \"sDY7wv4xY1a_DdTWtUpJvfGN-5gpu3PnHqN9qA9uh5Y\", \"y\": \"h_rowWJabz458CjquzK322pZt7WWeOPNhHskvsg7icI\", \"alg\": \"ES256\", \"kid\": \"ES256\", \"use\": \"sig\"}, {\"kty\": \"EC\", \"crv\": \"P-384\", \"x\": \"sB7vPLE8YKwCvEAMZwr7aKB121rm108SubD7_7KzaB8b24ykJ64gNsb8jWoHQLo4\", \"y\": \"7hZHR7JmP5fx68WlgBM-Ui8eRyiLXj5YgAEG64Xhdca9qKgJ4TaFCxOsntks5_3g\", \"alg\": \"ES384\", \"kid\": \"ES384\", \"use\": \"sig\"}, {\"kty\": \"EC\", \"crv\": \"P-521\", \"x\": \"AfDhoFW2IOZEMcGAj1DKaRg_-WB3xazbCAahstMODdN32DmaB8ALg2XweapZ5zoEoQO1fnBaijH8AYafUQVCE39L\", \"y\": \"ADnKDEp_iXLh7vXV6k7gKjrRCJovIUv5gF3bV6KrdVhcew_DaQnwdzh1E59bQ5RU0AI0bLxsYRuWnX53B7X-fjD0\", \"alg\": \"ES512\", \"kid\": \"ES512\", \"use\": \"sig\"}, {\"kty\": \"OKP\", \"crv\": \"Ed25519\", \"x\": \"ZmgR7f_XbbD12EOE0S9rCSQeKPJdtCjBV5HEbdS86eo\", \"alg\": \"EdDSA\", \"kid\": \"EdDSA\", \"use\": \"sig\"}, {\"kty\": \"oct\", \"k\": \"AAAA\", \"kid\": \"oct\"}, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"RS256\", \"kid\": \"enc\", \"use\": \"enc\"}, {\"kty\": \"XX\"}, {\"kty\": \"EC\", \"crv\": \"P-256\", \"x\": \"AA\", \"y\": \"AA\"}, 7, {\"kty\": \"RSA\", \"n\": \"vooGBj7JOx2MIaEbfuez0NKBKwBd4JhEGGIqx5HUw9GsMyz1f7nlx11BbkJg4_ctXTUXRYPHw3Fku3t4WwxEkRF8S80MCRAOntEZUG_ng2m6zemRosp6GRyJeU1tKasBciAWfp-DSOHjmQ5V1TEej5UzgSEbTt0sCQH-hD9EZrNsBFfSszDQ-HC4baoOAlELGhsYBFQjWK78l-3wi2vngy5goJU0680JXXAze2Fiwl_E858H2Wmo51cb0aELg9IRXBrEgOlseok409rD_hCRbSpNi22soV5Xozw8Ogi55R0uaTniLbIYETc9NiiJFLzvvoL4-vALJi9IrVgz4GQ_7w\", \"e\": \"AQAB\", \"alg\": \"RSA-OAEP\", \"kid\": \"RS256\", \"use\": \"sig\"}]}";
let pyTokens: [(String, String)] = [
    ("RS256", "eyJhbGciOiAiUlMyNTYiLCAia2lkIjogIlJTMjU2In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.TUlx1BDoXKYoQRgM4UnqfajRCKAQxhgIbIG0emfHUQkofcpbT7iLSMN7bJFeS_rSohN1xL1Har6Wqhbo2u85ySl-dPHSrtsiA3mIsL4xwxnJaxJ0eN6_Mj8LJdG-Y2x2qmk0tfo8lEda9XBOqQHYD4SE2v0LlmhFPkesINegCIwWC5FuCV74u2JA4ams98GXH1elRmT6NEkPMn3dF2vogUDfeg8PxdLCwpITOAcO-kg34SLPhKJRzECax4a9-QwABA6nx_qiX8Ba4lKHbqwS1NKPkGGAnh-4qpz0Xn1e3AeZb0mEzXxn1pVLJRxGECMm4fwe9lbXGVuJHfrCs-_aGg"),
    ("RS384", "eyJhbGciOiAiUlMzODQiLCAia2lkIjogIlJTMzg0In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.SJQjpLHkAnzO3o7lJeGG4ThHoahBAK9vGVYr8aS2dCWKI7jDRafhPWYXYM6MqlH1wO76v26YeULyJgnGMyA-gP_tHcVelcPthxB_RbcrTKM1o9P25QeyLKiTXS09RyhFnbuVNeqYJjPHP4Z65_ulrMJ1JBNmiEQgF3iYgKskgltzU5op78vjNi48mL9eZQHuwITLJ7cuExDv0JinRJCqnf0srdcsAHBCvgkAyUP7qcM_5M5eHVs0vcbmJvNGi9L5nEEvlHPeOhDXuVdi3wBqMIkQ0OwB_MvvsXgDaGRe-6yTy_SK1axf8Fhgmct47z85cMjrRi9ZaHySRh8ZGj8srQ"),
    ("RS512", "eyJhbGciOiAiUlM1MTIiLCAia2lkIjogIlJTNTEyIn0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.t6V7F13k8b39y5CE9RAPNCfiHbR0SrG87WyKZlUlhP8LTbRcsB-9ItVsT1d9yJ-X5AxKZyu_zmhqs3XKb8AeKbXSY0ERH_OscDP0UWfyrfeX1gmnrkTkLuqwYbFAHeClVJkLKmjcVXbPQctqjr0cka8rce9W3xYSoQ7UEql9wHRgr4sQ49eR2cBUv0Agy1le9IXt568awHz2P0OWCz7GhO1xMbTJC10Joa9AdBoIpmM8-eBeL7hp7KnEfXBWztMd1vekDbzgoRJFRXNuZnyVXfgBTb8GJDari4IBjMMbcAPK8uZrsvBkw-xQ_MVOAxPiWtawapOWVrknepu5gV_tmQ"),
    ("PS256", "eyJhbGciOiAiUFMyNTYiLCAia2lkIjogIlBTMjU2In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.c0QVwLbT5wYjX8YHBh3gnzYOx2wx8HRG-V83XMVzLJ1DQ3v72OAcO5L1Cq0t6g28puOZqLFWZuZ0kEQgZl3T_c84FuurqDPdDYaWWz8a3erq11CToE_YcxS7EEKKgCl-k3ImbWAAXP9P535LgSX44praKlprVWCKCyNXTcCOmd8VvcJH9dIkw6m4io-yVyBRF4YMGvsyVdZkzB7wrciSN2dB4AVr2d8jNVYbLohImPtKzPC8AM1i1Vk_peefdmzyR9kPcpen4FJ075fDDiydfhVRyH-iS5XWfPK9ePYWnJw-_IZzYlDmDvu2omok9xAASLxt2-5M4ykfoxynvSnO3g"),
    ("PS384", "eyJhbGciOiAiUFMzODQiLCAia2lkIjogIlBTMzg0In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.ePQCors3ppWIuPOaVIhFzNZZdmtaakaMu7QjhZjFsmfBf4FAo4hUkLqiZbOn0MBoNQ_39WkNkkosZnXVZE1bUThFNvtRCIRjdgpVjPMNkuJaJtF0CupPX34kqHU7lHkvZFkAsIz1ky5O5jl7DZ3nYvRF0dpHgSH8NCdIxLQ9WGhh7p2XdwA9K1mEohuz7d56NbOPZxo1xdg2cCG4flNOj6U8jYMVYNVdRdUBvZos6kOyraS2-FlwDz5U6g1at-hBHNOTDaLsbpw4XFEr4zaEX6HXCgBwZNFf4k6Ps_BZAAMT_WLyEgRNzIOGorueusphRJTjzQBKVqyAaDpl_mbvTw"),
    ("PS512", "eyJhbGciOiAiUFM1MTIiLCAia2lkIjogIlBTNTEyIn0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.JWB1Wsq6aRTjb_3poPH5RCXuxzJaWEtGZ3qUakZ5IVtkU9iUXhT6NnxZJEua_GGCtHv9QRSQ3yndJbb6C1r4JEQQyLVx17gkCZhzCH5ZD8Lw03jUvBkwxywptMBZZBv6Chtd0DONiZnmliDNlbPJqS4rrjCKelqQouvBmYJ2zvHzb4KcM7A-fZJmob_-d8SkubolcVOmBqT8Q_Gm--_qLxKBKUB2JZpKY2e4nAheroW8YAGqY_zUSDP30bvOj-ns8D7wSqGbbfDnVE0SY_8SvdjfJjZmb7f8oKWHV97JCLsRknRcDUTeCjUqAwfCelzb_jDltwMKvNvr_rqfAoZdiQ"),
    ("ES256", "eyJhbGciOiAiRVMyNTYiLCAia2lkIjogIkVTMjU2In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.vPpVl9pgyPfalmoQ5H08flF-LwbIeEQpH4QQGcRKHIEPawj61sa2Xc5NTk_UKBNMAE3srZEQz-dNEfvpPYrPfQ"),
    ("ES384", "eyJhbGciOiAiRVMzODQiLCAia2lkIjogIkVTMzg0In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.kwKwkHIbGHtJrs-h3AkLaPeBB3WCKLvNzgHrj9-R1Vr-y7szt7aTy3vMZvE8u8FWFkApaxe0syJe3AW_shIhoo0_aPzBK52CnqtfCFWgKh1JyrFcZBD8nwDBm7UVbraG"),
    ("ES512", "eyJhbGciOiAiRVM1MTIiLCAia2lkIjogIkVTNTEyIn0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.AdFz_4pBEYH9JTCobInal0CfWMVIjmzD4Ol2T3V_2esyz7eKTVZWq1IdJY3JmzTxt1TthOislZszLtLhtPfRzAH6AdN0nob3_piJDJiCJ_iQKpqxwMErrNPXSa12e7RKqUtBQtzbYHHEMo2s9qpmg7r7fQo4nyV7cWlXH5KR7HsLb17n"),
    ("EdDSA", "eyJhbGciOiAiRWREU0EiLCAia2lkIjogIkVkRFNBIn0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.9da119_c6LYBJkT1wOzHB8qGp2WwImS9qmVErNycOjNzg70TVU3ZT4YVCJDIcFoDVe6BMGgqriAVmuW-dTDVAQ"),
    ("HS256", "eyJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.bTKDtyYFPCGp0aEzCD3imxxZmyBaAYZdsInoCYI0WMc"),
    ("HS384", "eyJhbGciOiJIUzM4NCJ9.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.mHcEGaTsVz3yzrfARN5aj-MbT9nSieP_gpXEt1qKzIAU3gJMYrEuy3SAzNUqQVuY"),
    ("HS512", "eyJhbGciOiJIUzUxMiJ9.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.OUZVUAnwKoC5peGhaZEFdkSRCs_8GPnDSRw33gugaV05Kpln0WrthXfDPkRhp8LnxfvKKJv6_Ls-M4M5IjoeGQ")
];
let critToken: String = "eyJhbGciOiJIUzI1NiIsImNyaXQiOlsiZXhwIl0sImV4cCI6MX0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.DQAyM6mrebIses6M5R0wQNTCxNa7R045wQDi2o7Fd1M";
let stringExpToken: String = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOiIyMDAwMDAwMDAwIn0.yd-vwpYvM6R7YvHqk47EfmGaWmU9pPaKw7uvlSZBobE";
let hugeExpToken: String = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjFlMzAwfQ.43zskWFV8egbGwTiISbI2GdEC4wsUMF1716RhScAPT4";
let arrayClaimsToken: String = "eyJhbGciOiJIUzI1NiJ9.WzFd.zOqz9X1ivuJZrGgCKenQWHj-tMRXEuOYuD2vkvgRQ7M";
let badAudToken: String = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjIwMDAwMDAwMDAsImF1ZCI6WyJhIiwxXX0.TDqsDA3xVoDPKM8EVkparzdeNWuMitq-Gl61C8T6wiU";
let numericKidToken: String = "eyJhbGciOiJIUzI1NiIsImtpZCI6N30.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.OV3HbbNMlH9RWmA-dPZ8ribXhKzOZzUMOV7el1XVY2Y";
let noExpToken: String = "eyJhbGciOiJIUzI1NiIsInR5cCI6ImFwcGxpY2F0aW9uL0FUK2p3dCJ9.eyJpc3MiOiJweSJ9.LLyv7hsfR5-83IQYMrHe9c3h9zM-KtZ67gJbHdSV_Tw";
let noneToken: String = "eyJhbGciOiJub25lIn0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.";
let confusedToken: String = "eyJhbGciOiJIUzI1NiIsImtpZCI6IlJTMjU2In0.eyJpc3MiOiJweSIsImF1ZCI6WyJ4IiwiYXBpIl0sImV4cCI6MjAwMDAwMDAwMC41LCJuYmYiOjE5OTk5OTAwMDAsInN1YiI6Ilx1MDBlOSJ9.YS9N1O6a_bhCAyGLN7AfeMzMd9H3lvOyJ3vLBtxz7n0";
let badUTF8Token: String = "eyJhbGciOiJIUzI1NiJ9.eyJhIjoi_yJ9._wM7IOYfSBNSl2V-SVHbCz1hI86FBuI3I28IkSe-ki4";
let nullExpToken: String = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOm51bGx9.HVd6f9AAjJAggTeR7WmQX3jJt0tF2M__yibVLFv-pk0";

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}
func outcome(result: JWTClaims throws JWTError) -> String {
    match result { .Ok(claims) => "ok \(claims.issuer ?? "-")", .Err(error) => "\(error)" }
}
func text(value: Int64?) -> String { match value { some n => "\(n)", null => "null" } }
func bytesTo(count: Int64) -> SymmetricKey {
    var bytes: [UInt8] = [];
    for i in 0..<count { bytes.append(UInt8(truncating: i)); }
    SymmetricKey(bytes: bytes)
}

func examples() {
    let expected = JWTExpectations(issuer: "joe", audience: null, leeway: .seconds(0));
    let hs256 = JWTVerifyingKey.HS256(SymmetricKey(bytes: decodeBase64URL(rfcHS256Key).expect("key")));
    check("RFC 7515 A.1", outcome(JWT.verify(rfcHS256Token, with: hs256, expecting: expected, at: 1300819379)), "ok joe");
    check("RFC 7515 A.1 at exp", outcome(JWT.verify(rfcHS256Token, with: hs256, expecting: expected, at: 1300819380)), "token expired");
    check("RFC 7515 A.1 today", outcome(JWT.verify(rfcHS256Token, with: hs256, expecting: expected)), "token expired");
    let rs256 = JWTKeySet(json: rfcRS256Keys).expect("keys");
    check("RFC 7515 A.2", outcome(JWT.verify(rfcRS256Token, withAnyOf: rs256, expecting: expected, at: 1300819379)), "ok joe");
    let es256 = JWTKeySet(json: rfcES256Keys).expect("keys");
    check("RFC 7515 A.3", outcome(JWT.verify(rfcES256Token, withAnyOf: es256, expecting: expected, at: 1300819379)), "ok joe");
    let ed = Ed25519PrivateKey(bytes: decodeBase64URL(rfcEdDSASeed).expect("seed")).expect("key");
    check("RFC 8037 A.2", base64URL(ed.publicKey.bytes), rfcEdDSAPublic);
    // Its payload is text, not claims, so getting that far means the
    // signature was accepted.
    check("RFC 8037 A.5", outcome(JWT.verify(rfcEdDSAToken, with: JWTSigningKey.EdDSA(ed).verifyingKey, expecting: expected)), "malformed token");
}

func fromPython() {
    let keys = JWTKeySet(json: pyKeys).expect("keys");
    check("unusable keys are skipped", "\(keys.count)", "10");
    let expected = JWTExpectations(issuer: "py", audience: "api");
    for (algorithm, token) in pyTokens {
        let result = match algorithm {
            "HS256" => JWT.verify(token, with: .HS256(bytesTo(64)), expecting: expected, at: 1999999999),
            "HS384" => JWT.verify(token, with: .HS384(bytesTo(64)), expecting: expected, at: 1999999999),
            "HS512" => JWT.verify(token, with: .HS512(bytesTo(64)), expecting: expected, at: 1999999999),
            _ => JWT.verify(token, withAnyOf: keys, expecting: expected, at: 1999999999)
        };
        check("Python \(algorithm)", outcome(result), "ok py");
        guard let .Ok(claims) = result else { continue; }
        check("  subject", claims.subject ?? "-", "é");
        check("  fractional exp", text(claims.expiration), "2000000000");
    }
    // Every published key again, through our own JSON
    let again = JWTKeySet(json: keys.json().expect("json")).expect("keys");
    check("exported keys", "\(again.count)", "10");
    for (algorithm, token) in pyTokens {
        if algorithm.starts(with: "HS") { continue; }
        check("exported \(algorithm)", outcome(JWT.verify(token, withAnyOf: again, expecting: expected, at: 1999999999)), "ok py");
    }
}

func refused() {
    let key = JWTVerifyingKey.HS256(bytesTo(32));
    let open = JWTExpectations(issuer: null, audience: "api");
    let attempt: (String) -> String = { token in outcome(JWT.verify(token, with: key, expecting: open, at: 1999999999)) };
    check("crit", attempt(critToken), "unsupported critical extension");
    check("exp as string", attempt(stringExpToken), "missing or invalid claim 'exp'");
    check("exp null", attempt(nullExpToken), "missing or invalid claim 'exp'");
    check("exp out of range", attempt(hugeExpToken), "missing or invalid claim 'exp'");
    check("no exp", attempt(noExpToken), "missing or invalid claim 'exp'");
    check("claims not an object", attempt(arrayClaimsToken), "malformed token");
    check("claims not UTF-8", attempt(badUTF8Token), "malformed token");
    check("aud with a number", attempt(badAudToken), "missing or invalid claim 'aud'");
    check("numeric kid", attempt(numericKidToken), "malformed token");
    check("alg none", attempt(noneToken), "algorithm mismatch");
    check("RSA key as HMAC secret", outcome(JWT.verify(confusedToken, withAnyOf: JWTKeySet(json: pyKeys).expect("keys"), expecting: open, at: 1999999999)), "unknown key");
    for bad in ["", ".", "..", "a.b", "a.b.c.d", "e30.e30.", "=.=.=", "é.é.é"] {
        check("malformed '\(bad)'", attempt(bad), "malformed token");
    }

    let expiring = JWTExpectations(issuer: null, audience: null, tokenType: "at+jwt", requiresExpiration: false);
    check("typ matches, exp not required", outcome(JWT.verify(noExpToken, with: key, expecting: expiring)), "ok py");
    let other = JWTExpectations(issuer: null, audience: null, tokenType: "JWT", requiresExpiration: false);
    check("typ differs", outcome(JWT.verify(noExpToken, with: key, expecting: other)), "token type mismatch");
    let short = bytesTo(31);
    check("short key signs", match JWT.sign(JWTClaims(), with: .HS256(short)) { .Ok(_) => "ok", .Err(error) => "\(error)" }, "HMAC key too short");
    check("short key verifies", outcome(JWT.verify(nullExpToken, with: .HS256(short), expecting: open)), "HMAC key too short");
    for member in ["", ",\"kid\":7", ",\"use\":null", ",\"alg\":[]"] {
        let jwks = "{\"keys\":[{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"x\":\"\(rfcEdDSAPublic)\"\(member)}]}";
        check("keys kept with '\(member)'", "\(JWTKeySet(json: jwks).expect("set").count)", if member == "" { "1" } else { "0" });
    }
    check("not a key set", match JWTKeySet(json: "{}") { .Ok(_) => "ok", .Err(error) => "\(error)" }, "invalid key");
}

func roundTrips() {
    let rsa = RSAPrivateKey.random(bitCount: 2048).expect("rsa");
    let signers: [JWTSigningKey] = [
        .HS256(bytesTo(32)), .HS384(bytesTo(48)), .HS512(bytesTo(64)),
        .RS256(rsa), .RS384(rsa), .RS512(rsa), .PS256(rsa), .PS384(rsa), .PS512(rsa),
        .ES256(ECPrivateKey[P256].random()), .ES384(ECPrivateKey[P384].random()), .ES512(ECPrivateKey[P521].random()),
        .EdDSA(Ed25519PrivateKey.random())
    ];
    var claims = JWTClaims();
    claims.issuer = "me";
    claims.subject = "quote \" and é";
    claims.audience = ["a", "b"];
    claims.id = "1";
    claims.notBefore = 1000;
    claims.issuedAt = 1000;
    claims.expiration = 2000;
    claims("admin") = .Some(.Boolean(true));
    let expected = JWTExpectations(issuer: "me", audience: "b");
    for signer in signers {
        let name = signer.algorithm;
        let token = JWT.sign(claims, with: signer, keyID: "k").expect("sign");
        let header = JWT.unverifiedHeader(token).expect("header");
        check("\(name) header", "\(header.algorithm) \(header.keyID ?? "-") \(header.tokenType ?? "-")", "\(name) k JWT");
        let key = signer.verifyingKey;
        let result = JWT.verify(token, with: key, expecting: expected, at: 1500);
        check("\(name) round trip", outcome(result), "ok me");
        if let .Ok(read) = result {
            check("  claims", "\(read.subject ?? "-") \(read.audience.count) \(read.id ?? "-") \(text(read.notBefore)) \(text(read.issuedAt)) \(text(read.expiration)) \(read("admin").isSome)", "quote \" and é 2 1 1000 1000 2000 true");
        }
        check("\(name) tampered", outcome(JWT.verify(tampered(token), with: key, expecting: expected, at: 1500)), "invalid signature");
        check("\(name) wrong type of key", outcome(JWT.verify(token, with: wrongKey(name), expecting: expected, at: 1500)), "algorithm mismatch");
    }

    let key = signers(12);
    let token = JWT.sign(claims, with: key, keyID: "k").expect("sign");
    let at: (Int64) -> String = { time in outcome(JWT.verify(token, with: key.verifyingKey, expecting: expected, at: time)) };
    check("nbf within leeway", at(940), "ok me");
    check("nbf", at(939), "token not valid yet");
    check("exp within leeway", at(2059), "ok me");
    check("exp", at(2060), "token expired");
    let with: (JWTExpectations) -> String = { expected in outcome(JWT.verify(token, with: key.verifyingKey, expecting: expected, at: 1500)) };
    check("issuer", with(JWTExpectations(issuer: "you", audience: "a")), "issuer mismatch");
    check("audience", with(JWTExpectations(issuer: null, audience: "c")), "audience mismatch");
    check("audience not expected", with(JWTExpectations(issuer: null, audience: null)), "audience mismatch");

    // Rotation: the token says which key it needs
    var keys = JWTKeySet();
    keys.add(JWTSigningKey.EdDSA(Ed25519PrivateKey.random()).verifyingKey, keyID: "old");
    let fromSet: (JWTKeySet) -> String = { keys in outcome(JWT.verify(token, withAnyOf: keys, expecting: expected, at: 1500)) };
    check("kid not in set", fromSet(keys), "unknown key");
    keys.add(JWTSigningKey.EdDSA(Ed25519PrivateKey.random()).verifyingKey, keyID: null);
    check("key without ID is tried", fromSet(keys), "invalid signature");
    keys.add(key.verifyingKey, keyID: "k");
    check("kid in set", fromSet(keys), "ok me");
    keys.add(.HS256(bytesTo(32)), keyID: "secret");
    check("HMAC keys aren't published", match keys.json() { .Ok(_) => "ok", .Err(error) => "\(error)" }, "invalid key");

    claims.audience = [];
    claims.subject = null;
    check("removed claims", "\(claims("aud").isSome) \(claims("sub").isSome)", "false false");
    claims.setLifetime(.seconds(100));
    check("lifetime", text(claims.expiration), "\((claims.issuedAt ?? 0) + 100)");
    claims.setLifetime(Duration(seconds: 9223372036854775807));
    check("endless lifetime", text(claims.expiration), "9223372036854775807");
    let patient = JWTExpectations(issuer: "me", audience: "b", leeway: Duration(seconds: 9223372036854775807));
    check("endless leeway", with(patient), "ok me");

    check("remove", "\(keys.remove(keyID: "k")) \(keys.remove(keyID: "k")) \(keys.count)", "true false 3");

    // A header is parsed before anything is known about the sender.
    let sevens = String(fromUtf8Unchecked: Array[UInt8](repeating: 0x37, count: 1000000));
    let long = "{\"alg\":\"EdDSA\",\"x\":0.\(sevens)}";
    let started = Stopwatch.start();
    check("oversized header", outcome(JWT.verify("\(base64URL(long.toBytes())).e30.AA", with: key.verifyingKey, expecting: expected)), "malformed token");
    check("oversized header is cheap", "\(started.elapsed < .seconds(2))", "true");
}

struct Address { var city: String }
extend Address: Deserialize {
    public static func fromValue(value: Value) -> Address throws DeserializeError {
        return .Ok(Address(city: try extract[String](from: value, "city")));
    }
}
extend Address: Serialize {
    public func toValue() -> Value throws SerializeError {
        var object = Object();
        let _ = object.insert("city", try self.city.toValue());
        return .Ok(.Obj(object));
    }
}
struct Session { var user: String var admin: Bool var address: Address }
extend Session: Deserialize {
    public static func fromValue(value: Value) -> Session throws DeserializeError {
        return .Ok(Session(
            user: try extract[String](from: value, "sub"),
            admin: (try extractOptional[Bool](from: value, "admin")) ?? false,
            address: try extract[Address](from: value, "address")
        ));
    }
}
extend Session: Serialize {
    public func toValue() -> Value throws SerializeError {
        var object = Object();
        let _ = object.insert("sub", try self.user.toValue());
        let _ = object.insert("admin", try self.admin.toValue());
        let _ = object.insert("address", try self.address.toValue());
        return .Ok(.Obj(object));
    }
}
func shown(result: Session throws JWTError) -> String {
    match result { .Ok(s) => "\(s.user) \(s.admin) \(s.address.city)", .Err(error) => "\(error)" }
}

func ownTypes() {
    let key = JWTSigningKey.EdDSA(Ed25519PrivateKey.random());
    let expected = JWTExpectations(issuer: null, audience: null);
    var claims = JWTClaims(from: Session(user: "ana", admin: true, address: Address(city: "Oslo"))).expect("claims");
    claims.setLifetime(.hours(1));
    let token = JWT.sign(claims, with: key, keyID: "k").expect("sign");
    check("own type", shown(JWT.verifyAs[Session](token, with: key.verifyingKey, expecting: expected)), "ana true Oslo");
    var keys = JWTKeySet();
    keys.add(key.verifyingKey, keyID: "k");
    check("own type from a set", shown(JWT.verifyAs[Session](token, withAnyOf: keys, expecting: expected)), "ana true Oslo");
    check("own type, bad signature", shown(JWT.verifyAs[Session](tampered(token), with: key.verifyingKey, expecting: expected)), "invalid signature");
    claims("address") = .Some(.Obj(Object()));
    check("own type, nested claim missing", shown(claims.decode[Session]()), "missing or invalid claim 'address.city'");
    claims("address") = null;
    check("own type, claim missing", shown(claims.decode[Session]()), "missing or invalid claim 'address'");
    claims("sub") = .Some(.Int(7));
    check("own type, wrong type", shown(claims.decode[Session]()), "missing or invalid claim 'sub'");
    check("a claims type must be an object", outcome(JWTClaims(from: "text")), "missing or invalid claim 'not an object'");
}

/// The token with one character of its claims changed.
func tampered(token: String) -> String {
    var bytes = token.toBytes();
    var i: Int64 = 0;
    while bytes(i) != 0x2e { i += 1; }
    bytes(i + 5) = if bytes(i + 5) == 0x41 { 0x42 } else { 0x41 };
    String(fromUtf8Unchecked: bytes)
}

func wrongKey(algorithm: String) -> JWTVerifyingKey {
    if algorithm == "HS256" { .HS512(bytesTo(64)) } else { .HS256(bytesTo(32)) }
}

@main
func main() {
    examples();
    fromPython();
    refused();
    roundTrips();
    ownTypes();
}
