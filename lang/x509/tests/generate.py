"""Writes certificates.ks, the certificates that checks.ks checks.

Usage: python3 generate.py > certificates.ks
Needs the `cryptography` package, version 50 or later. Keys and signatures
are new on every run.
"""

import base64
import datetime
import ipaddress

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, mldsa, padding, rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID, ObjectIdentifier

SERVER = ExtendedKeyUsageOID.SERVER_AUTH
CLIENT = ExtendedKeyUsageOID.CLIENT_AUTH

out = {}


def p256():
    return ec.generate_private_key(ec.SECP256R1())


def name(common, **more):
    attributes = [x509.NameAttribute(NameOID.COMMON_NAME, common)]
    if "organization" in more:
        attributes.insert(0, x509.NameAttribute(NameOID.ORGANIZATION_NAME, more["organization"]))
    return x509.Name(attributes)


class Issuer:
    def __init__(self, subject, key):
        self.subject = subject if isinstance(subject, x509.Name) else name(subject)
        self.key = key


def certify(
    label, issuer, subject, key,
    years=(2020, 2040), ca=None, depth=None, signs=None, purposes=None,
    names=None, permitted=None, excluded=None, unknown=None, algorithm="default", pss=None, digital=True,
):
    """Issues a certificate and keeps it as `label`."""
    if not isinstance(subject, x509.Name):
        subject = name(subject)
    builder = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer.subject)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(datetime.datetime(years[0], 1, 1))
        .not_valid_after(datetime.datetime(years[1], 1, 1))
    )
    if ca is not None:
        builder = builder.add_extension(x509.BasicConstraints(ca=ca, path_length=depth), critical=True)
    if signs is not None:
        usage = x509.KeyUsage(digital, False, False, False, False, signs, False, False, False)
        builder = builder.add_extension(usage, critical=True)
    if purposes is not None:
        builder = builder.add_extension(x509.ExtendedKeyUsage(purposes), critical=False)
    if names is not None:
        builder = builder.add_extension(x509.SubjectAlternativeName(names), critical=False)
    if permitted is not None or excluded is not None:
        builder = builder.add_extension(x509.NameConstraints(permitted, excluded), critical=True)
    if unknown is not None:
        extension = x509.UnrecognizedExtension(ObjectIdentifier("1.3.6.1.4.1.99999.1"), b"\x05\x00")
        builder = builder.add_extension(extension, critical=unknown)
    if algorithm == "default":
        algorithm = None if isinstance(issuer.key, (ed25519.Ed25519PrivateKey, mldsa.MLDSA44PrivateKey)) else hashes.SHA256()
    certificate = builder.sign(issuer.key, algorithm, rsa_padding=pss) if pss else builder.sign(issuer.key, algorithm)
    out[label] = certificate.public_bytes(serialization.Encoding.DER)
    return Issuer(subject, key)


def dns(*hosts):
    return [x509.DNSName(host) for host in hosts]


def ip(network):
    return x509.IPAddress(ipaddress.ip_network(network))


leaf_key = p256()
example = dns("example.com", "*.wild.example.com")


def leaf(label, issuer, **options):
    options.setdefault("names", example)
    options.setdefault("purposes", [SERVER, CLIENT])
    certify(label, issuer, name("Server", organization="Example, Inc."), leaf_key, **options)


def authority(label, issuer, subject, **options):
    options.setdefault("ca", True)
    options.setdefault("signs", True)
    return certify(label, issuer, subject, options.pop("key", None) or p256(), **options)


def root(label, subject, key=None, **options):
    key = key or p256()
    return authority(label, Issuer(subject, key), subject, key=key, **options)


# The ordinary case.
top = root("root", "Test Root")
middle = authority("middle", top, "Test Middle", depth=0)
addresses = [x509.IPAddress(ipaddress.ip_address(a)) for a in ("192.0.2.1", "2001:db8::1")]
leaf("server", middle, names=example + addresses)
leaf("noNames", middle, names=None)
leaf("expired", middle, years=(2020, 2024))
leaf("clientOnly", middle, purposes=[CLIENT])
leaf("anyPurpose", middle, purposes=[ExtendedKeyUsageOID.ANY_EXTENDED_KEY_USAGE])
leaf("noPurposes", middle, purposes=None)
leaf("unknownCritical", middle, unknown=True)
leaf("unknownIgnored", middle, unknown=False)

# Issuers that may not issue.
for label, options in {
    "expiredMiddle": {"years": (2020, 2024)},
    "notAuthority": {"ca": False},
    "noConstraints": {"ca": None},
    "cannotSign": {"signs": False},
    "clientMiddle": {"purposes": [CLIENT]},
    "criticalMiddle": {"unknown": True},
}.items():
    leaf(label + "Leaf", authority(label, top, label, **options))

# Another authority's name with a key of one's own.
leaf("forged", Issuer("Test Middle", p256()))

# Longer chains.
leaf("tooDeep", authority("belowMiddle", middle, "Below Middle"))
renewed = authority("middleRenewed", middle, "Test Middle", depth=0)
leaf("belowRenewed", renewed)

# Two certificates for one authority, of which one has expired.
shared = p256()
authority("sharedOld", top, "Shared", key=shared, years=(2020, 2024))
leaf("sharedLeaf", authority("sharedNew", top, "Shared", key=shared))

# Two authorities that vouch for each other and for nobody else, and many
# that all have the same name and key usage but keys that don't fit.
one, two = Issuer("Loop One", p256()), Issuer("Loop Two", p256())
authority("loopOne", two, "Loop One", key=one.key)
authority("loopTwo", one, "Loop Two", key=two.key)
leaf("loopLeaf", one)

