// Ignore: gitignore-style rules, from one or many ignore files.

module ignore

import std.files.(Glob, Path)
import std.streams.(IoError, IoErrorKind)

/// What the rules say about one path.
public enum Verdict: Equatable {
    /// A rule matched and ignores it.
    case Ignored
    /// A `!` rule matched and keeps it.
    case Included
    /// No rule matched.
    case Unmatched

    public func isEqual(to other: Verdict) -> Bool {
        match (self, other) {
            (.Ignored, .Ignored) => true,
            (.Included, .Included) => true,
            (.Unmatched, .Unmatched) => true,
            _ => false
        }
    }
}

/// A set of gitignore-style rules.
///
/// Rules follow `.gitignore`:
///
/// - Blank lines and lines starting with `#` are skipped. `\#` and `\!`
///   start a pattern with `#` or `!`.
/// - `!pattern` keeps a path an earlier rule ignored. The last rule that
///   matches wins.
/// - `pattern/` matches only directories.
/// - A pattern with a `/` at its start or middle is anchored to the
///   directory its rules came from; one without matches at any depth
///   below it.
/// - `*`, `?`, `[...]` and `**` work as in `Glob`. `{` and `}` are
///   literal, as in git.
///
/// Rules added `in` a subdirectory (a nested `.gitignore`) apply only
/// below it, and override rules added before them.
///
/// # Examples
///
/// ```
/// var rules = Ignore();
/// rules.add(rules: "target/\n*.log\n!keep.log");
/// rules.isIgnored("target/debug/app", isDirectory: false)   // true
/// rules.isIgnored("logs/keep.log", isDirectory: false)      // false
/// ```
public struct Ignore: Cloneable {
    var rules: Array[IgnoreRule]

    /// No rules: nothing is ignored.
    public init() {
        self.rules = []
    }

    /// Adds every rule in `text`, one per line, as if read from an ignore
    /// file in the directory `base` (relative, `/`-separated; empty for the
    /// top). Lines that aren't valid patterns are skipped, as git does.
    public mutating func add(rules text: &StringSlice, in base: &StringSlice = "") {
        for line in text.lines {
            if let some rule = IgnoreRule.parse(line, base) {
                self.rules.append(rule)
            }
        }
    }

    /// Adds the rules in the file `path`, as if it sat in `base`. A
    /// missing file adds nothing and isn't an error.
    public mutating func add(file path: Path, in base: &StringSlice = "") -> Result[(), IoError] {
        match File.readText(path) {
            .Ok(text) => self.add(rules: text, in: base),
            .Err(e) => if e.kind != IoErrorKind.NotFound { return .Err(e) }
        }
        .Ok(())
    }

    /// `true` if no rules have been added.
    public var isEmpty: Bool { self.rules.isEmpty }

    /// What the last matching rule says about `path` itself, relative and
    /// `/`-separated, without looking at its parent directories.
    public func check(path: &StringSlice, isDirectory isDirectory: Bool) -> Verdict {
        var i = self.rules.count - 1;
        while i >= 0 {
            let rule = unsafe self.rules(unchecked: i);
            i = i - 1;
            if rule.matches(path, isDirectory) {
                return if rule.negated { .Included } else { .Ignored }
            }
        }
        .Unmatched
    }

    /// `true` if `path` (relative, `/`-separated) is ignored: either by a
    /// rule of its own, or because a directory above it is. As in git, a
    /// `!` rule can't bring back a path whose directory is ignored.
    public func isIgnored(path: &StringSlice, isDirectory isDirectory: Bool) -> Bool {
        let bytes = path.toBytes();
        var i: Int64 = 0;
        while i < bytes.count {
            if unsafe bytes(unchecked: i) == 47 and i > 0 {
                let parent = String(fromUtf8Lossy: bytes(0..<i));
                if self.check(parent, isDirectory: true) == .Ignored {
                    return true
                }
            }
            i = i + 1
        }
        self.check(path, isDirectory: isDirectory) == .Ignored
    }

    public func clone() -> Ignore {
        Ignore(rules: self.rules.clone())
    }

    init(rules rules: Array[IgnoreRule]) {
        self.rules = rules
    }
}

/// One parsed ignore line.
struct IgnoreRule: Cloneable {
    var glob: Glob
    // The directory the rule came from, with a trailing `/`; empty for the top.
    var base: String
    var negated: Bool
    var directoryOnly: Bool

    public func clone() -> IgnoreRule {
        IgnoreRule(glob: self.glob.clone(), base: self.base.clone(), negated: self.negated, directoryOnly: self.directoryOnly)
    }

    /// `true` if the rule applies to `path` (relative to the top).
    func matches(path: &StringSlice, isDirectory: Bool) -> Bool {
        if self.directoryOnly and not isDirectory {
            return false
        }
        if self.base.isEmpty {
            return self.glob.matches(text: path)
        }
        if not path.starts(with: self.base) {
            return false
        }
        let rest = path.toBytes();
        self.glob.matches(bytes: rest(self.base.bytes.count..<rest.count))
    }

    /// The rule a gitignore `line` holds, or `None` for a blank line, a
    /// comment, or a pattern that doesn't compile.
    static func parse(line: &StringSlice, base: &StringSlice) -> Optional[IgnoreRule] {
        var text = trimTrailingSpaces(line);
        if text.isEmpty or text.starts(with: "#") {
            return .None
        }
        var negated = false;
        if text.starts(with: "!") {
            negated = true;
            text = text.asSlice().subslice(from: 1, to: text.bytes.count).toOwned()
        }
        var directoryOnly = false;
        if text.ends(with: "/") {
            directoryOnly = true;
            text = text.asSlice().subslice(from: 0, to: text.bytes.count - 1).toOwned()
        }
        // A `/` left at the start or in the middle anchors the pattern.
        let anchored = text.contains("/");
        if text.starts(with: "/") {
            text = text.asSlice().subslice(from: 1, to: text.bytes.count).toOwned()
        }
        if text.isEmpty {
            return .None
        }
        var pattern: String = if anchored { "" } else { "**/" };
        pattern.append(escapeBraces(text));
        var prefix = base.toOwned();
        if not prefix.isEmpty and not prefix.ends(with: "/") {
            prefix.append("/")
        }
        match Glob(pattern) {
            .Ok(glob) => .Some(IgnoreRule(glob: glob, base: prefix, negated: negated, directoryOnly: directoryOnly)),
            .Err(_) => .None
        }
    }
}

/// `line` without trailing spaces (unless escaped with `\`) or a `\r`.
func trimTrailingSpaces(line: &StringSlice) -> String {
    let bytes = line.toBytes();
    var end = bytes.count;
    if end > 0 and unsafe bytes(unchecked: end - 1) == 13 {
        end = end - 1
    }
    while end > 0 and unsafe bytes(unchecked: end - 1) == 32 {
        if end > 1 and unsafe bytes(unchecked: end - 2) == 92 {
            break
        }
        end = end - 1
    }
    String(fromUtf8Lossy: bytes(0..<end))
}

/// Escapes `{` and `}`, which gitignore treats as literal but `Glob`
/// treats as alternation.
func escapeBraces(text: &StringSlice) -> String {
    var out = String();
    var escaped = false;
    for c in text.chars {
        if (c == '{' or c == '}') and not escaped {
            out.append("\\")
        }
        escaped = c == '\\' and not escaped;
        out.append(char: c)
    }
    out
}
