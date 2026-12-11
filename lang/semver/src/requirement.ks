// Version requirements: comma-separated comparators such as
// `>=1.2.0, <2.0.0` or `^1.4`, matched against a Version.

module semver

/// The operator at the front of a comparator.
public enum Op: Equatable {
    /// `=1.2.3`, or a bare `1.2.3`. A partial version matches every version
    /// it prefixes: `=1.2` and `1.2.*` both mean `>=1.2.0, <1.3.0`.
    case Exact
    /// `>1.2.3`
    case Greater
    /// `>=1.2.3`
    case GreaterOrEqual
    /// `<1.2.3`
    case Less
    /// `<=1.2.3`
    case LessOrEqual
    /// `~1.2.3`: patch updates only (`>=1.2.3, <1.3.0`). `~1` allows any `1.x.y`.
    case Tilde
    /// `^1.2.3`: updates that don't change the leftmost non-zero component
    /// (`>=1.2.3, <2.0.0`; `^0.2.3` is `>=0.2.3, <0.3.0`; `^0.0.3` is `=0.0.3`).
    case Caret

    public func isEqual(to other: Op) -> Bool {
        self.symbol == other.symbol
    }

    /// How the operator is written.
    public var symbol: String {
        match self {
            .Exact => "=",
            .Greater => ">",
            .GreaterOrEqual => ">=",
            .Less => "<",
            .LessOrEqual => "<=",
            .Tilde => "~",
            .Caret => "^"
        }
    }
}

/// One operator applied to a possibly partial version, such as `>=1.2`.
///
/// A missing `minor` or `patch` means "any": `<2` compares majors only.
/// `preRelease` can be non-empty only when all three numbers are present.
public struct Comparator: Cloneable, Formattable {
    public var op: Op
    public var major: UInt64
    public var minor: UInt64?
    public var patch: UInt64?
    public var preRelease: Array[Identifier]

    public init(op op: Op, major major: UInt64, minor minor: UInt64?, patch patch: UInt64?, preRelease preRelease: Array[Identifier]) {
        self.op = op;
        self.major = major;
        self.minor = minor;
        self.patch = patch;
        self.preRelease = preRelease;
    }

    public func clone() -> Comparator {
        var pre: Array[Identifier] = [];
        for id in self.preRelease {
            pre.append(id.clone())
        }
        Comparator(op: self.op, major: self.major, minor: self.minor, patch: self.patch, preRelease: pre)
    }

    /// True when `version` falls inside this comparator's range. Ignores the
    /// pre-release opt-in rule, which `VersionReq.matches` applies on top.
    public func matches(version: Version) -> Bool {
        match self.op {
            .Exact => self.matchesExact(version),
            .Greater => self.order(version) == Ordering.Greater,
            .GreaterOrEqual => self.order(version) != Ordering.Less,
            .Less => self.order(version) == Ordering.Less,
            .LessOrEqual => self.order(version) != Ordering.Greater,
            .Tilde => self.matchesTilde(version),
            .Caret => self.matchesCaret(version)
        }
    }

    /// Orders `version` against this comparator's version, looking only at
    /// the components the comparator spells out.
    func order(version: Version) -> Ordering {
        let byMajor = version.major.compare(self.major);
        guard let some minor = self.minor else { return byMajor; }
        let byMinor = byMajor.then(version.minor.compare(minor));
        guard let some patch = self.patch else { return byMinor; }
        version.comparePrecedence(to: Version(major: self.major, minor: minor, patch: patch, preRelease: self.preRelease.clone(), build: []))
    }

    func matchesExact(version: Version) -> Bool {
        self.order(version) == Ordering.Equal
    }

    func matchesTilde(version: Version) -> Bool {
        // Same major and (if given) minor, and not below the lower bound.
        if version.major != self.major {
            return false
        }
        guard let some minor = self.minor else { return true; }
        version.minor == minor and self.order(version) != Ordering.Less
    }

