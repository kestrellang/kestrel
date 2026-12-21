// Glob patterns: `*`, `**`, `?`, `[a-z]`, `{a,b}`, matched against paths.

module std.files

import std.numeric.(Int64, UInt8)
import std.collections.(Array, Slice)
import std.text.(String, Formatter, Formattable, FormatOptions)
import std.core.(Bool, Error, Cloneable)
import std.result.(Result, Optional)
import std.streams.(IoError)

/// A compiled glob pattern, such as `src/**/*.ks`.
///
/// Patterns match whole paths, `/`-separated:
///
/// | Syntax | Matches |
/// |---|---|
/// | `*` | any run of characters except `/` |
/// | `?` | one character except `/` |
/// | `**` | as a whole component, any number of components: `**/x`, `a/**/x`, `a/**` |
/// | `[abc]`, `[a-z]` | one character in the set (never `/`) |
/// | `[!abc]`, `[^abc]` | one character not in the set (never `/`) |
/// | `{a,b,c}` | any of the alternatives, which may nest and hold patterns |
/// | `\x` | `x` itself, for any metacharacter |
///
/// `**` next to other characters in a component (`a**b`) is a plain `*`.
/// `*` and `?` match a leading `.`, so `*` matches hidden files too. A
/// path's leading `./` is ignored.
///
/// # Examples
///
/// ```
/// let sources = try Glob("src/**/*.{ks,c}");
/// sources.matches("src/main.ks")           // true
/// sources.matches("src/a/b/shim.c")        // true
/// sources.matches("tests/main.ks")         // false
/// for path in try sources.paths(in: ".") { println(path) }
/// ```
public struct Glob: Cloneable, Formattable {
    /// The pattern as written.
    public var pattern: String
    // One program per brace alternative; the glob matches if any does.
    var programs: Array[GlobProgram]

    /// @name From Pattern
    /// Compiles `pattern`, or says why it isn't a valid glob.
    public init(pattern: &StringSlice) throws GlobError {
        self.pattern = pattern.toOwned();
        self.programs = [];
        let chars = scalarsOf(pattern.toBytes().asSlice());
        for alternative in try expandBraces(chars, pattern) {
            self.programs.append(try compileGlob(alternative, pattern))
        }
    }

    // The memberwise init, for `init(pattern:)` and `clone()`.
    init(pattern pattern: String, programs programs: Array[GlobProgram]) {
        self.pattern = pattern;
        self.programs = programs
    }

    /// `true` if `path` matches the whole pattern.
    public func matches(path: Path) -> Bool {
        self.matches(bytes: path.data.asSlice())
    }

    /// `true` if the `/`-separated `text` matches the whole pattern.
    public func matches(text text: &StringSlice) -> Bool {
        self.matches(bytes: text.toBytes().asSlice())
    }

    /// `true` if the path `bytes` match the whole pattern.
    public func matches(bytes bytes: &Slice[UInt8]) -> Bool {
        let text = scalarsOf(withoutDotSlash(bytes));
        for program in self.programs {
            if program.matches(text.asSlice()) {
                return true
            }
        }
        false
    }

    /// The leading components that hold no metacharacter, not counting the
    /// last: `src/lib` for `src/lib/**/*.ks`, the empty path for `*.ks`.
    /// Every match lies under it, so a search can start walking there.
    public var literalPrefix: Path {
        let bytes = self.pattern.toBytes();
        var end: Int64 = 0;
        var i: Int64 = 0;
        while i < bytes.count {
            let b = unsafe bytes(unchecked: i);
            if isGlobMeta(b) {
                break
            }
            if b == 47 {
                end = i
            }
            i = i + 1
        }
        Path(bytes: bytes(0..<end).toOwned())
    }

    /// The most components a match can have, or `None` when a `**` lets it
    /// have any number.
    public var maximumComponents: Optional[Int64] {
        var most: Int64 = 0;
        for program in self.programs {
            guard let some n = program.maximumComponents() else { return .None };
            if n > most { most = n }
        }
        .Some(most)
    }

