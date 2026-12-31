// Dependency resolution: from a root manifest to every package a build
// needs, in dependency order.
//
// Each package appears once. A registry dependency keeps the version in
// flock.lock while that version still satisfies every requirement on it;
// otherwise the newest version that does is chosen from the first store
// that has the package (or the store the dependency names). A second
// requirement that the chosen version doesn't satisfy is an error naming
// both requirers, never a silent pick.

module flock.graph

import flock.error.(FlockError)
import flock.source.(ResolvedPackage, joinPath)
import flock.dependency.(Dependency, DependencySpec)
import flock.manifest.(Manifest, BuildConfig, BinDecl, readManifest)
import flock.store.(Store, StoreSet, VersionEntry)
import flock.lock.(LockFile, LockEntry)
import flock.cache.(fetchPackage)
import flock.registry.(splitPackageName)
import semver.(Version, VersionReq)
import clutch.output.(status)
import flock.compiler.(compilerVersion, compilerSatisfies)

// ============================================================================
// DEPENDENCY NODE
// ============================================================================

/// One package in a resolved graph.
public struct DepNode: Cloneable {
    /// How dependents name it: `org/pkg` for registry packages, the
    /// manifest key for path packages, the package name for the root.
    public var key: String
    /// The name in its own `[package]`.
    public var name: String
    public var version: Version
    public var rootDir: String
    /// Source directory relative to rootDir (e.g. "src").
    public var sourceDir: String
    /// The keys of the packages it depends on.
    public var depKeys: Array[String]
    public var build: BuildConfig
    /// `[[bin]]` declarations, so a package's own bin entries can be kept
    /// out of a dependent's build.
    public var bins: Array[BinDecl]
    public var manifest: Manifest
    public var isRoot: Bool
    /// For registry packages: the store it came from and its checksum.
    public var store: String?
    public var checksum: String?

    public init(key key: String, package package: ResolvedPackage, depKeys depKeys: Array[String], isRoot isRoot: Bool) {
        self.key = key;
        self.name = package.name.clone();
        self.version = package.version.clone();
        self.rootDir = package.rootDir.clone();
        self.sourceDir = package.manifest.package.source.clone();
        self.depKeys = depKeys;
        self.build = package.manifest.build.clone();
        self.bins = package.manifest.bins.clone();
        self.manifest = package.manifest.clone();
        self.isRoot = isRoot;
        self.store = null;
        self.checksum = null;
    }

    public func clone() -> DepNode {
        var n = DepNode(key: self.key.clone(), package: ResolvedPackage(name: self.name.clone(), version: self.version.clone(), rootDir: self.rootDir.clone(), manifest: self.manifest.clone()), depKeys: self.depKeys.clone(), isRoot: self.isRoot);
        n.store = self.store.clone();
        n.checksum = self.checksum.clone();
        n
    }

    public var isRegistry: Bool { self.store.isSome }
}

// ============================================================================
// RESOLUTION
// ============================================================================

/// How to resolve.
public struct ResolveOptions: Cloneable {
    /// Include the root's `[dev-dependencies]` (for `flock test`).
    public var includeDev: Bool
    /// The root itself was fetched by flock install org/pkg.
    public var installingRegistryPackage: Bool
    /// Ignore the lock for every package (`flock update`).
    public var unlockAll: Bool
    /// Ignore the lock for these packages only (`flock update <pkg>`).
    public var unlock: Array[String]
    /// Never touch the network: locked, cached packages only.
    public var offline: Bool
    /// The compiler's version, for `kestrel` requirements. Null asks the
    /// compiler (`kestrel --version`).
    public var compiler: Version?

    public init() {
        self.includeDev = false;
        self.installingRegistryPackage = false;
        self.unlockAll = false;
        self.unlock = [];
        self.offline = false;
        self.compiler = null;
    }

    public func clone() -> ResolveOptions {
        var o = ResolveOptions();
        o.includeDev = self.includeDev;
        o.installingRegistryPackage = self.installingRegistryPackage;
        o.unlockAll = self.unlockAll;
        o.unlock = self.unlock.clone();
        o.offline = self.offline;
        o.compiler = self.compiler.clone();
        o
    }
}

/// A resolved graph and the lock that records it.
public struct Resolution: Cloneable {
    /// Every package, dependencies before dependents; the root is last.
    public var nodes: Array[DepNode]
    public var lock: LockFile

    public init(nodes nodes: Array[DepNode], lock lock: LockFile) {
        self.nodes = nodes;
        self.lock = lock;
    }

    public func clone() -> Resolution {
        Resolution(nodes: self.nodes.clone(), lock: self.lock.clone())
    }

    /// The node with `key`.
    public func node(key: String) -> DepNode? {
        for n in self.nodes {
            if n.key == key { return .Some(n.clone()) }
        }
        null
    }

    /// The root node.
    public var root: DepNode {
        for n in self.nodes {
            if n.isRoot { return n.clone() }
        }
        self.nodes.last.unwrap()
    }
}

/// Why a registry package was chosen: who asked first, and for what.
struct Choice: Cloneable {
    var version: Version
    var requiredBy: String
    var requirement: String