    func matchesCaret(version: Version) -> Bool {
        if version.major != self.major {
            return false
        }
        guard let some minor = self.minor else { return true; }
        if self.major > 0 {
            return self.order(version) != Ordering.Less
        }
        // 0.y: the minor is the breaking component.
        if version.minor != minor {
            return false
        }
        guard let some patch = self.patch else { return true; }
        if minor > 0 {
            return self.order(version) != Ordering.Less
        }
        // 0.0.z: only that exact patch (and its pre-releases at or above).
        version.patch == patch and self.order(version) != Ordering.Less
    }

    /// True when this comparator names `version`'s exact `major.minor.patch`
    /// with a pre-release, which opts that release line into pre-releases.
    func allowsPreReleaseOf(version: Version) -> Bool {
        if self.preRelease.isEmpty or self.major != version.major {
            return false
        }
        guard let some minor = self.minor else { return false; }
        guard let some patch = self.patch else { return false; }
        minor == version.minor and patch == version.patch
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(self.op.symbol);
        writer.append("\(self.major)");
        guard let some minor = self.minor else { return; }
        writer.append(".\(minor)");
        guard let some patch = self.patch else { return; }
        writer.append(".\(patch)");
        if not self.preRelease.isEmpty {
            writer.append("-");
            writer.append(joinIdentifiers(self.preRelease))
        }
    }
}

/// A set of comparators that a version must all satisfy, such as
/// `>=1.2.0, <1.5.0` or `^2.1`.
///
/// Pre-releases are opt-in: `1.3.0-beta` matches only if some comparator
/// names `1.3.0` with a pre-release (like `>=1.3.0-alpha`), so `^1.2` never
/// picks up an unstable `1.9.0-rc.1`. This is the rule Cargo and npm use.
///
/// # Examples
///
/// ```
/// let req = try VersionReq.parse("^1.2");
/// req.matches(try Version.parse("1.9.0"))      // true
/// req.matches(try Version.parse("2.0.0"))      // false
/// req.matches(try Version.parse("1.3.0-rc.1")) // false
/// ```
public struct VersionReq: Cloneable, Formattable {
    /// Every comparator must match. Empty means any version matches.
    public var comparators: Array[Comparator]

    public init(comparators comparators: Array[Comparator]) {
        self.comparators = comparators;
    }

    /// The requirement every version satisfies, written `*`.
    public static var any: VersionReq { VersionReq(comparators: []) }

    /// The requirement that matches exactly `version` (ignoring build metadata).
    public static func exactly(version: Version) -> VersionReq {
        let c = Comparator(op: Op.Exact, major: version.major, minor: version.minor, patch: version.patch, preRelease: version.preRelease.clone());
        VersionReq(comparators: [c])
    }

    /// Parses a comma-separated list of comparators.
    ///
    /// Each comparator is an optional operator (`=`, `>`, `>=`, `<`, `<=`,
    /// `~`, `^`) and a version that may leave out `minor` and `patch` or
    /// write them as `*`, `x` or `X`. A bare version means `=`, so `1.2.3`
    /// matches only `1.2.3` and `1.2` matches any `1.2.x`. `*` alone matches
    /// everything. Build metadata is not allowed.
    ///
    /// # Errors
    ///
    /// Throws `SemverError` for an empty comparator, an unknown operator, a
    /// malformed number, or a pre-release on a partial version.
    public static func parse(text: String) -> VersionReq throws SemverError {
        match parseRequirement(text) {
            .Ok(req) => .Ok(req),
            .Err(reason) => throw SemverError(kind: "requirement", input: text.clone(), reason: reason)
        }
    }

    /// True when `version` satisfies every comparator, under the
    /// pre-release opt-in rule described on the type.
    public func matches(version: Version) -> Bool {
        for c in self.comparators {
            if not c.matches(version) {
                return false
            }
        }
        if not version.isPreRelease {
            return true
        }
        for c in self.comparators {
            if c.allowsPreReleaseOf(version) {
                return true
            }
        }
        false
    }

    public func clone() -> VersionReq {
        var cs: Array[Comparator] = [];
        for c in self.comparators {
            cs.append(c.clone())
        }
        VersionReq(comparators: cs)
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        if self.comparators.isEmpty {
            writer.append("*");
            return
        }
        var first = true;
        for c in self.comparators {
            if not first {
                writer.append(", ")
            }
            writer.append("\(c)");
            first = false
        }
    }
}

