// The Version type: MAJOR.MINOR.PATCH with optional pre-release and build
// metadata, per Semantic Versioning 2.0.0 (https://semver.org).

module semver

/// A semantic version such as `1.4.2`, `2.0.0-rc.1` or `1.0.0+build.7`.
///
/// `compare` is a total order: SemVer precedence first, then build
/// metadata as a final tie-break so that `==`, `<` and hashing all agree.
/// Use `comparePrecedence` for the spec's ordering, which ignores build
/// metadata (`1.0.0+a` and `1.0.0+b` have equal precedence).
///
/// # Examples
///
/// ```
/// let v = try Version.parse("1.2.3-beta.2+sha.5114f85");
/// v.major                       // 1
/// v.isPreRelease                // true
/// "\(v)"                        // "1.2.3-beta.2+sha.5114f85"
/// v < Version(major: 1, minor: 2, patch: 3)   // true
/// ```
public struct Version: Cloneable, Equatable, Hashable, Comparable, Formattable {
    public var major: UInt64
    public var minor: UInt64
    public var patch: UInt64
    /// Pre-release identifiers (`alpha`, `1` in `-alpha.1`); empty for a release.
    public var preRelease: Array[Identifier]
    /// Build metadata identifiers (`sha`, `5114f85` in `+sha.5114f85`).
    public var build: Array[String]

    /// Creates a release version with no pre-release or build metadata.
    public init(major major: UInt64, minor minor: UInt64, patch patch: UInt64) {
        self.major = major;
        self.minor = minor;
        self.patch = patch;
        self.preRelease = [];
        self.build = [];
    }

    /// Creates a version with every component given.
    public init(major major: UInt64, minor minor: UInt64, patch patch: UInt64, preRelease preRelease: Array[Identifier], build build: Array[String]) {
        self.major = major;
        self.minor = minor;
        self.patch = patch;
        self.preRelease = preRelease;
        self.build = build;
    }

    /// Parses a strict SemVer 2.0.0 string such as `1.2.3-alpha.1+build.5`.
    ///
    /// # Errors
    ///
    /// Throws `SemverError` for anything the spec rejects: missing or extra
    /// core components, leading zeros in numbers, empty identifiers, or
    /// characters outside `[0-9A-Za-z-]`. Surrounding whitespace and a `v`
    /// prefix are rejected too; trim them first if your input has them.
    public static func parse(text: &StringSlice) -> Version throws SemverError {
        parseVersion(text)
    }

    /// True when the version has pre-release identifiers.
    public var isPreRelease: Bool { not self.preRelease.isEmpty }

    /// The next major release: `1.4.2-rc.1` becomes `2.0.0`.
    public func nextMajor() -> Version {
        Version(major: self.major + 1, minor: 0, patch: 0)
    }

    /// The next minor release: `1.4.2` becomes `1.5.0`.
    public func nextMinor() -> Version {
        Version(major: self.major, minor: self.minor + 1, patch: 0)
    }

    /// The next patch release: `1.4.2` becomes `1.4.3`. A pre-release
    /// moves to its own release instead: `1.4.2-rc.1` becomes `1.4.2`.
    public func nextPatch() -> Version {
        if self.isPreRelease {
            return Version(major: self.major, minor: self.minor, patch: self.patch)
        }
        Version(major: self.major, minor: self.minor, patch: self.patch + 1)
    }

    /// Orders by SemVer 2.0.0 precedence (§11), ignoring build metadata.
    public func comparePrecedence(to other: Version) -> Ordering {
        self.major.compare(other.major)
            .then(self.minor.compare(other.minor))
            .then(self.patch.compare(other.patch))
            .then(comparePreRelease(self.preRelease, other.preRelease))
    }

    public func compare(other: Version) -> Ordering {
        let order = self.comparePrecedence(to: other);
        if order != Ordering.Equal {
            return order
        }
        compareBuild(self.build, other.build)
    }

    public func isEqual(to other: Version) -> Bool {
        self.compare(other) == Ordering.Equal
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        self.major.hash(into: hasher);
        self.minor.hash(into: hasher);
        self.patch.hash(into: hasher);
        for id in self.preRelease {
            id.hash(into: hasher)
        }
        // Separates the two lists so `-a+b` and `-a.b` hash differently.
        let separator: UInt64 = 0xFF;
        separator.hash(into: hasher);
        for part in self.build {
            part.hash(into: hasher)
        }
    }

    public func clone() -> Version {
        var pre: Array[Identifier] = [];
        for id in self.preRelease {
            pre.append(id.clone())
        }
        var build: Array[String] = [];
        for part in self.build {
            build.append(part.clone())
        }
        Version(major: self.major, minor: self.minor, patch: self.patch, preRelease: pre, build: build)
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append("\(self.major).\(self.minor).\(self.patch)");
        if self.isPreRelease {
            writer.append("-");
            writer.append(joinIdentifiers(self.preRelease))
        }
        if not self.build.isEmpty {
            writer.append("+");
            writer.append(joinStrings(self.build))
        }
    }
}

/// Orders build metadata lists so `Version.compare` is total. The spec
/// gives build metadata no precedence; any consistent order works, and
/// a version without build metadata sorts first.
func compareBuild(a: Array[String], b: Array[String]) -> Ordering {
    var i: Int64 = 0;
    while i < a.count and i < b.count {
        let order = a(i).compare(b(i));
        if order != Ordering.Equal {
            return order
        }
        i = i + 1
    }
    a.count.compare(b.count)
}

/// Joins strings with `.`.
func joinStrings(parts: Array[String]) -> String {
    var out = String();
    var first = true;
    for part in parts {
        if not first {
            out.append(".")
        }
        out.append(part);
        first = false
    }
    out
}
