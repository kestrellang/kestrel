// add, remove, update, tree and outdated.

module flock.cmd_deps

import tui.(Confirm, Select, Line)
import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.context.(Project, isInteractive, projectAt)
import flock.cmd_build.(singleProject)
import flock.graph.(DepNode, Resolution, ResolveOptions, resolve, newestMatching)
import flock.build.(plan)
import flock.dependency.(Dependency, DependencySpec)
import flock.manifest.(readManifest)
import flock.lock.(LockFile, LockEntry)
import flock.store.(Store, StoreSet, PackageSummary)
import flock.edit.(setEntry, removeEntry, tomlString)
import flock.registry.(isRegistryName)
import semver.(Version, VersionReq)
import clutch.output.(status, statusQuiet, detail, warning, help)

/// Options for `flock add`.
public struct AddOptions: Cloneable {
    /// Add to `[dev-dependencies]`.
    public var dev: Bool
    /// Take the package from this store (and pin it there).
    public var store: String?
    public var offline: Bool

    public init() {
        self.dev = false;
        self.store = null;
        self.offline = false;
    }

    public func clone() -> AddOptions {
        var o = AddOptions();
        o.dev = self.dev;
        o.store = self.store.clone();
        o.offline = self.offline;
        o
    }

    var table: String { if self.dev { "dev-dependencies" } else { "dependencies" } }
}

// ============================================================================
// ADD
// ============================================================================

/// `flock add <spec>...`: each spec is `org/pkg`, `org/pkg@<requirement>`,
/// a bare `pkg` to look up, or a directory for a path dependency. Updates
/// flock.toml, then flock.lock.
public func addCommand(specs: Array[String], options options: AddOptions) -> () throws FlockError {
    if specs.isEmpty { throw FlockError.ManifestParse("name at least one package to add") }
    let project = try singleProject();
    let manifestPath = joinPath(base: project.rootDir, rel: "flock.toml");
    var text = match File.readText(Path(manifestPath)) {
        .Ok(t) => t,
        .Err(e) => throw FlockError.IoError("cannot read \(manifestPath): \(e)")
    };
    let stores = try project.stores();
    for spec in specs {
        let (key, value, shown) = try dependencyFor(spec, project, stores, options);
        text = try setEntry(text, table: options.table, key: key, value: value);
        status("Adding", "\(key) \(shown)\(if options.dev { " (dev)" } else { "" })");
    }
    if let .Err(e) = File.writeText(Path(manifestPath), text) {
        throw FlockError.IoError("cannot write \(manifestPath): \(e)")
    }
    try relock(manifestPath, options.offline)
}

/// The manifest key, TOML value and display text for one `flock add` spec.
func dependencyFor(spec: String, project: Project, stores: StoreSet, options: AddOptions) -> (String, String, String) throws FlockError {
    // A directory is a path dependency, named by its own manifest.
    if looksLikePath(spec) {
        let dir = Path(joinPath(base: currentDirOr(project.rootDir), rel: spec)).normalized().string;
        let manifest = try readManifest(dir);
        let rel = Path(dir.clone()).relative(to: Path(project.rootDir)).map({ it.string }) ?? relativeUp(dir, from: project.rootDir);
        return .Ok((manifest.package.name.clone(), "{ path = \(tomlString(rel)) }", "(path \(rel))"))
    }
    var name = spec.clone();
    var req: String? = null;
    if let some at = spec.asSlice().firstIndex(of: "@") {
        name = spec.asSlice().subslice(from: 0, to: at.value).toOwned();
        req = .Some(spec.asSlice().subslice(from: at.value + 1, to: spec.bytes.count).toOwned());
    }
    if not isRegistryName(name: name) {
        name = try lookUpOrg(name, stores, options.store);
    }
    guard let some (store, versions) = try stores.find(name, pinned: options.store) else {
        let suggestion = suggest(name, stores);
        let place = options.store.map({ "store \(it)" }) ?? "any store";
        if let some s = suggestion { help("did you mean \(s)?"); }
        throw FlockError.DependencyNotFound("\(name) isn't in \(place)")
    }
    let requirement = match req {
        some r => {
            let parsed = try VersionReq.parse(r);
            if newestMatching(versions, parsed).isNone {
                let available = versions.map({ "\(it.version)" }).joined(by: ", ");
                throw FlockError.DependencyNotFound("no version of \(name) matches \(r) (available: \(available))")
            }
            r.clone()
        },
        null => {
            // The newest release, as a caret requirement; pre-releases only
            // when there is nothing else.
            var newest = versions(0).version.clone();
            for v in versions {
                if not v.version.isPreRelease { newest = v.version.clone(); break }
            }
            "^\(newest)"
        }
    };
    let value = match options.store {
        some s => "{ version = \(tomlString(requirement)), store = \(tomlString(s)) }",
        null => tomlString(requirement)
    };
    let shown = if store.name == "default" { requirement.clone() } else { "\(requirement) (store \(store.name))" };
    .Ok((name, value, shown))
}

