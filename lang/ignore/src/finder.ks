// Finder: walk a tree, keeping files that match globs and aren't ignored.

module ignore

import std.files.(Directory, DirectoryWalk, Glob, GlobError, Path)
import std.streams.(IoError)

/// Why `Finder.files()` failed.
public enum FindError: Error {
    /// A `matching` pattern isn't a valid glob.
    case Pattern(GlobError)
    /// Reading the tree or an ignore file failed.
    case Io(IoError)

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        match self {
            .Pattern(e) => e.format(into: writer, options),
            .Io(e) => e.format(into: writer, options)
        }
    }
}

/// Finds the files under a directory that match glob patterns, skipping
/// ignored and hidden paths without walking into them.
///
/// Every path is matched relative to the root, `/`-separated. By default a
/// finder keeps every file, skips names starting with `.`, reads no ignore
/// files and doesn't follow symbolic links.
///
/// # Examples
///
/// ```
/// let sources = try Finder(in: "pkg")
///     .matching("**/*.ks")
///     .ignoring(rules: "target/")
///     .readingIgnoreFiles(named: ".gitignore")
///     .files();
/// ```
public struct Finder: Cloneable {
    var root: Path
    var patterns: Array[String]
    var rules: Ignore
    var ignoreFiles: Array[String]
    var hidden: Bool
    var followLinks: Bool
    var maxDepth: Int64

    /// A finder for the tree under `root`.
    public init(in root: Path) {
        self.root = root;
        self.patterns = [];
        self.rules = Ignore();
        self.ignoreFiles = [];
        self.hidden = false;
        self.followLinks = false;
        self.maxDepth = Int64.maxValue
    }

    /// Keeps only files matching `pattern` (or any earlier `matching`
    /// pattern). With none, every file is kept.
    public consuming func matching(pattern: &StringSlice) -> Finder {
        self.patterns.append(pattern.toOwned());
        self
    }

    /// Adds gitignore-style rules (one per line), relative to the root.
    public consuming func ignoring(rules text: &StringSlice) -> Finder {
        self.rules.add(rules: text);
        self
    }

    /// Reads ignore files called `name` (such as `.gitignore`) in every
    /// directory walked, each applying below its own directory.
    public consuming func readingIgnoreFiles(named name: &StringSlice) -> Finder {
        self.ignoreFiles.append(name.toOwned());
        self
    }

    /// Walks into and keeps names starting with `.` too.
    public consuming func includingHidden() -> Finder {
        self.hidden = true;
        self
    }

    /// Follows symbolic links, entering each directory at most once.
    public consuming func followingLinks() -> Finder {
        self.followLinks = true;
        self
    }

    /// Doesn't look more than `max` levels below the root: 1 is the
    /// root's own files.
    public consuming func maximumDepth(max: Int64) -> Finder {
        self.maxDepth = max;
        self
    }

    /// The matching files, in name order, depth first, each joined onto
    /// the root.
    public func files() -> Array[Path] throws FindError {
        var globs = Array[Glob]();
        for pattern in self.patterns {
            match Glob(pattern) {
                .Ok(g) => globs.append(g),
                .Err(e) => throw FindError.Pattern(e)
            }
        }
        var rules = self.rules.clone();
        try self.readIgnoreFiles(rules, self.root, "");
        var walk = Directory.walk(self.root).minimumDepth(1).maximumDepth(self.maxDepth).inNameOrder();
        if self.followLinks {
            walk = walk.followingLinks()
        }
        var found = Array[Path]();
        while let some item = walk.next() {
            let entry = match item { .Ok(e) => e, .Err(e) => throw FindError.Io(e) };
            let relative = (entry.path.relative(to: self.root) ?? entry.path.clone()).string;
            let ignored = (not self.hidden and entry.name.starts(with: "."))
                or rules.check(relative, isDirectory: entry.isDirectory) == .Ignored;
            if entry.isDirectory {
                if ignored {
                    walk.skipDirectory()
                } else {
                    try self.readIgnoreFiles(rules, entry.path, relative)
                }
            } else if not ignored and entry.isFile and matchesAny(globs, relative) {
                found.append(entry.path)
            }
        }
        .Ok(found)
    }

    /// Adds the rules from this finder's ignore files in `directory`.
    func readIgnoreFiles(mutating rules: Ignore, directory: Path, base: &StringSlice) -> () throws FindError {
        for name in self.ignoreFiles {
            match rules.add(file: directory / Path(name), in: base) {
                .Ok(_) => {},
                .Err(e) => throw FindError.Io(e)
            }
        }
        .Ok(())
    }

    public func clone() -> Finder {
        Finder(root: self.root.clone(), patterns: self.patterns.clone(), rules: self.rules.clone(), ignoreFiles: self.ignoreFiles.clone(), hidden: self.hidden, followLinks: self.followLinks, maxDepth: self.maxDepth)
    }

    init(root root: Path, patterns patterns: Array[String], rules rules: Ignore, ignoreFiles ignoreFiles: Array[String], hidden hidden: Bool, followLinks followLinks: Bool, maxDepth maxDepth: Int64) {
        self.root = root;
        self.patterns = patterns;
        self.rules = rules;
        self.ignoreFiles = ignoreFiles;
        self.hidden = hidden;
        self.followLinks = followLinks;
        self.maxDepth = maxDepth
    }
}

/// `true` if `globs` is empty or any of them matches `path`.
func matchesAny(globs: Array[Glob], path: &StringSlice) -> Bool {
    if globs.isEmpty {
        return true
    }
    for glob in globs {
        if glob.matches(text: path) {
            return true
        }
    }
    false
}