    func clone() -> Choice {
        Choice(version: self.version.clone(), requiredBy: self.requiredBy.clone(), requirement: self.requirement.clone())
    }
}

/// Resolves `root`'s dependencies. `lockDir` is where flock.lock lives, so
/// path entries are recorded relative to it.
public func resolve(root root: ResolvedPackage, stores stores: StoreSet, lock lock: LockFile, options options: ResolveOptions, lockDir lockDir: String) -> Resolution throws FlockError {
    var nodes = Array[DepNode]();
    var chosen: [String: Choice] = [:];
    // Path packages by key, so two different directories can't share one.
    var pathDirs: [String: String] = [:];
    // And by directory: manifests may key one directory differently
    // (`quill-json`, `"quill/json"`), and it must be compiled once.
    var pathKeys: [String: String] = [:];
    var queue = Array[(String, ResolvedPackage, Bool)]();
    queue.append((root.name.clone(), root.clone(), true));
    var head: Int64 = 0;
    var entries = Array[LockEntry]();
    var downloads: Int64 = 0;
    let compiler: Version? = if let some c = options.compiler { .Some(c.clone()) } else { compilerVersion() };

    while head < queue.count {
        let key = queue(head).0.clone();
        let package = queue(head).1.clone();
        let isRoot = queue(head).2;
        head = head + 1;
        try checkCompiler(package, isRoot, compiler);

        var deps = package.manifest.dependencies.clone();
        if isRoot and options.includeDev {
            for d in package.manifest.devDependencies { deps.append(d.clone()); }
        }

        var depKeys = Array[String]();
        var registryDetails: (String, String)? = null;
        for dep in deps {
            match dep.spec {
                .Path(rel) => {
                    let dir = normalize(joinPath(base: package.rootDir, rel: rel));
                    depKeys.append(pathKeys(dir) ?? dep.name);
                    if let some seen = pathDirs(dep.name) {
                        if seen != dir {
                            throw FlockError.DependencyNotFound("\(dep.name) is a path dependency in two places: \(seen) and \(dir)")
                        }
                        continue
                    }
                    pathDirs(dep.name.clone()) = dir.clone();
                    if pathKeys(dir).isSome { continue }
                    pathKeys(dir.clone()) = dep.name.clone();
                    let manifest = try readManifest(dir);
                    let resolved = ResolvedPackage(name: manifest.package.name.clone(), version: manifest.package.version.clone(), rootDir: dir.clone(), manifest: manifest);
                    let relPath = Path(dir.clone()).relative(to: Path(lockDir)).map({ it.string }) ?? dir.clone();
                    entries.append(LockEntry(name: dep.name.clone(), version: resolved.version.clone(), source: "path", store: null, checksum: null, path: .Some(relPath)));
                    queue.append((dep.name.clone(), resolved, false));
                },
                .Registry(req) => {
                    depKeys.append(dep.name.clone());
                    if let some choice = chosen(dep.name) {
                        if not req.matches(choice.version) {
                            throw FlockError.DependencyNotFound("\(dep.name): \(key) requires \(req), but \(choice.version) was chosen for \(choice.requiredBy) (which requires \(choice.requirement))")
                        }
                        continue
                    }
                    let picked = try pick(dep, req, stores, lock, options, compiler);
                    let (store, version, expected) = picked;
                    let fetched = try fetchPackage(store, dep.name, version: version, expected: expected, offline: options.offline, direct: isRoot and not options.installingRegistryPackage, compiler: compiler);
                    if fetched.downloaded {
                        status("Downloaded", "\(dep.name) \(version) (\(store.name))");
                        downloads = downloads + 1;
                    }
                    chosen(dep.name.clone()) = Choice(version: version.clone(), requiredBy: key.clone(), requirement: "\(req)");
                    let manifest = try readManifest(fetched.dir);
                    let resolved = ResolvedPackage(name: manifest.package.name.clone(), version: version.clone(), rootDir: fetched.dir.clone(), manifest: manifest);
                    entries.append(LockEntry(name: dep.name.clone(), version: version.clone(), source: "registry", store: .Some(store.name.clone()), checksum: .Some(fetched.checksum.clone()), path: null));
                    queue.append((dep.name.clone(), resolved, false));
                }
            };
        }

        var node = DepNode(key: key, package: package, depKeys: depKeys, isRoot: isRoot);
        if let some entry = findEntry(entries, node.key) {
            if entry.isRegistry {
                node.store = entry.store.clone();
                node.checksum = entry.checksum.clone();
            }
        }
        nodes.append(node);
    }

    try refuseOldNames(nodes);
    let sorted = try topologicalSort(nodes);
    .Ok(Resolution(nodes: sorted, lock: LockFile(packages: entries)))
}

/// Fails when a registry package is in the build under its old and its new
/// name: both define the same modules, which the compiler would report as
/// duplicate declarations.
func refuseOldNames(nodes: Array[DepNode]) -> () throws FlockError {
    for node in nodes {
        guard let some old = node.manifest.package.renamedFrom else { continue }
        guard let some (org, _) = splitPackageName(name: node.key) else { continue }
        let oldKey = "\(org)/\(old)";
        for user in nodes {
            if user.depKeys.contains(oldKey) {
                throw FlockError.DependencyNotFound("\(oldKey) is now \(node.key), and this build has both: \(user.key) still depends on the old name, so change it or update to a version that uses the new one")
            }
        }
    }
    .Ok(())
}

