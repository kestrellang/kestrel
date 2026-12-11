// Byte-level parsing shared by Version and VersionReq.
//
// Works on byte offsets into the input rather than slices so every helper
// returns owned values; SemVer's grammar is pure ASCII, so bytes suffice.

module semver

/// Parses a strict SemVer 2.0.0 version; backs `Version.parse`.
func parseVersion(text: &StringSlice) -> Version throws SemverError {
    match parseVersionRange(text, 0, text.bytes.count) {
        .Ok(v) => .Ok(v),
        .Err(reason) => throw SemverError.InvalidVersion(input: text.toOwned(), reason: reason)
    }
}

/// Parses the full version in `text[start..<end]`, failing with a reason.
func parseVersionRange(text: &StringSlice, start: Int64, end: Int64) -> Version throws String {
    if start == end {
        throw "empty string"
    }
    // Build metadata runs from the first '+' to the end; the pre-release
    // runs from the first '-' before that. Core numbers never hold either.
    let buildStart = findByte(text, 43, start, end) ?? end; // '+'
    let preStart = findByte(text, 45, start, buildStart) ?? buildStart; // '-'

    let core = try parseCore(text, start, preStart);
    var pre: Array[Identifier] = [];
    if preStart < buildStart {
        pre = try parsePreRelease(text, preStart + 1, buildStart)
    }
    var build: Array[String] = [];
    if buildStart < end {
        build = try parseBuild(text, buildStart + 1, end)
    }
    Version(major: core.major, minor: core.minor, patch: core.patch, preRelease: pre, build: build)
}

/// Parses exactly three dot-separated numbers.
func parseCore(text: &StringSlice, start: Int64, end: Int64) -> Version throws String {
    let dot1 = findByte(text, 46, start, end) ?? end;
    if dot1 == end {
        throw "expected MAJOR.MINOR.PATCH"
    }
    let dot2 = findByte(text, 46, dot1 + 1, end) ?? end;
    if dot2 == end {
        throw "expected MAJOR.MINOR.PATCH"
    }
    if findByte(text, 46, dot2 + 1, end) != null {
        throw "too many components; expected MAJOR.MINOR.PATCH"
    }
    let major = try parseNumber(text, start, dot1, "major version");
    let minor = try parseNumber(text, dot1 + 1, dot2, "minor version");
    let patch = try parseNumber(text, dot2 + 1, end, "patch version");
    Version(major: major, minor: minor, patch: patch)
}

/// Parses a numeric component: ASCII digits, no leading zero, fits UInt64.
func parseNumber(text: &StringSlice, start: Int64, end: Int64, what: String) -> UInt64 throws String {
    if start == end {
        throw "empty \(what)"
    }
    if not allDigits(text, start, end) {
        throw "\(what) must be a number"
    }
    if end - start > 1 and byteAt(text, start) == 48 { // '0'
        throw "leading zero in \(what)"
    }
    guard let some n = UInt64(parsing: text.asSlice().subslice(from: start, to: end)) else {
        throw "\(what) is too large"
    }
    n
}

/// Parses dot-separated pre-release identifiers (§9).
func parsePreRelease(text: &StringSlice, start: Int64, end: Int64) -> Array[Identifier] throws String {
    var ids: Array[Identifier] = [];
    var partStart = start;
    loop {
        let partEnd = findByte(text, 46, partStart, end) ?? end;
        ids.append(try parseIdentifier(text, partStart, partEnd));
        if partEnd == end {
            break
        }
        partStart = partEnd + 1
    }
    ids
}

/// Parses one pre-release identifier: numeric if it is all digits.
func parseIdentifier(text: &StringSlice, start: Int64, end: Int64) -> Identifier throws String {
    if start == end {
        throw "empty pre-release identifier"
    }
    if not allIdentifierBytes(text, start, end) {
        throw "pre-release identifiers may only use [0-9A-Za-z-]"
    }
    if allDigits(text, start, end) {
        let n = try parseNumber(text, start, end, "numeric pre-release identifier");
        return Identifier.Numeric(n)
    }
    Identifier.Alphanumeric(text.asSlice().subslice(from: start, to: end).toOwned())
}

/// Parses dot-separated build identifiers (§10). Leading zeros are allowed.
func parseBuild(text: &StringSlice, start: Int64, end: Int64) -> Array[String] throws String {
    var parts: Array[String] = [];
    var partStart = start;
    loop {
        let partEnd = findByte(text, 46, partStart, end) ?? end;
        if partStart == partEnd {
            throw "empty build metadata identifier"
        }
        if not allIdentifierBytes(text, partStart, partEnd) {
            throw "build metadata may only use [0-9A-Za-z-]"
        }
        parts.append(text.asSlice().subslice(from: partStart, to: partEnd).toOwned());
        if partEnd == end {
            break
        }
        partStart = partEnd + 1
    }
    parts
}

// ============================================================================
// BYTE HELPERS
// ============================================================================

func byteAt(text: &StringSlice, i: Int64) -> UInt8 {
    unsafe text.bytes(unchecked: i)
}

/// Offset of the first `byte` in `text[start..<end]`, or null.
func findByte(text: &StringSlice, byte: UInt8, start: Int64, end: Int64) -> Int64? {
    var i = start;
    while i < end {
        if byteAt(text, i) == byte {
            return i
        }
        i = i + 1
    }
    null
}

func isDigit(b: UInt8) -> Bool {
    b >= 48 and b <= 57
}

/// `[0-9A-Za-z-]`, the identifier alphabet of §9 and §10.
func isIdentifierByte(b: UInt8) -> Bool {
    isDigit(b) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45
}

func allDigits(text: &StringSlice, start: Int64, end: Int64) -> Bool {
    var i = start;
    while i < end {
        if not isDigit(byteAt(text, i)) {
            return false
        }
        i = i + 1
    }
    true
}

func allIdentifierBytes(text: &StringSlice, start: Int64, end: Int64) -> Bool {
    var i = start;
    while i < end {
        if not isIdentifierByte(byteAt(text, i)) {
            return false
        }
        i = i + 1
    }
    true
}

/// True for space, tab, newline and carriage return.
func isSpace(b: UInt8) -> Bool {
    b == 32 or b == 9 or b == 10 or b == 13
}