    /// The paths under `root` that match, sorted, each joined onto `root`.
    /// The pattern is matched against the path below `root`, so
    /// `Glob("**/*.ks").paths(in: "src")` finds `src/a.ks` and
    /// `src/b/c.ks`. Directories match too. Walks only the pattern's
    /// `literalPrefix`, and no deeper than its `maximumComponents`; doesn't
    /// follow symbolic links.
    public func paths(in root: Path) -> Result[Array[Path], IoError] {
        let prefix = self.literalPrefix;
        let start = if prefix.isEmpty { root.clone() } else { root / prefix };
        if not start.exists() {
            return .Ok([])
        }
        var walk = Directory.walk(start).minimumDepth(1).inNameOrder();
        if let some most = self.maximumComponents {
            walk = walk.maximumDepth(most - prefix.components().count)
        }
        var found = Array[Path]();
        for item in walk {
            let entry = try item;
            let relative = entry.path.relative(to: root) ?? entry.path.clone();
            if self.matches(relative) {
                found.append(entry.path)
            }
        }
        .Ok(found)
    }

    /// A copy with its own buffers.
    public func clone() -> Glob {
        Glob(pattern: self.pattern.clone(), programs: self.programs.clone())
    }

    /// The pattern as written.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.pattern, options)
    }
}

/// Several globs matched together.
///
/// # Examples
///
/// ```
/// let set = try GlobSet(["*.ks", "docs/**"]);
/// set.matches("main.ks")                   // true
/// set.matchingIndices("docs/a.ks")         // [1]: `*` doesn't cross `/`
/// ```
public struct GlobSet: Cloneable {
    /// The globs, in the order given.
    public var globs: Array[Glob]

    /// @name From Patterns
    /// Compiles every pattern, or fails on the first that isn't valid.
    public init(patterns: Array[String]) throws GlobError {
        self.globs = [];
        for pattern in patterns {
            self.globs.append(try Glob(pattern))
        }
    }

    // The memberwise init.
    init(globs globs: Array[Glob]) {
        self.globs = globs
    }

    /// `true` if any glob matches `path`.
    public func matches(path: Path) -> Bool {
        for glob in self.globs {
            if glob.matches(path) {
                return true
            }
        }
        false
    }

    /// `true` if any glob matches the `/`-separated `text`.
    public func matches(text text: &StringSlice) -> Bool {
        self.matches(Path(text.toOwned()))
    }

    /// The indices of every glob that matches `path`, in order.
    public func matchingIndices(path: Path) -> Array[Int64] {
        var indices = Array[Int64]();
        var i: Int64 = 0;
        for glob in self.globs {
            if glob.matches(path) {
                indices.append(i)
            }
            i = i + 1
        }
        indices
    }

    /// A copy with its own buffers.
    public func clone() -> GlobSet {
        GlobSet(globs: self.globs.clone())
    }
}

/// Why a glob pattern was rejected: the pattern and a short, lowercase
/// reason, formatted as `invalid glob "a[b": unclosed character class`.
public struct GlobError: Error, Cloneable {
    /// The pattern as written.
    public var pattern: String
    /// What's wrong with it.
    public var reason: String

    /// A copy with its own strings.
    public func clone() -> GlobError {
        GlobError(pattern: self.pattern.clone(), reason: self.reason.clone())
    }

    /// `invalid glob "<pattern>": <reason>`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append("invalid glob \"\(self.pattern)\": \(self.reason)")
    }
}

// ============================================================================
// COMPILED FORM
// ============================================================================

