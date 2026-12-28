module x509

import crypto.der.(DERReader, DERTag)
import crypto.error.(CryptoError)

/// The names an authority may issue certificates for (RFC 5280 §4.2.1.10).
struct NameConstraints {
    var permitted: Array[NameRule]
    var excluded: Array[NameRule]

    static func decoding(der: &Slice[UInt8]) -> NameConstraints throws CryptoError {
        var outer = DERReader(bytes: der);
        var fields = try outer.readSequence();
        try outer.finish();
        if fields.isAtEnd { throw CryptoError.InvalidEncoding; }
        var constraints = NameConstraints(permitted: [], excluded: []);
        if fields.nextTag == DERTag.context(0) { constraints.permitted = try NameRule.readingAll(try fields.readContext(0)); }
        if fields.nextTag == DERTag.context(1) { constraints.excluded = try NameRule.readingAll(try fields.readContext(1)); }
        try fields.finish();
        return .Ok(constraints);
    }

    /// Whether `name` is allowed: under no excluded rule and, if there are
    /// permitted rules for its kind, under one of those.
    func permits(name: AlternativeName) -> Bool {
        for rule in self.excluded {
            if rule.kind == nameKind(name) and rule.mayCover(name) { return false; }
        }
        var isLimited = false;
        for rule in self.permitted {
            if rule.kind != nameKind(name) { continue; }
            if rule.covers(name) { return true; }
            isLimited = true;
        }
        not isLimited
    }
}

/// A name's kind, as the DER tag that stands for it.
func nameKind(name: AlternativeName) -> UInt8 {
    match name {
        .DNS(_) => dnsNameTag,
        .IP(_) => ipNameTag,
        .Email(_) => emailNameTag,
        .URI(_) => uriNameTag,
        .Directory(_) => directoryNameTag,
        .Other(tag: tag, contents: _) => tag
    }
}

/// One subtree of names.
enum NameRule {
    /// A domain and everything below it. With a leading dot, only what is
    /// below it. Lowercase.
    case Domain(String)
    /// Mail addresses: one of them, all at one host or, with a leading dot,
    /// all below a domain.
    case Mail(String)
    /// The hosts of URIs: one of them or, with a leading dot, all below it.
    case URIHost(String)
    /// An address range: the address and the mask, one after the other.
    case Range(Array[UInt8])
    /// Distinguished names that begin with these parts.
    case Directory(Array[Array[UInt8]])
    /// A kind of name this doesn't look into, so a certificate with such a
    /// name is refused either way.
    case Unknown(UInt8)

    var kind: UInt8 {
        match self {
            .Domain(_) => dnsNameTag,
            .Mail(_) => emailNameTag,
            .URIHost(_) => uriNameTag,
            .Range(_) => ipNameTag,
            .Directory(_) => directoryNameTag,
            .Unknown(tag) => tag
        }
    }

    /// Reads a GeneralSubtrees. Its `minimum` and `maximum` are never used
    /// (RFC 5280 says so), and count as malformed here.
    static func readingAll(consuming subtrees: DERReader) -> Array[NameRule] throws CryptoError {
        var reader = subtrees;
        var rules: [NameRule] = [];
        if reader.isAtEnd { throw CryptoError.InvalidEncoding; }
        while not reader.isAtEnd {
            var subtree = try reader.readSequence();
            guard let some tag = subtree.nextTag else { throw CryptoError.InvalidEncoding; }
            let contents = try subtree.read(tag);
            try subtree.finish();
            rules.append(try NameRule.decoding(tag, contents));
        }
        return .Ok(rules);
    }

