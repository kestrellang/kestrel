// Pre-release identifiers and their SemVer 2.0.0 precedence rules.

module semver

/// One dot-separated part of a pre-release, such as `alpha` or `1` in
/// `1.0.0-alpha.1`.
///
/// Precedence follows SemVer 2.0.0 §11.4: numeric identifiers compare
/// numerically, alphanumeric ones compare by ASCII bytes, and a numeric
/// identifier always sorts before an alphanumeric one.
public enum Identifier: Cloneable, Equatable, Hashable, Comparable, Formattable {
    /// Only digits, with no leading zero (`0`, `1`, `42`).
    case Numeric(UInt64)
    /// Letters, digits and hyphens, with at least one non-digit (`alpha`, `x-1`).
    case Alphanumeric(String)

    public func clone() -> Identifier {
        match self {
            .Numeric(n) => .Numeric(n),
            .Alphanumeric(s) => .Alphanumeric(s.clone())
        }
    }

    public func isEqual(to other: Identifier) -> Bool {
        self.compare(other) == Ordering.Equal
    }

    public func compare(other: Identifier) -> Ordering {
        match (self, other) {
            (.Numeric(a), .Numeric(b)) => a.compare(b),
            (.Numeric(_), .Alphanumeric(_)) => Ordering.Less,
            (.Alphanumeric(_), .Numeric(_)) => Ordering.Greater,
            (.Alphanumeric(a), .Alphanumeric(b)) => a.compare(b)
        }
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        match self {
            .Numeric(n) => {
                let tag: UInt64 = 0;
                tag.hash(into: hasher);
                n.hash(into: hasher)
            },
            .Alphanumeric(s) => {
                let tag: UInt64 = 1;
                tag.hash(into: hasher);
                s.hash(into: hasher)
            }
        }
    }

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        match self {
            .Numeric(n) => writer.append("\(n)"),
            .Alphanumeric(s) => writer.append(s)
        }
    }
}

/// Compares two pre-release lists by SemVer 2.0.0 §11.3–11.4.
///
/// An empty list is a release and sorts after every pre-release. Otherwise
/// identifiers compare left to right, and a shorter list that is a prefix
/// of a longer one sorts first.
func comparePreRelease(a: Array[Identifier], b: Array[Identifier]) -> Ordering {
    if a.isEmpty and b.isEmpty {
        return Ordering.Equal
    }
    if a.isEmpty {
        return Ordering.Greater
    }
    if b.isEmpty {
        return Ordering.Less
    }
    compareIdentifiers(a, b)
}

/// Lexicographic comparison of two identifier lists, shorter-prefix first.
func compareIdentifiers(a: Array[Identifier], b: Array[Identifier]) -> Ordering {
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

/// Joins identifiers with `.`, as they are written in a version string.
func joinIdentifiers(ids: Array[Identifier]) -> String {
    var out = String();
    var first = true;
    for id in ids {
        if not first {
            out.append(".")
        }
        out.append("\(id)");
        first = false
    }
    out
}
