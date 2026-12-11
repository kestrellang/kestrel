// Directory.walk: a recursive, depth-first walk of a directory tree.

module std.files

import std.numeric.(Int64, UInt64)
import std.collections.(Array, Set)
import std.text.(String)
import std.core.(Bool)
import std.result.(Result, Optional)
import std.iter.(Iterator)
import std.streams.(IoError)

/// One entry found by `Directory.walk`.
public struct WalkEntry: Cloneable {
    /// The entry's path: the walk's root joined with every name below it.
    public var path: Path
    /// The entry's name within its directory. For the root, the path as
    /// given.
    public var name: String
    /// What the entry is. When the walk follows symbolic links, a link is
    /// reported as what it points to (and `isSymbolicLink` says it was a
    /// link); a broken link stays `.SymbolicLink`.
    public var kind: FileKind
    /// How far below the root the entry is: 0 for the root, 1 for its
    /// entries, and so on.
    public var depth: Int64
    /// `true` if the entry itself is a symbolic link, followed or not.
    public var isSymbolicLink: Bool

    /// `true` for a directory (or, when following links, a link to one).
    public var isDirectory: Bool { self.kind == .Directory }
    /// `true` for a regular file (or, when following links, a link to one).
    public var isFile: Bool { self.kind == .File }

    /// A copy with its own path and name.
    public func clone() -> WalkEntry {
        WalkEntry(path: self.path.clone(), name: self.name.clone(), kind: self.kind, depth: self.depth, isSymbolicLink: self.isSymbolicLink)
    }
}

/// A depth-first walk of a directory tree, made by `Directory.walk`. Each
/// item is a `Result[WalkEntry, IoError]`.
///
/// A directory comes before its contents. A directory that can't be read
/// yields one `.Err` and the walk goes on with its siblings. Configure the
/// walk with the builder methods before iterating:
///
/// ```
/// let walk = Directory.walk("src")
///     .depths(from: 1, to: 4)
///     .inNameOrder()
///     .skipping(where: { it.isDirectory and it.name.starts(with: ".") });
/// for entry in walk {
///     let entry = try entry;
///     if entry.isFile { println(entry.path) }
/// }
/// ```
///
/// To prune while iterating, call `skipDirectory()` right after `next()`
/// returns a directory: the walk then doesn't enter it.
public struct DirectoryWalk: Iterator {
    type Item = Result[WalkEntry, IoError]

    // Entries waiting to be yielded, last first. Children are pushed in
    // reverse so the walk comes out in listing (or name) order.
    var pending: Array[WalkEntry]
    // The directory yielded last, entered at the start of the next call so
    // that `skipDirectory()` can prune it first.
    var entering: Optional[WalkEntry]
    // An error to yield before anything else.
    var failure: Optional[IoError]
    // Directories already entered, as `device:inode`, so a followed link
    // can't lead the walk round a loop. Kept only when following links.
    var visited: Set[String]
    var minDepth: Int64
    var maxDepth: Int64
    var followLinks: Bool
    var byName: Bool
    var skip: escaping (WalkEntry) -> Bool

    /// A walk of `root`, yielding `root` itself first at depth 0.
    init(root: Path) {
        self.pending = [];
        self.entering = .None;
        self.failure = .None;
        self.visited = Set[String]();
        self.minDepth = 0;
        self.maxDepth = Int64.maxValue;
        self.followLinks = false;
        self.byName = false;
        self.skip = { (e) in false };
        match Metadata.ofSymbolicLink(root) {
            .Ok(m) => self.pending.append(WalkEntry(path: root.clone(), name: root.string, kind: m.kind, depth: 0, isSymbolicLink: m.isSymbolicLink)),
            .Err(e) => self.failure = .Some(e)
        }
    }

    /// Yields only entries from `min` to `max` levels below the root,
    /// inclusive, and doesn't read below `max`. `depths(from: 1, to: 1)`
    /// is the root's own entries.
    public consuming func depths(from min: Int64, to max: Int64) -> DirectoryWalk {
        self.minDepth = min;
        self.maxDepth = max;
        self
    }

    /// Yields only entries at least `min` levels below the root:
    /// `minimumDepth(1)` leaves out the root itself.
    public consuming func minimumDepth(min: Int64) -> DirectoryWalk {
        self.minDepth = min;
        self
    }

    /// Doesn't read below `max` levels under the root: `maximumDepth(1)`
    /// is the root and its own entries.
    public consuming func maximumDepth(max: Int64) -> DirectoryWalk {
        self.maxDepth = max;
        self
    }