/// One step of a compiled glob. The matcher runs the tokens as an NFA over
/// the path's characters (Unicode scalars), so matching is linear in the
/// path for each token, with no backtracking.
enum GlobToken {
    /// This character.
    case Literal(Int64)
    /// Any one character but `/`.
    case AnyChar
    /// Any run of characters but `/`.
    case Star
    /// Any run of characters, `/` included.
    case AnyRecursive
    /// Either the next token or, skipping, the token `n` ahead (`n` counts
    /// this one). Consumes nothing.
    case Skip(Int64)
    /// One character (not `/`) in `classes(index)`.
    case Class(Int64)
}

/// A bracket expression: inclusive scalar ranges, as flat `lo, hi` pairs.
struct GlobClass: Cloneable {
    var ranges: Array[Int64]
    var negated: Bool

    func contains(c: Int64) -> Bool {
        var found = false;
        var i: Int64 = 0;
        while i + 1 < self.ranges.count {
            if c >= unsafe self.ranges(unchecked: i) and c <= unsafe self.ranges(unchecked: i + 1) {
                found = true;
                break
            }
            i = i + 2
        }
        found != self.negated
    }

    func clone() -> GlobClass {
        GlobClass(ranges: self.ranges.clone(), negated: self.negated)
    }
}

/// One brace alternative of a glob, compiled.
struct GlobProgram: Cloneable {
    var tokens: Array[GlobToken]
    var classes: Array[GlobClass]

    func clone() -> GlobProgram {
        GlobProgram(tokens: self.tokens.clone(), classes: self.classes.clone())
    }

    /// Runs the NFA over `text`: `active(t)` is true while token `t` could
    /// match the next character; the text matches if the end state is
    /// reached.
    func matches(text: &Slice[Int64]) -> Bool {
        let n = self.tokens.count;
        var active = Array[Bool](repeating: false, count: n + 1);
        self.activate(active, 0);
        for c in text {
            var next = Array[Bool](repeating: false, count: n + 1);
            var any = false;
            var t: Int64 = 0;
            while t < n {
                if unsafe active(unchecked: t) {
                    let step = self.step(t, c);
                    if step >= 0 {
                        self.activate(next, step);
                        any = true
                    }
                }
                t = t + 1
            }
            if not any {
                return false
            }
            active = next
        }
        unsafe active(unchecked: n)
    }

    /// Where token `t` goes on character `c`: the same or next token, or -1
    /// if it can't take `c`.
    func step(t: Int64, c: Int64) -> Int64 {
        match unsafe self.tokens(unchecked: t) {
            .Literal(x) => if c == x { t + 1 } else { -1 },
            .AnyChar => if c != 47 { t + 1 } else { -1 },
            .Class(k) => if c != 47 and unsafe self.classes(unchecked: k).contains(c) { t + 1 } else { -1 },
            .Star => if c != 47 { t } else { -1 },
            .AnyRecursive => t,
            .Skip(_) => -1
        }
    }

    /// Marks `t` active, and everything reachable from it without
    /// consuming a character.
    func activate(mutating active: Array[Bool], t: Int64) {
        if unsafe active(unchecked: t) {
            return
        }
        active(t) = true;
        if t == self.tokens.count {
            return
        }
        match unsafe self.tokens(unchecked: t) {
            .Star => self.activate(active, t + 1),
            .AnyRecursive => self.activate(active, t + 1),
            .Skip(n) => {
                self.activate(active, t + 1);
                self.activate(active, t + n)
            },
            _ => {}
        }
    }

    /// The number of components a match has at most, or `None` if a `**`
    /// makes it unbounded.
    func maximumComponents() -> Optional[Int64] {
        var count: Int64 = 1;
        for token in self.tokens {
            match token {
                .AnyRecursive => return .None,
                .Literal(c) => if c == 47 { count = count + 1 },
                _ => {}
            }
        }
        .Some(count)
    }
}

// ============================================================================
// COMPILING
// ============================================================================

/// `true` for a byte that makes a component a pattern rather than a name.
func isGlobMeta(b: UInt8) -> Bool {
    b == 42 or b == 63 or b == 91 or b == 123 or b == 92   // * ? [ { \
}