    static func decoding(tag: UInt8, contents: Array[UInt8]) -> NameRule throws CryptoError {
        if tag == dnsNameTag { return .Ok(.Domain(try ruleHost(try asciiText(contents)))); }
        if tag == emailNameTag { return .Ok(.Mail(try mailRule(try asciiText(contents)))); }
        if tag == uriNameTag { return .Ok(.URIHost(try ruleHost(try asciiText(contents)))); }
        if tag == directoryNameTag {
            var reader = DERReader(bytes: contents);
            let name = try DistinguishedName.reading(from: reader);
            try reader.finish();
            return .Ok(.Directory(name.parts));
        }
        if tag != ipNameTag { return .Ok(.Unknown(tag)); }
        if contents.count != 8 and contents.count != 32 { throw CryptoError.InvalidEncoding; }
        if not isPrefixMask(contents((contents.count / 2)..)) { throw CryptoError.InvalidEncoding; }
        return .Ok(.Range(contents));
    }

    /// Whether everything `name` stands for is in the subtree.
    func covers(name: AlternativeName) -> Bool {
        match (self, name) {
            (.Domain(domain), .DNS(host)) => isInDomain(host.lowercased(), domain),
            (.Mail(rule), .Email(address)) => isMailCovered(address, rule),
            (.URIHost(rule), .URI(uri)) => uriHost(uri).map { isHostCovered(it, rule) } ?? false,
            (.Range(range), .IP(address)) => isInRange(addressBytes(address), range),
            (.Directory(parts), .Directory(directory)) => hasPrefix(directory.parts, parts),
            _ => false
        }
    }

    /// Whether anything `name` stands for may be in the subtree, for rules
    /// that forbid. `*.example.com` stands for `internal.example.com` too, so
    /// a rule against that covers it. When it can't be told, the answer is
    /// yes.
    func mayCover(name: AlternativeName) -> Bool {
        if let .Unknown(_) = self { return true; }
        if self.covers(name) { return true; }
        if let .Range(range) = self {
            guard let .IP(address) = name else { return false; }
            guard let some other = otherForm(addressBytes(address)) else { return false; }
            return isInRange(other, range);
        }
        if let .Directory(parts) = self {
            guard let .Directory(directory) = name else { return false; }
            return mayHavePrefix(directory.parts, parts);
        }
        // A URI without a host name can't be held against the rule.
        if let .URI(uri) = name { return uriHost(uri) == null; }
        guard let .Domain(domain) = self else { return false; }
        guard let .DNS(host) = name else { return false; }
        if not host.starts(with: "*.") { return false; }
        guard let some (_, parent) = domain.split(once: ".") else { return false; }
        host.lowercased() == "*.\(parent)"
    }
}

func isInDomain(host: String, domain: String) -> Bool {
    if domain.isEmpty or host == domain { return true; }
    if domain.starts(with: ".") { return host.ends(with: domain); }
    host.ends(with: ".\(domain)")
}

/// The host name in a rule, lowercase, with its leading dot if it has one.
/// Anything else that isn't a host name is malformed: ignoring what an
/// authority meant to forbid would be worse than refusing it.
func ruleHost(text: String) -> String throws CryptoError {
    if text.isEmpty { return .Ok(text); }
    let host = if text.starts(with: ".") { String(fromUtf8Unchecked: text.toBytes()(1..)) } else { text };
    if host.ends(with: ".") { throw CryptoError.InvalidEncoding; }
    guard let some .Host(_) = ServerName.parsing(host) else { throw CryptoError.InvalidEncoding; }
    return .Ok(text.lowercased());
}

/// A mail rule with its host in lowercase.
func mailRule(text: String) -> String throws CryptoError {
    guard let some (user, host) = splitAtLast(text, 0x40) else { return ruleHost(text); }
    if user.isEmpty or host.isEmpty or host.starts(with: ".") { throw CryptoError.InvalidEncoding; }
    return .Ok("\(user)@\(try ruleHost(host))");
}

/// Whether `host` is the one `rule` names or, for a rule with a leading
/// dot, below it. An empty rule is for every host.
func isHostCovered(host: String, rule: String) -> Bool {
    if rule.isEmpty { return true; }
    if rule.starts(with: ".") { return host.ends(with: rule); }
    host == rule
}

