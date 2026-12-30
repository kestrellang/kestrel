module x509

import std.network.(IpAddress)

/// The server a connection was meant for.
enum ServerName {
    /// Lowercase, without a dot at the end.
    case Host(String)
    case Address(Array[UInt8])

    /// Null for text that no certificate can be for. Names in other scripts
    /// have to be in their ASCII (`xn--`) form.
    static func parsing(text: String) -> ServerName? {
        if let some address = IpAddress.parse(text) { return .Some(.Address(addressBytes(address))); }
        var bytes = text.toBytes();
        if text.ends(with: ".") { let _ = bytes.popLast(); }
        if bytes.isEmpty or bytes.count > 253 { return null; }
        var label = 0;
        var isNumber = true;
        for c in bytes {
            if c == 0x2e {
                if label == 0 { return null; }
                label = 0;
                isNumber = true;
                continue;
            }
            let isDigit = c >= 0x30 and c <= 0x39;
            let isLetter = (c | 0x20) >= 0x61 and (c | 0x20) <= 0x7a;
            // - and _
            if not (isDigit or isLetter or c == 0x2d or c == 0x5f) { return null; }
            if not isDigit { isNumber = false; }
            label += 1;
            if label > 63 { return null; }
        }
        // `127.1` and the like are addresses to some resolvers.
        if label == 0 or isNumber { return null; }
        .Some(.Host(String(fromUtf8Unchecked: bytes).lowercased()))
    }

    /// Whether a certificate for `name` is one for this server (RFC 6125
    /// §6.4). `*` stands for exactly one label, and only as the whole
    /// first one, with at least two after it.
    func matches(name: AlternativeName) -> Bool {
        match (self, name) {
            (.Address(bytes), .IP(address)) => addressBytes(address) == bytes,
            (.Host(host), .DNS(pattern)) => matchesPattern(host, pattern.lowercased()),
            _ => false
        }
    }
}

func matchesPattern(host: String, pattern: String) -> Bool {
    if not pattern.starts(with: "*.") { return host == pattern; }
    guard let some (_, parent) = host.split(once: ".") else { return false; }
    parent.contains(".") and pattern == "*.\(parent)"
}