/// Compiles one brace-free alternative.
func compileGlob(chars: Array[Int64], source: &StringSlice) -> GlobProgram throws GlobError {
    var tokens = Array[GlobToken]();
    var classes = Array[GlobClass]();
    let n = chars.count;
    var i: Int64 = 0;
    while i < n {
        let c = unsafe chars(unchecked: i);
        if c == 92 {                                          // \x
            if i + 1 >= n {
                throw globError(source, "trailing backslash")
            }
            tokens.append(.Literal(unsafe chars(unchecked: i + 1)));
            i = i + 2
        } else if c == 63 {                                   // ?
            tokens.append(.AnyChar);
            i = i + 1
        } else if c == 91 {                                   // [...]
            let (class, end) = try compileClass(chars, i, source);
            tokens.append(.Class(classes.count));
            classes.append(class);
            i = end + 1
        } else if c == 42 {                                   // * or **
            var stars = i;
            while stars < n and unsafe chars(unchecked: stars) == 42 {
                stars = stars + 1
            }
            let startsComponent = i == 0 or unsafe chars(unchecked: i - 1) == 47;
            let endsComponent = stars == n or unsafe chars(unchecked: stars) == 47;
            if stars - i < 2 or not startsComponent or not endsComponent {
                tokens.append(.Star);
                i = stars
            } else if stars == n {
                // `**` or `a/**`: everything from here on.
                tokens.append(.AnyRecursive);
                i = stars
            } else {
                // `**/` or `a/**/`: zero or more whole components.
                tokens.append(.Skip(3));
                tokens.append(.AnyRecursive);
                tokens.append(.Literal(47));
                i = stars + 1
            }
        } else {
            tokens.append(.Literal(c));
            i = i + 1
        }
    }
    GlobProgram(tokens: tokens, classes: classes)
}

/// Compiles the bracket expression opening at `start`. Returns it and the
/// index of its closing `]`.
func compileClass(chars: &Slice[Int64], start: Int64, source: &StringSlice) -> (GlobClass, Int64) throws GlobError {
    let n = chars.count;
    var i = start + 1;
    var negated = false;
    if i < n and (unsafe chars(unchecked: i) == 33 or unsafe chars(unchecked: i) == 94) {   // ! ^
        negated = true;
        i = i + 1
    }
    var ranges = Array[Int64]();
    var first = true;
    loop {
        if i >= n {
            throw globError(source, "unclosed character class")
        }
        var c = unsafe chars(unchecked: i);
        // A `]` first in the class is a literal one.
        if c == 93 and not first {
            break
        }
        first = false;
        if c == 92 {
            if i + 1 >= n {
                throw globError(source, "trailing backslash")
            }
            i = i + 1;
            c = unsafe chars(unchecked: i)
        }
        var hi = c;
        if i + 2 < n and unsafe chars(unchecked: i + 1) == 45 and unsafe chars(unchecked: i + 2) != 93 {   // a-z
            hi = unsafe chars(unchecked: i + 2);
            if hi < c {
                throw globError(source, "range out of order in character class")
            }
            i = i + 2
        }
        ranges.append(c);
        ranges.append(hi);
        i = i + 1
    }
    (GlobClass(ranges: ranges, negated: negated), i)
}