/// `org/pkg` for a bare `pkg`: the one match across the stores, confirmed
/// when interactive; a choice when several orgs publish it.
func lookUpOrg(pkg: String, stores: StoreSet, pinned: String?) -> String throws FlockError {
    var matches = Array[PackageSummary]();
    for result in searchAll(pkg, stores, pinned) {
        let parts = result.name.split(by: "/").collect();
        if parts.count == 2 and parts(1) == pkg { matches.append(result.clone()); }
    }
    if matches.isEmpty {
        throw FlockError.DependencyNotFound("no package named \(pkg) in any store (registry packages are named org/pkg)")
    }
    if matches.count == 1 {
        let only = matches(0).name.clone();
        if not isInteractive() { return .Ok(only) }
        let answer = Confirm("Add \(only)?").defaulting(to: true).ask() ?? null;
        if answer == .Some(true) { return .Ok(only) }
        throw FlockError.DependencyNotFound("\(pkg): nothing added")
    }
    let names = matches.map({ it.name.clone() });
    if not isInteractive() {
        throw FlockError.DependencyNotFound("\(pkg) is ambiguous: \(names.joined(by: ", ")); name the org")
    }
    var options = Array[Line]();
    for m in matches { options.append(Line(text: "\(m.name)  \(m.version)  \(m.description)")); }
    match Select("Which \(pkg)?", options: options).ask() {
        .Ok(some i) => .Ok(names(i).clone()),
        _ => .Err(FlockError.DependencyNotFound("\(pkg): nothing added"))
    }
}

/// A close package name for a typo, from a search on the package part.
func suggest(name: String, stores: StoreSet) -> String? {
    let parts = name.split(by: "/").collect();
    let pkg = parts.last.map({ it.toOwned() }) ?? name.clone();
    let probe = if pkg.bytes.count > 3 { pkg.asSlice().subslice(from: 0, to: 3).toOwned() } else { pkg.clone() };
    let results = searchAll(probe, stores, null);
    var best: String? = null;
    var bestScore = Int64.maxValue;
    for r in results {
        let score = editDistance(name, r.name);
        if score < bestScore { bestScore = score; best = .Some(r.name.clone()); }
    }
    if bestScore <= 3 { best } else { null }
}

/// Search results from every store (or one), skipping stores that fail.
public func searchAll(query: String, stores: StoreSet, pinned: String?) -> Array[PackageSummary] {
    var results = Array[PackageSummary]();
    for store in stores.stores {
        if let some p = pinned {
            if store.name != p { continue }
        }
        match store.search(query) {
            .Ok(found) => { for f in found { results.append(f.clone()); } },
            .Err(_) => {}
        };
    }
    results
}

/// Levenshtein distance, for "did you mean".
func editDistance(a: String, b: String) -> Int64 {
    var x = Array[UInt8]();
    for c in a.bytes { x.append(c); }
    var y = Array[UInt8]();
    for c in b.bytes { y.append(c); }
    var prev = Array[Int64]();
    for j in 0..<(y.count + 1) { prev.append(j); }
    for i in 1..<(x.count + 1) {
        var row = [i];
        for j in 1..<(y.count + 1) {
            let cost: Int64 = if x(i - 1) == y(j - 1) { 0 } else { 1 };
            var best = prev(j) + 1;
            if row(j - 1) + 1 < best { best = row(j - 1) + 1; }
            if prev(j - 1) + cost < best { best = prev(j - 1) + cost; }
            row.append(best);
        }
        prev = row;
    }
    prev(y.count)
}