func isMailCovered(address: String, rule: String) -> Bool {
    // The part before the @ is case-sensitive, and may be quoted and have
    // an @ of its own.
    guard let some (user, text) = splitAtLast(address, 0x40) else { return rule.isEmpty; }
    var host = text.lowercased();
    if let some .Host(name) = ServerName.parsing(host) { host = name; }
    guard let some (ruleUser, ruleHost) = splitAtLast(rule, 0x40) else { return isHostCovered(host, rule); }
    user == ruleUser and host == ruleHost
}

/// `text` before and after the last `separator`.
func splitAtLast(text: String, separator: UInt8) -> (String, String)? {
    let bytes = text.toBytes();
    var i = bytes.count - 1;
    while i >= 0 {
        if bytes(i) == separator {
            return .Some((String(fromUtf8Unchecked: bytes(0..<i)), String(fromUtf8Unchecked: bytes((i + 1)..))));
        }
        i -= 1;
    }
    null
}

/// The host name in `scheme://user@host:port/path`, lowercase. Null if
/// there is none, or an address instead.
func uriHost(uri: String) -> String? {
    guard let some (scheme, rest) = uri.split(once: "://") else { return null; }
    // Or `https:evil.example/x://` would pass for a scheme.
    for c in scheme.bytes {
        let isLetter = (c | 0x20) >= 0x61 and (c | 0x20) <= 0x7a;
        // + - .
        if not (isLetter or (c >= 0x30 and c <= 0x39) or c == 0x2b or c == 0x2d or c == 0x2e) { return null; }
    }
    var authority: [UInt8] = [];
    for c in rest.bytes {
        // / ? # end it, and \ does for some readers.
        if c == 0x2f or c == 0x3f or c == 0x23 or c == 0x5c { break; }
        authority.append(c);
    }
    var host = String(fromUtf8Unchecked: authority);
    if let some (_, after) = splitAtLast(host, 0x40) { host = after; }
    if let some (before, _) = splitAtLast(host, 0x3a) { host = before; }
    match ServerName.parsing(host) {
        .Some(.Host(name)) => .Some(name),
        _ => null
    }
}

func isInRange(address: Array[UInt8], range: Array[UInt8]) -> Bool {
    let size = address.count;
    if range.count != 2 * size { return false; }
    for i in 0..<size {
        if (address(i) ^ range(i)) & range(size + i) != 0 { return false; }
    }
    true
}

/// An IPv4 address as the IPv6 address `::ffff:a.b.c.d`, and the other way
/// around. Both reach the same computer. Null for other addresses.
func otherForm(address: Array[UInt8]) -> Array[UInt8]? {
    var prefix = Array[UInt8](repeating: 0, count: 10);
    prefix.append(0xff);
    prefix.append(0xff);
    if address.count == 4 {
        prefix.append(contentsOf: address);
        return .Some(prefix);
    }
    if address(0..<12).toOwned() != prefix { return null; }
    .Some(address(12..<16).toOwned())
}

/// Whether `mask` is ones followed by zeros.
func isPrefixMask(mask: &Slice[UInt8]) -> Bool {
    var ended = false;
    for byte in mask {
        if ended and byte != 0 { return false; }
        // 0xff ^ byte is 2^k - 1 for a prefix.
        let rest = 0xff ^ byte;
        if rest & (rest.addWrapping(1)) != 0 { return false; }
        if byte != 0xff { ended = true; }
    }
    true
}

func hasPrefix(parts: Array[Array[UInt8]], prefix: Array[Array[UInt8]]) -> Bool {
    if parts.count < prefix.count { return false; }
    for i in 0..<prefix.count {
        if parts(i) != prefix(i) { return false; }
    }
    true
}

func mayHavePrefix(parts: Array[Array[UInt8]], prefix: Array[Array[UInt8]]) -> Bool {
    if parts.count < prefix.count { return false; }
    for i in 0..<prefix.count {
        if not mayBeSamePart(parts(i), prefix(i)) { return false; }
    }
    true
}
