// Finding the package (and workspace) a command runs in.
//
// flock looks for flock.toml in the current directory and its parents, so
// `flock build` works from any subdirectory. A package listed in the
// `[workspace] members` of a flock.toml further up belongs to that
// workspace: the workspace shares one flock.lock and one target/ directory.

module flock.context

import flock.error.(FlockError)
import flock.source.(ResolvedPackage, joinPath)
import flock.manifest.(Manifest, readManifest)
import flock.store.(StoreSet)
import flock.lock.(LockFile)

/// The package a command acts on, and where its shared files live.
public struct Project: Cloneable {
    public var package: ResolvedPackage
    /// The directory holding flock.lock and target/: the workspace root
    /// when the package is a member of one, else the package's own.
    public var lockDir: String

    public init(package package: ResolvedPackage, lockDir lockDir: String) {
        self.package = package;
        self.lockDir = lockDir;
    }

    public func clone() -> Project {
        Project(package: self.package.clone(), lockDir: self.lockDir.clone())
    }

    public var rootDir: String { self.package.rootDir.clone() }
    public var manifest: Manifest { self.package.manifest.clone() }
    public var lockPath: String { joinPath(base: self.lockDir, rel: "flock.lock") }
    /// `<lockDir>/target/flock`, where flock keeps what it builds.
    public var targetDir: String { joinPath(base: self.lockDir, rel: "target/flock") }

    public func lock() -> LockFile throws FlockError { LockFile.read(self.lockPath) }

    public func stores() -> StoreSet throws FlockError { StoreSet.load(projectUrl: self.package.manifest.registryUrl.clone()) }
}

/// What the current directory is part of.
public enum Location: Cloneable {
    /// A package, possibly a workspace member.
    case Package(Project)
    /// A workspace root with no package of its own; payload is the root
    /// directory and its member packages.
    case Workspace(String, Array[Project])

    public func clone() -> Location {
        match self {
            .Package(p) => .Package(p.clone()),
            .Workspace(d, m) => .Workspace(d.clone(), m.clone())
        }
    }
}

/// The current directory as a string.
public func currentDir() -> String {
    Environment.currentDirectory().map({ it.string }) ?? "."
}

/// Finds what `start` is part of.
///
/// # Errors
///
/// `ManifestNotFound` when no flock.toml is in `start` or above it.
public func locate(start: String) -> Location throws FlockError {
    guard let some dir = findManifestDir(start) else {
        throw FlockError.ManifestNotFound("no flock.toml in \(start) or any parent directory")
    }
    let manifest = try readManifest(dir);
    if manifest.isVirtual {
        return .Ok(.Workspace(dir.clone(), try members(dir, manifest)))
    }
    let package = ResolvedPackage(name: manifest.package.name.clone(), version: manifest.package.version.clone(), rootDir: dir.clone(), manifest: manifest);
    .Ok(.Package(Project(package: package, lockDir: workspaceRootOf(dir) ?? dir.clone())))
}

/// The package at `dir` (no searching upward), for `flock install <path>`.
public func projectAt(dir: String) -> Project throws FlockError {
    let manifest = try readManifest(dir);
    if manifest.isVirtual {
        throw FlockError.ManifestParse("\(dir) is a workspace root, not a package")
    }
    let package = ResolvedPackage(name: manifest.package.name.clone(), version: manifest.package.version.clone(), rootDir: dir.clone(), manifest: manifest);
    .Ok(Project(package: package, lockDir: workspaceRootOf(dir) ?? dir.clone()))
}

/// The projects a location covers: the package, or every workspace member.
public func projectsOf(location: Location) -> Array[Project] {
    match location {
        .Package(p) => [p.clone()],
        .Workspace(_, m) => m.clone()
    }
}

/// The members of the workspace rooted at `dir`.
public func members(dir: String, manifest: Manifest) -> Array[Project] throws FlockError {
    var result = Array[Project]();
    for rel in manifest.workspaceMembers {
        let memberDir = Path(joinPath(base: dir, rel: rel)).normalized().string;
        let m = try readManifest(memberDir);
        let package = ResolvedPackage(name: m.package.name.clone(), version: m.package.version.clone(), rootDir: memberDir, manifest: m);
        result.append(Project(package: package, lockDir: dir.clone()));
    }
    .Ok(result)
}

/// The nearest directory at or above `start` holding a flock.toml.
func findManifestDir(start: String) -> String? {
    var dir = Path(start).normalized();
    loop {
        if Path(joinPath(base: dir.string, rel: "flock.toml")).exists() { return .Some(dir.string) }
        guard let some parent = dir.parent else { return null }
        if parent.string == dir.string or parent.isEmpty { return null }
        dir = parent
    }
}

/// The root of a workspace that lists `dir` as a member, if any.
func workspaceRootOf(dir: String) -> String? {
    let target = Path(dir).normalized().string;
    var current = Path(dir).normalized().parent;
    while let some candidate = current {
        if candidate.isEmpty { return null }
        let manifestPath = joinPath(base: candidate.string, rel: "flock.toml");
        if Path(manifestPath).exists() {
            if let .Ok(m) = readManifest(candidate.string) {
                for rel in m.workspaceMembers {
                    if Path(joinPath(base: candidate.string, rel: rel)).normalized().string == target {
                        return .Some(candidate.string)
                    }
                }
            }
        }
        let next = candidate.parent;
        if let some n = next {
            if n.string == candidate.string { return null }
        }
        current = next
    }
    null
}

/// True when prompts can be shown: standard input and output are terminals.
public func isInteractive() -> Bool {
    StandardInput().isTerminal and StandardOutput().isTerminal
}