// ============================================================================
// REMOVE
// ============================================================================

/// `flock remove <name>...`: drops each from `[dependencies]` (or
/// `[dev-dependencies]`), then updates flock.lock.
public func removeCommand(names: Array[String], dev dev: Bool, offline offline: Bool) -> () throws FlockError {
    if names.isEmpty { throw FlockError.ManifestParse("name at least one dependency to remove") }
    let project = try singleProject();
    let manifestPath = joinPath(base: project.rootDir, rel: "flock.toml");
    var text = match File.readText(Path(manifestPath)) {
        .Ok(t) => t,
        .Err(e) => throw FlockError.IoError("cannot read \(manifestPath): \(e)")
    };
    let tables = if dev { ["dev-dependencies"] } else { ["dependencies", "dev-dependencies"] };
    for name in names {
        var removed = false;
        for table in tables {
            if let some edited = try removeEntry(text, table: table, key: name) {
                text = edited;
                removed = true;
                status("Removing", "\(name) from [\(table)]");
                break
            }
        }
        if not removed { throw FlockError.DependencyNotFound("\(name) isn't a dependency of \(project.package.name)") }
    }
    if let .Err(e) = File.writeText(Path(manifestPath), text) {
        throw FlockError.IoError("cannot write \(manifestPath): \(e)")
    }
    try relock(manifestPath, offline)
}

/// Re-reads the edited manifest and resolves, so flock.lock follows it.
public func relock(manifestPath: String, offline: Bool) -> () throws FlockError {
    let project = try singleProject();
    var options = ResolveOptions();
    options.offline = offline;
    options.includeDev = true;
    let _ = try plan(project, options: options);
    .Ok(())
}

// ============================================================================
// UPDATE
// ============================================================================

/// `flock update [name]...`: re-resolves the named packages (or all of
/// them) to the newest versions their requirements allow, and reports what
/// changed.
public func updateCommand(names: Array[String]) -> () throws FlockError {
    let project = try singleProject();
    let before = try project.lock();
    var options = ResolveOptions();
    options.includeDev = true;
    if names.isEmpty { options.unlockAll = true; } else { options.unlock = names.clone(); }
    let p = try plan(project, options: options);
    var changed: Int64 = 0;
    for entry in p.resolution.lock.packages {
        if not entry.isRegistry { continue }
        match before.registryEntry(entry.name) {
            some old => if old.version != entry.version {
                status("Updating", "\(entry.name) \(old.version) -> \(entry.version)");
                changed = changed + 1;
            },
            null => {
                status("Adding", "\(entry.name) \(entry.version)");
                changed = changed + 1;
            }
        };
    }
    if changed == 0 { statusQuiet("Unchanged", "every package is already the newest its requirement allows"); }
    .Ok(())
}

// ============================================================================
// TREE
// ============================================================================

/// `flock tree`: the resolved dependency graph, one package per line.
/// A package that appeared earlier is marked `(*)` and not expanded again.
public func treeCommand(dev: Bool) -> () throws FlockError {
    let project = try singleProject();
    var options = ResolveOptions();
    options.includeDev = dev;
    let p = try plan(project, options: options);
    let root = p.resolution.root;
    println("\(root.name) v\(root.version)");
    var seen: Set[String] = [];
    printChildren(p.resolution, root, "", seen);
    .Ok(())
}

func printChildren(resolution: Resolution, node: DepNode, prefix: String, mutating seen: Set[String]) {
    let count = node.depKeys.count;
    for (i, key) in node.depKeys.iter().enumerate() {
        let last = i == count - 1;
        let branch = if last { "└── " } else { "├── " };
        guard let some child = resolution.node(key) else { continue }
        let label = if child.isRegistry { "\(child.key) v\(child.version)" } else { "\(child.key) v\(child.version) (\(child.rootDir))" };
        if seen.contains(child.key) {
            println("\(prefix)\(branch)\(label) (*)");
            continue
        }
        seen.insert(child.key.clone());
        println("\(prefix)\(branch)\(label)");
        let next = if last { "\(prefix)    " } else { "\(prefix)│   " };
        printChildren(resolution, child, next, seen);
    }
}