# Name constraints.
def constrained(label, names, subject="Server", **options):
    issuer = authority(label, top, label, **options)
    certify(label + "Leaf", issuer, subject, leaf_key, names=names, purposes=[SERVER])

constrained("inside", dns("a.example.com", "example.com"), permitted=dns("example.com"))
constrained("outside", dns("example.com", "example.org"), permitted=dns("example.com"))
constrained("lookalike", dns("notexample.com"), permitted=dns("example.com"))
constrained("excluded", dns("www.secret.example.com"), excluded=dns("secret.example.com"))
constrained("wildcardOverExcluded", dns("*.example.com"), excluded=dns("secret.example.com"))
constrained("insideRange", [x509.IPAddress(ipaddress.ip_address("192.0.2.200"))], permitted=[ip("192.0.2.0/24")])
constrained("outsideRange", [x509.IPAddress(ipaddress.ip_address("192.0.3.1"))], permitted=[ip("192.0.2.0/24")])
constrained("insideDirectory", dns("example.com"), name("Server", organization="Here"),
            permitted=[x509.DirectoryName(x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Here")]))])
constrained("outsideDirectory", dns("example.com"), name("Server", organization="There"),
            permitted=[x509.DirectoryName(x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Here")]))])
constrained("insideMail", [x509.RFC822Name("ann@example.com")], permitted=[x509.RFC822Name("example.com")])
constrained("outsideMail", [x509.RFC822Name("ann@example.org")], permitted=[x509.RFC822Name("example.com")])
constrained("insideURI", [x509.UniformResourceIdentifier("spiffe://a.example.com/x")],
            permitted=[x509.UniformResourceIdentifier(".example.com")])
constrained("outsideURI", [x509.UniformResourceIdentifier("spiffe://example.org/a.example.com")],
            permitted=[x509.UniformResourceIdentifier(".example.com")])
constrained("otherKind", [x509.RegisteredID(ObjectIdentifier("1.2.3"))], permitted=[x509.RegisteredID(ObjectIdentifier("1.2.3"))])


def organization(value, kind):
    return x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, value, kind)])


# The same name stored differently is still forbidden.
printable, utf8 = x509.name._ASN1Type.PrintableString, x509.name._ASN1Type.UTF8String
evil = [x509.DirectoryName(organization("Evil Corp", printable))]
constrained("sameDirectory", dns("example.com"), organization("Evil Corp", printable), excluded=evil)
constrained("directoryInOtherForm", dns("example.com"), organization("Evil Corp", utf8), excluded=evil)
constrained("directoryInOtherCase", dns("example.com"), organization("EVIL  corp", utf8), excluded=evil)
constrained("otherDirectory", dns("example.com"), x509.Name([
    x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Good Corp"), x509.NameAttribute(NameOID.COMMON_NAME, "Server")]), excluded=evil)
constrained("anyMail", [x509.RFC822Name("ann@example.com")], excluded=[x509.RFC822Name._init_without_validation("")])
constrained("anyURI", [x509.UniformResourceIdentifier("https://example.com/")], excluded=[x509.UniformResourceIdentifier("")])
constrained("mailWithDot", [x509.RFC822Name("ann@example.com.")], excluded=[x509.RFC822Name("example.com")])
constrained("mappedAddress", [x509.IPAddress(ipaddress.ip_address("::ffff:10.0.0.1"))], excluded=[ip("10.0.0.0/8")])
constrained("schemeWithHost", [x509.UniformResourceIdentifier("https:example.org/x://example.com")],
            permitted=[x509.UniformResourceIdentifier("example.com")])
# A rule that isn't a host name.
authority("dottedRule", top, "Dotted", excluded=dns("example.com."))

# A server's own certificate that is also an authority's.
leaf("issuedBySelfSigned", root("selfSigned", "Self-signed", names=example))

# Every way to sign.
rsa_key = rsa.generate_private_key(65537, 2048)
pss = padding.PSS(padding.MGF1(hashes.SHA256()), 32)
long_salt = padding.PSS(padding.MGF1(hashes.SHA256()), 20)
leaf("rsaLeaf", root("rsaRoot", "RSA Root", rsa_key), algorithm=hashes.SHA512())
leaf("pssLeaf", Issuer("RSA Root", rsa_key), pss=pss)
leaf("oddSaltLeaf", Issuer("RSA Root", rsa_key), pss=long_salt)
weak_key = rsa.generate_private_key(65537, 1024)
leaf("weakLeaf", root("weakRoot", "Weak Root", weak_key))
certify("weakKeyLeaf", middle, "Server", weak_key, names=example, purposes=[SERVER])
leaf("onlySigns", middle, signs=True, digital=False)
leaf("p384Leaf", root("p384Root", "P-384 Root", ec.generate_private_key(ec.SECP384R1())), algorithm=hashes.SHA384())
leaf("p521Leaf", root("p521Root", "P-521 Root", ec.generate_private_key(ec.SECP521R1())), algorithm=hashes.SHA512())
leaf("ed25519Leaf", root("ed25519Root", "Ed25519 Root", ed25519.Ed25519PrivateKey.generate()))
leaf("mldsaLeaf", root("mldsaRoot", "ML-DSA Root", mldsa.MLDSA44PrivateKey.generate()))

print("// Written by generate.py; don't edit.")
print("module x509.tests.checks\n")
print("/// Certificates by name, as base64 of their DER.")
print("func encodedCertificates() -> Dictionary[String, String] {")
print("    var all: [String: String] = [:];")
for label, der in out.items():
    print(f'    all("{label}") = "{base64.b64encode(der).decode()}";')
print("    all\n}")