/// Expands `{a,b}` alternatives, nested or not, into brace-free patterns.
func expandBraces(chars: Array[Int64], source: &StringSlice) -> Array[Array[Int64]] throws GlobError {
    let n = chars.count;
    // Find the first top-level `{`, stepping over escapes and classes.
    var open: Int64 = -1;
    var i: Int64 = 0;
    while i < n {
        let c = unsafe chars(unchecked: i);
        if c == 92 {
            i = i + 2;
            continue
        }
        if c == 91 {
            let (_, end) = try compileClass(chars.asSlice(), i, source);
            i = end + 1;
            continue
        }
        if c == 125 {
            throw globError(source, "unopened alternation")
        }
        if c == 123 {
            open = i;
            break
        }
        i = i + 1
    }
    if open < 0 {
        // `chars` is borrowed: an array literal doesn't clone it yet.
        return .Ok([chars.clone()])
    }
    // Split its contents on top-level commas, up to the matching `}`.
    var alternatives = Array[Array[Int64]]();
    var current = Array[Int64]();
    var depth: Int64 = 0;
    var close: Int64 = -1;
    i = open + 1;
    while i < n {
        let c = unsafe chars(unchecked: i);
        if c == 92 and i + 1 < n {
            current.append(c);
            current.append(unsafe chars(unchecked: i + 1));
            i = i + 2;
            continue
        }
        if c == 91 {
            let (_, end) = try compileClass(chars.asSlice(), i, source);
            current.append(contentsOf: chars(i..<(end + 1)));
            i = end + 1;
            continue
        }
        if c == 123 {
            depth = depth + 1
        } else if c == 125 {
            if depth == 0 {
                close = i;
                break
            }
            depth = depth - 1
        } else if c == 44 and depth == 0 {
            alternatives.append(current);
            current = Array[Int64]();
            i = i + 1;
            continue
        }
        current.append(c);
        i = i + 1
    }
    if close < 0 {
        throw globError(source, "unclosed alternation")
    }
    alternatives.append(current);
    // prefix + alternative + suffix, each expanded again for any braces
    // nested inside or following.
    var result = Array[Array[Int64]]();
    for alternative in alternatives {
        var joined = chars(0..<open).toOwned();
        joined.append(contentsOf: alternative.asSlice());
        joined.append(contentsOf: chars((close + 1)..<n));
        for expanded in try expandBraces(joined, source) {
            result.append(expanded)
        }
    }
    .Ok(result)
}

func globError(source: &StringSlice, reason: &StringSlice) -> GlobError {
    GlobError(pattern: source.toOwned(), reason: reason.toOwned())
}

// ============================================================================
// TEXT
// ============================================================================

/// The Unicode scalars of UTF-8 `bytes`. A byte that isn't part of valid
/// UTF-8 becomes a negative number of its own, which only `?`, `*` and a
/// negated class can match.
func scalarsOf(bytes: &Slice[UInt8]) -> Array[Int64] {
    var out = Array[Int64]();
    let n = bytes.count;
    var i: Int64 = 0;
    while i < n {
        let b = Int64(from: unsafe bytes(unchecked: i));
        let length = if b < 128 { 1 } else if b >= 194 and b < 224 { 2 } else if b >= 224 and b < 240 { 3 } else if b >= 240 and b < 245 { 4 } else { 0 };
        var scalar = if length == 2 { b & 31 } else if length == 3 { b & 15 } else { b & 7 };
        if length == 1 {
            scalar = b
        }
        var valid = length > 0 and i + length <= n;
        var k: Int64 = 1;
        while valid and k < length {
            let next = Int64(from: unsafe bytes(unchecked: i + k));
            if next & 192 != 128 {
                valid = false
            }
            scalar = scalar * 64 + (next & 63);
            k = k + 1
        }
        if valid {
            out.append(scalar);
            i = i + length
        } else {
            out.append(-1 - b);
            i = i + 1
        }
    }
    out
}

/// `bytes` without leading `./` components.
func withoutDotSlash(bytes: &Slice[UInt8]) -> &Slice[UInt8] {
    var start: Int64 = 0;
    while start + 1 < bytes.count and unsafe bytes(unchecked: start) == 46 and unsafe bytes(unchecked: start + 1) == 47 {
        start = start + 2;
        while start < bytes.count and unsafe bytes(unchecked: start) == 47 {
            start = start + 1
        }
    }
    bytes(start..<bytes.count)
}
