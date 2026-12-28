module x509

import crypto.der.(DER, DERReader, DERTag)
import crypto.digest.(SHA256, SHA384, SHA512, SignatureDigest)
import crypto.ec.(ECDSAVerifyingKey)
import crypto.error.(CryptoError)
import crypto.key.(AnyPublicKey)
import crypto.rsa.(RSAPKCS1VerifyingKey, RSAPSSVerifyingKey)
import crypto.signature.(Signature)

/// How a certificate was signed. SHA-1 and MD5 aren't here: forged
/// certificates have been made with both.
@derive(Equatable)
public enum SignatureAlgorithm {
    case RSASHA256
    case RSASHA384
    case RSASHA512
    case RSAPSSSHA256
    case RSAPSSSHA384
    case RSAPSSSHA512
    case ECDSASHA256
    case ECDSASHA384
    case ECDSASHA512
    case Ed25519
    case MLDSA44
    case MLDSA65
    case MLDSA87

    /// Recognizes an AlgorithmIdentifier. Null for any other algorithm,
    /// or other parameters than the standards ask for.
    static func named(identifier: Array[UInt8]) -> SignatureAlgorithm? {
        // 1.2.840.113549.1.1.n, with NULL parameters. Some issuers leave
        // the NULL out.
        for (number, algorithm) in [(11, SignatureAlgorithm.RSASHA256), (12, SignatureAlgorithm.RSASHA384), (13, SignatureAlgorithm.RSASHA512)] {
            let oid = pkcs1Identifier(UInt8(truncating: number));
            if identifier == algorithmIdentifier(oid, DER.nullElement()) or identifier == algorithmIdentifier(oid, []) { return algorithm; }
        }
        for (number, salt, algorithm) in [(1, 32, SignatureAlgorithm.RSAPSSSHA256), (2, 48, SignatureAlgorithm.RSAPSSSHA384), (3, 64, SignatureAlgorithm.RSAPSSSHA512)] {
            if isPSSIdentifier(identifier, UInt8(truncating: number), UInt8(truncating: salt)) { return algorithm; }
        }
        // 1.2.840.10045.4.3.n
        for (number, algorithm) in [(2, SignatureAlgorithm.ECDSASHA256), (3, SignatureAlgorithm.ECDSASHA384), (4, SignatureAlgorithm.ECDSASHA512)] {
            let oid: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, UInt8(truncating: number)];
            if identifier == algorithmIdentifier(oid, []) { return algorithm; }
        }
        if identifier == algorithmIdentifier([0x2b, 0x65, 0x70], []) { return .Ed25519; }
        // 2.16.840.1.101.3.4.3.n (RFC 9881)
        for (number, algorithm) in [(17, SignatureAlgorithm.MLDSA44), (18, SignatureAlgorithm.MLDSA65), (19, SignatureAlgorithm.MLDSA87)] {
            let oid: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, UInt8(truncating: number)];
            if identifier == algorithmIdentifier(oid, []) { return algorithm; }
        }
        null
    }

    /// Whether `signature` is `key`'s signature over `message`. False too
    /// if the key is of another kind.
    func isValid(signature: Array[UInt8], for message: Array[UInt8], by key: AnyPublicKey) -> Bool {
        match self {
            .RSASHA256 => isValidPKCS1[SHA256](signature, message, key),
            .RSASHA384 => isValidPKCS1[SHA384](signature, message, key),
            .RSASHA512 => isValidPKCS1[SHA512](signature, message, key),
            .RSAPSSSHA256 => isValidPSS[SHA256](signature, message, key),
            .RSAPSSSHA384 => isValidPSS[SHA384](signature, message, key),
            .RSAPSSSHA512 => isValidPSS[SHA512](signature, message, key),
            .ECDSASHA256 => isValidECDSA[SHA256](signature, message, key),
            .ECDSASHA384 => isValidECDSA[SHA384](signature, message, key),
            .ECDSASHA512 => isValidECDSA[SHA512](signature, message, key),
            .Ed25519 => {
                guard let .Ed25519(verifier) = key else { return false; }
                verifier.isValidSignature(Signature(bytes: signature), for: message)
            },
            .MLDSA44 => {
                guard let .MLDSA44(verifier) = key else { return false; }
                verifier.isValidSignature(Signature(bytes: signature), for: message)
            },
            .MLDSA65 => {
                guard let .MLDSA65(verifier) = key else { return false; }
                verifier.isValidSignature(Signature(bytes: signature), for: message)
            },
            .MLDSA87 => {
                guard let .MLDSA87(verifier) = key else { return false; }
                verifier.isValidSignature(Signature(bytes: signature), for: message)
            }
        }
    }
}

func isValidPKCS1[H](signature: Array[UInt8], message: Array[UInt8], key: AnyPublicKey) -> Bool where H: crypto.digest.PKCS1Digest {
    guard let .RSA(rsa) = key else { return false; }
    RSAPKCS1VerifyingKey[H](key: rsa).isValidSignature(Signature(bytes: signature), for: message)
}

func isValidPSS[H](signature: Array[UInt8], message: Array[UInt8], key: AnyPublicKey) -> Bool where H: SignatureDigest {
    guard let .RSA(rsa) = key else { return false; }
    RSAPSSVerifyingKey[H](key: rsa).isValidSignature(Signature(bytes: signature), for: message)
}

/// The hash doesn't have to match the curve's size: P-384 keys signing
/// SHA-256 are common.
func isValidECDSA[H](signature: Array[UInt8], message: Array[UInt8], key: AnyPublicKey) -> Bool where H: SignatureDigest {
    match key {
        .P256(ec) => ECDSAVerifyingKey[crypto.ec.P256, H](key: ec).isValidSignature(der: signature, for: message),
        .P384(ec) => ECDSAVerifyingKey[crypto.ec.P384, H](key: ec).isValidSignature(der: signature, for: message),
        .P521(ec) => ECDSAVerifyingKey[crypto.ec.P521, H](key: ec).isValidSignature(der: signature, for: message),
        _ => false
    }
}

/// `SEQUENCE { algorithm, parameters }`.
func algorithmIdentifier(oid: Array[UInt8], parameters: Array[UInt8]) -> Array[UInt8] {
    var fields = DER.objectIdentifier(oid);
    fields.append(contentsOf: parameters);
    DER.sequence(fields)
}

/// `1.2.840.113549.1.1.number`.
func pkcs1Identifier(number: UInt8) -> Array[UInt8] {
    [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, number]
}

/// Whether `identifier` is RSASSA-PSS with SHA-2 number `hash` for the
/// message and the mask, and a salt as long as the hash (RFC 4055 §3.1).
/// The hash's own parameters may be NULL or absent.
func isPSSIdentifier(identifier: Array[UInt8], hash: UInt8, salt: UInt8) -> Bool {
    let oid: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, hash];
    let forms = [algorithmIdentifier(oid, DER.nullElement()), algorithmIdentifier(oid, [])];
    for message in forms {
        for mask in forms {
            var fields = DER.context(0, message);
            fields.append(contentsOf: DER.context(1, algorithmIdentifier(pkcs1Identifier(8), mask)));
            let saltField: [UInt8] = [salt];
            fields.append(contentsOf: DER.context(2, DER.unsignedInteger(saltField)));
            if identifier == algorithmIdentifier(pkcs1Identifier(10), DER.sequence(fields)) { return true; }
        }
    }
    false
}