    /// Follows symbolic links: a link to a directory is walked into, and
    /// every entry's `kind` is what its link points to. Each directory is
    /// entered at most once, so a link loop doesn't walk forever.
    /// The root is followed in any case, if it's a link.
    public consuming func followingLinks() -> DirectoryWalk {
        self.followLinks = true;
        self.resolveRoot();
        self
    }

    /// Yields each directory's entries sorted by name (byte order) rather
    /// than in the order the file system lists them.
    public consuming func inNameOrder() -> DirectoryWalk {
        self.byName = true;
        self
    }

    /// Leaves out every entry for which `predicate` is true and, for a
    /// directory, everything inside it, without reading it. The root is
    /// never skipped.
    public consuming func skipping(where predicate: escaping (WalkEntry) -> Bool) -> DirectoryWalk {
        self.skip = predicate;
        self
    }

    /// Doesn't walk into the directory `next()` just returned. Does
    /// nothing if that wasn't a directory.
    public mutating func skipDirectory() {
        self.entering = .None
    }

    /// The next entry.
    public mutating func next() -> Optional[Result[WalkEntry, IoError]] {
        loop {
            if let some error = self.failure {
                self.failure = .None;
                return .Some(.Err(error))
            }
            if let some directory = self.entering {
                self.entering = .None;
                self.enter(directory);
                continue
            }
            guard let some entry = self.pending.popLast() else { return .None };
            if entry.isDirectory and entry.depth < self.maxDepth {
                self.entering = .Some(entry.clone())
            }
            if entry.depth >= self.minDepth {
                return .Some(.Ok(entry))
            }
        }
    }

    /// Reads `directory` and queues its entries, unless following links
    /// has already brought the walk here.
    mutating func enter(directory: WalkEntry) {
        if self.followLinks and not self.markVisited(directory.path) {
            return
        }
        var children = Array[WalkEntry]();
        match Directory.entries(directory.path) {
            .Ok(entries) => {
                for item in entries {
                    match item {
                        .Ok(e) => {
                            let child = self.walkEntry(e, directory.depth + 1);
                            if not (self.skip)(child) {
                                children.append(child)
                            }
                        },
                        .Err(error) => self.failure = .Some(error)
                    }
                }
            },
            .Err(error) => {
                self.failure = .Some(error);
                return
            }
        }
        if self.byName {
            children.sort(by: { (a, b) in a.name < b.name })
        }
        // Push last first, so the first child pops first.
        var i = children.count - 1;
        while i >= 0 {
            self.pending.append(unsafe children(unchecked: i).clone());
            i = i - 1
        }
    }

    /// A walk entry for a listed `entry`, resolving a link's kind when
    /// following links.
    func walkEntry(entry: DirectoryEntry, depth: Int64) -> WalkEntry {
        let isLink = entry.kind == .SymbolicLink;
        var kind = entry.kind;
        if isLink and self.followLinks {
            if let .Ok(m) = Metadata.of(entry.path) {
                kind = m.kind
            }
        }
        WalkEntry(path: entry.path.clone(), name: entry.name.clone(), kind: kind, depth: depth, isSymbolicLink: isLink)
    }

    /// Resolves the root's kind through a link, once following is on.
    mutating func resolveRoot() {
        guard let some root = self.pending.popLast() else { return };
        var resolved = root.clone();
        if root.isSymbolicLink {
            if let .Ok(m) = Metadata.of(root.path) {
                resolved.kind = m.kind
            }
        }
        self.pending.append(resolved)
    }

    /// Records `path`'s directory as entered. `false` if it already was.
    mutating func markVisited(path: Path) -> Bool {
        guard let .Ok(m) = Metadata.of(path) else { return true };
        let key = "\(m.device):\(m.inode)";
        if self.visited.contains(key) {
            return false
        }
        self.visited.insert(key);
        true
    }
}

extend Directory {
    /// Walks the tree under `root`, depth first: `root` itself (at depth
    /// 0), then each entry, each directory followed by its contents.
    /// Symbolic links aren't followed unless you ask with
    /// `followingLinks()`. See `DirectoryWalk` for the other options.
    ///
    /// # Examples
    ///
    /// ```
    /// for entry in Directory.walk("src").minimumDepth(1) {
    ///     let entry = try entry;
    ///     if entry.isFile and entry.path.extension == .Some("ks") {
    ///         println(entry.path)
    ///     }
    /// }
    /// ```
    public static func walk(root: Path) -> DirectoryWalk {
        DirectoryWalk(root)
    }
}