// ============================================================================
// OUTDATED
// ============================================================================

/// `flock outdated`: for each registry dependency, the locked version, the
/// newest its requirement allows, and the newest published.
public func outdatedCommand() -> () throws FlockError {
    let project = try singleProject();
    var options = ResolveOptions();
    options.includeDev = true;
    let p = try plan(project, options: options);
    let stores = try project.stores();
    var rows = Array[Array[String]]();
    rows.append(["PACKAGE", "LOCKED", "COMPATIBLE", "LATEST", "KIND"]);
    var outdated: Int64 = 0;
    for node in p.resolution.nodes {
        if not node.isRegistry { continue }
        let store = try stores.named(node.store ?? "default");
        let versions = try store.versions(of: node.key);
        let req = requirementFor(p.resolution, node.key) ?? VersionReq.any;
        let compatible = newestMatching(versions, req).map({ "\(it)" }) ?? "-";
        let latest = versions.first.map({ "\(it.version)" }) ?? "-";
        let direct = project.manifest.dependencies.iter().find(where: { it.name == node.key }).isSome;
        let kind = if direct { "direct" } else { "transitive" };
        if latest != "\(node.version)" { outdated = outdated + 1; }
        rows.append([node.key.clone(), "\(node.version)", compatible, latest, kind]);
    }
    if rows.count == 1 {
        statusQuiet("Finished", "no registry dependencies");
        return .Ok(())
    }
    printTable(rows);
    if outdated == 0 { statusQuiet("Finished", "everything is on the latest version"); }
    else { help("`flock update` moves to COMPATIBLE; edit flock.toml (or `flock add pkg@^x`) for LATEST"); }
    .Ok(())
}

/// The requirement some package in the graph places on `key`.
func requirementFor(resolution: Resolution, key: String) -> VersionReq? {
    for node in resolution.nodes {
        for dep in node.manifest.dependencies {
            if dep.name != key { continue }
            if let .Registry(req) = dep.spec { return .Some(req.clone()) }
        }
    }
    null
}

/// Prints rows as left-aligned columns, the first row as a header.
public func printTable(rows: Array[Array[String]]) {
    var widths = Array[Int64]();
    for row in rows {
        for (i, cell) in row.iter().enumerate() {
            let w = cell.chars.count;
            if i >= widths.count { widths.append(w); } else if w > widths(i) { widths(i) = w; }
        }
    }
    for row in rows {
        var line = String();
        for (i, cell) in row.iter().enumerate() {
            line.append(cell);
            if i + 1 < row.count {
                var pad = widths(i) - cell.chars.count + 2;
                while pad > 0 { line.append(" "); pad = pad - 1; }
            }
        }
        println(line.trimmedEnd().toOwned());
    }
}

// ============================================================================
// HELPERS
// ============================================================================

/// True when a spec names a directory rather than a registry package.
func looksLikePath(spec: String) -> Bool {
    spec.starts(with: ".") or spec.starts(with: "/") or spec.starts(with: "~") or (Path(spec).isDirectory() and Path(joinPath(base: spec, rel: "flock.toml")).exists())
}

func currentDirOr(fallback: String) -> String {
    Environment.currentDirectory().map({ it.string }) ?? fallback.clone()
}

/// `dir` relative to `from` when it isn't below it: `../quill`.
func relativeUp(dir: String, from from: String) -> String {
    var base = Path(from).normalized();
    var ups = "";
    loop {
        if let some rest = Path(dir).relative(to: base) {
            return "\(ups)\(rest.string)"
        }
        guard let some parent = base.parent else { return dir.clone() }
        if parent.string == base.string { return dir.clone() }
        base = parent;
        ups.append("../");
    }
}