// ============================================================================
// PARSING
// ============================================================================

/// Splits on ',' and parses each comparator; backs `VersionReq.parse`.
func parseRequirement(text: String) -> VersionReq throws String {
    var cs: Array[Comparator] = [];
    let end = text.bytes.count;
    var partStart: Int64 = 0;
    loop {
        let partEnd = findByte(text, 44, partStart, end) ?? end; // ','
        match try parseComparator(text, partStart, partEnd) {
            some c => cs.append(c),
            null => {}
        };
        if partEnd == end {
            break
        }
        partStart = partEnd + 1
    }
    VersionReq(comparators: cs)
}

/// Parses one comparator from `text[start..<end]`. Returns null for a
/// wildcard major (`*`), which places no constraint.
func parseComparator(text: String, start: Int64, end: Int64) -> Comparator? throws String {
    var i = skipSpaces(text, start, end);
    var stop = end;
    while stop > i and isSpace(byteAt(text, stop - 1)) {
        stop = stop - 1
    }
    if i == stop {
        throw "empty comparator"
    }

    let (op, opLength) = parseOp(text, i, stop);
    i = skipSpaces(text, i + opLength, stop);
    if i == stop {
        throw "expected a version after '\(op.symbol)'"
    }
    if findByte(text, 43, i, stop) != null { // '+'
        throw "build metadata is not allowed in a requirement"
    }

    let preStart = findByte(text, 45, i, stop) ?? stop; // '-'
    var parts: Array[UInt64?] = [];
    var partStart = i;
    var sawWildcard = false;
    loop {
        let partEnd = findByte(text, 46, partStart, preStart) ?? preStart; // '.'
        if parts.count == 3 {
            throw "too many components; expected at most MAJOR.MINOR.PATCH"
        }
        if isWildcard(text, partStart, partEnd) {
            sawWildcard = true;
            parts.append(null)
        } else {
            if sawWildcard {
                throw "a number cannot follow a wildcard"
            }
            parts.append(try parseNumber(text, partStart, partEnd, componentName(parts.count)))
        }
        if partEnd == preStart {
            break
        }
        partStart = partEnd + 1
    }

    var pre: Array[Identifier] = [];
    if preStart < stop {
        if parts.count != 3 or sawWildcard {
            throw "a pre-release needs a full MAJOR.MINOR.PATCH"
        }
        pre = try parsePreRelease(text, preStart + 1, stop)
    }

    guard let some major = parts(0) else { return null; }
    let minor = parts(checked: 1) ?? null;
    let patch = parts(checked: 2) ?? null;
    let c: Comparator? = Comparator(op: op, major: major, minor: minor, patch: patch, preRelease: pre);
    c
}

/// Reads an operator at `text[i]`; a missing one means `Exact`.
func parseOp(text: String, i: Int64, end: Int64) -> (Op, Int64) {
    let b = byteAt(text, i);
    let next: UInt8 = if i + 1 < end { byteAt(text, i + 1) } else { 0 };
    if b == 62 { // '>'
        return if next == 61 { (Op.GreaterOrEqual, 2) } else { (Op.Greater, 1) }
    }
    if b == 60 { // '<'
        return if next == 61 { (Op.LessOrEqual, 2) } else { (Op.Less, 1) }
    }
    if b == 61 { return (Op.Exact, 1) } // '='
    if b == 126 { return (Op.Tilde, 1) } // '~'
    if b == 94 { return (Op.Caret, 1) } // '^'
    (Op.Exact, 0)
}

/// `*`, `x` or `X` standing for a whole component.
func isWildcard(text: String, start: Int64, end: Int64) -> Bool {
    if end - start != 1 {
        return false
    }
    let b = byteAt(text, start);
    b == 42 or b == 120 or b == 88
}

func componentName(index: Int64) -> String {
    match index {
        0 => "major version",
        1 => "minor version",
        _ => "patch version"
    }
}

func skipSpaces(text: String, start: Int64, end: Int64) -> Int64 {
    var i = start;
    while i < end and isSpace(byteAt(text, i)) {
        i = i + 1
    }
    i
}