/// Picks the store, version and expected checksum for a registry dependency.
func pick(dep: Dependency, req: VersionReq, stores: StoreSet, lock: LockFile, options: ResolveOptions, compiler: Version?) -> (Store, Version, String?) throws FlockError {
    let unlocked = options.unlockAll or options.unlock.contains(dep.name);
    if not unlocked {
        if let some locked = lock.registryEntry(dep.name) {
            let storeName = dep.store ?? locked.store ?? "default";
            let storeMatches = dep.store.isNone or locked.store == dep.store;
            if req.matches(locked.version) and storeMatches {
                return .Ok((try stores.named(storeName), locked.version.clone(), locked.checksum.clone()))
            }
        }
    }
    if options.offline {
        throw FlockError.RegistryError("\(dep.name) \(req) isn't locked and --offline is set")
    }
    guard let some (store, versions) = try stores.find(dep.name, pinned: dep.store) else {
        let place = dep.store.map({ "store \(it)" }) ?? "any store";
        throw FlockError.DependencyNotFound("\(dep.name) isn't in \(place)")
    }
    // Newest first, so the first match is the best one. A version whose
    // `kestrel` requirement the compiler doesn't meet is passed over.
    var tooNew = Array[String]();
    for entry in versions {
        if not req.matches(entry.version) { continue }
        if not runsOn(entry, compiler) {
            tooNew.append("\(entry.version) needs kestrel \(entry.kestrel ?? "")");
            continue
        }
        return .Ok((store, entry.version.clone(), entry.checksum.clone()))
    }
    if let some c = compiler {
        if not tooNew.isEmpty {
            throw FlockError.IncompatibleCompiler("no version of \(dep.name) matching \(req) builds with kestrel \(c) (\(tooNew.joined(by: ", ")))")
        }
    }
    let available = versions.map { "\(it.version)" }.joined(by: ", ");
    .Err(FlockError.DependencyNotFound("no version of \(dep.name) matches \(req) (store \(store.name) has \(available))"))
}

/// Whether `entry`'s `kestrel` requirement, if the store reported one, holds
/// for `compiler`. Unknown either way counts as yes.
func runsOn(entry: VersionEntry, compiler: Version?) -> Bool {
    guard let some c = compiler else { return true }
    guard let some text = entry.kestrel else { return true }
    guard let .Ok(requirement) = VersionReq.parse(text) else { return true }
    compilerSatisfies(requirement, c)
}

/// Fails when `package` declares a `kestrel` requirement the compiler
/// doesn't meet.
func checkCompiler(package: ResolvedPackage, isRoot: Bool, compiler: Version?) -> () throws FlockError {
    guard let some c = compiler else { return .Ok(()) }
    guard let some requirement = package.manifest.package.kestrel else { return .Ok(()) }
    if compilerSatisfies(requirement, c) { return .Ok(()) }
    let who = if isRoot { "this package (\(package.name))" } else { "\(package.name) \(package.version)" };
    throw FlockError.IncompatibleCompiler("\(who) needs kestrel \(requirement), but the compiler is \(c)")
}

/// The newest version of `name` matching `req`, ignoring the lock: for
/// `flock outdated` and the package browser.
public func newestMatching(versions: Array[VersionEntry], req: VersionReq) -> Version? {
    for entry in versions {
        if req.matches(entry.version) { return .Some(entry.version.clone()) }
    }
    null
}

func findEntry(entries: Array[LockEntry], key: String) -> LockEntry? {
    for e in entries {
        if e.name == key { return .Some(e.clone()) }
    }
    null
}

/// `path` with `.` and `..` folded away, so one directory has one spelling.
func normalize(path: String) -> String {
    Path(path).normalized().string
}

// ============================================================================
// TOPOLOGICAL SORT
// ============================================================================

/// `nodes` with every package after the packages it depends on.
///
/// # Errors
///
/// `DependencyCycle` naming the packages that depend on each other.
public func topologicalSort(nodes: Array[DepNode]) -> Array[DepNode] throws FlockError {
    var done: Set[String] = [];
    var result = Array[DepNode]();
    var keys: Set[String] = [];
    for n in nodes { keys.insert(n.key.clone()); }
    while result.count < nodes.count {
        var progressed = false;
        for n in nodes {
            if done.contains(n.key) { continue }
            // Ready when every dependency that is in the graph is done.
            var ready = true;
            for d in n.depKeys {
                if keys.contains(d) and not done.contains(d) { ready = false; break }
            }
            if not ready { continue }
            done.insert(n.key.clone());
            result.append(n.clone());
            progressed = true;
        }
        if not progressed {
            var cycle = Array[String]();
            for n in nodes {
                if not done.contains(n.key) { cycle.append(n.key.clone()); }
            }
            throw FlockError.DependencyCycle(cycle)
        }
    }
    .Ok(result)
}
