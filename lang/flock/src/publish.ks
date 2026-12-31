// flock publish: pack the package, show what is going out, and upload it.
//
// The archive holds what the package's ignore rules leave: hidden files
// (.git, .env, editor state) are skipped, `target/` is skipped, and
// .gitignore and .flockignore files are honored. Built binaries at the
// package root are skipped too, ignored or not.

module flock.publish

import ignore.(Finder)
import tui.(Confirm)
import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.context.(Project)
import flock.dependency.(DependencySpec)
import flock.manifest.(readManifest)
import flock.edit.(setEntry, removeEntry, tomlString)
import semver.(VersionReq)
import flock.discover.(discoverBins)
import flock.store.(Store, StoreSet, VersionEntry, entryNames)
import flock.cache.(packArchive, checksumOf)
import flock.process.(runProgram, programExists)
import clutch.output.(status, statusQuiet, detail, warning, formatBytes, isInteractive)

/// Options for one publish.
public struct PublishOptions: Cloneable {
    /// The store to publish to; null is "default".
    public var store: String?
    /// List the files and stop.
    public var dryRun: Bool
    /// Skip the confirmation prompt.
    public var yes: Bool

    public init() {
        self.store = null;
        self.dryRun = false;
        self.yes = false;
    }

    public func clone() -> PublishOptions {
        var o = PublishOptions();
        o.store = self.store.clone();
        o.dryRun = self.dryRun;
        o.yes = self.yes;
        o
    }
}

/// Publishes `project`. Returns false when the person declined at the prompt.
public func publish(project: Project, options options: PublishOptions) -> Bool throws FlockError {
    let manifest = project.manifest;
    let org = try organization(project);
    let name = "\(org)/\(manifest.package.name)";
    let version = manifest.package.version.clone();
    let stores = try project.stores();
    let store = try stores.named(options.store ?? "default");

    let files = try packageFiles(project);
    if not files.contains("flock.toml") {
        throw FlockError.ManifestParse("flock.toml is ignored, so it can't be published")
    }
    let published = try publishedManifest(project, org: org);
    let archive = try packArchive(project.rootDir, files, manifest: published.text);

    status("Packaging", "\(name) v\(version)");
    detail("\(files.count) files, \(formatBytes(archive.count)) compressed");
    let skipped = skippedTopLevel(project.rootDir, files);
    if not skipped.isEmpty { detail("skipped: \(skipped.joined(by: ", "))"); }
    for (from, to) in published.rewritten { detail("\(from) (path) -> \(to)"); }

    if options.dryRun {
        for f in files { println(f); }
        statusQuiet("Dry run", "nothing was uploaded");
        return .Ok(true)
    }

    if not options.yes and isInteractive() {
        let answer = match Confirm("Publish \(name) v\(version) to \(store.name) (\(store.address))?").defaulting(to: false).ask() {
            .Ok(a) => a,
            .Err(e) => throw FlockError.IoError("prompt failed: \(e)")
        };
        if answer != .Some(true) { return .Ok(false) }
    }

    try requirePublished(store, published.siblings);
    let docs = generateDocs(project);
    var entry = VersionEntry(version: version.clone(), checksum: .Some(checksumOf(archive.asSlice())), description: manifest.package.description.clone(), dependencies: published.dependencies.clone());
    entry.kestrel = manifest.package.kestrel.map({ "\(it)" });
    status("Uploading", "\(name) v\(version) to \(store.name)");
    try store.publish(name, entry: entry, archive: archive, docs: docs);
    status("Published", "\(name) v\(version)");
    .Ok(true)
}

/// The flock.toml that goes in the archive, and what the store's index
/// records about its dependencies.
struct PublishedManifest {
    /// The manifest text, with path dependencies rewritten.
    var text: String
    /// Every `[dependencies]` entry as (`org/pkg` or name, requirement), for
    /// the index.
    var dependencies: Array[(String, String)]
    /// The rewritten path dependencies as (`org/pkg`, requirement): each must
    /// already be in the store.
    var siblings: Array[(String, String)]
    /// What each path dependency became, for the summary:
    /// ("http", "kestrel/http ^0.3.0").
    var rewritten: Array[(String, String)]
}

/// The manifest to publish. Each path dependency becomes a registry one on
/// `<org>/<name>` at `^<version>`, read from the sibling's own flock.toml,
/// so its version has one source. The org is the sibling's `[package] org`,
/// else the one this package publishes under. Path dev-dependencies are
/// dropped: only `flock test` in this package reads them.
func publishedManifest(project: Project, org org: String) -> PublishedManifest throws FlockError {
    let path = joinPath(base: project.rootDir, rel: "flock.toml");
    var text = match File.readText(Path(path)) {
        .Ok(t) => t,
        .Err(e) => throw FlockError.IoError("cannot read \(path): \(e)")
    };
    var result = PublishedManifest(text: "", dependencies: [], siblings: [], rewritten: []);
    for dep in project.manifest.dependencies {
        guard let .Path(rel) = dep.spec else {
            if let .Registry(req) = dep.spec { result.dependencies.append((dep.name.clone(), "\(req)")); }
            continue
        }
        let sibling = try readManifest(joinPath(base: project.rootDir, rel: rel));
        let key = "\(sibling.package.org ?? org)/\(sibling.package.name)";
        let req = "^\(sibling.package.version)";
        text = try replaceEntry(text, table: "dependencies", from: dep.name, to: key, value: tomlString(req));
        result.dependencies.append((key.clone(), req.clone()));
        result.siblings.append((key.clone(), req.clone()));
        result.rewritten.append((dep.name.clone(), "\(key) \(req)"));
    }
    for dep in project.manifest.devDependencies {
        guard let .Path(_) = dep.spec else { continue }
        text = (try removeEntry(text, table: "dev-dependencies", key: dep.name)) ?? text;
    }
    result.text = text;
    .Ok(result)
}

/// `text` with `[<table>]`'s `from` entry replaced by `to = value`.
func replaceEntry(text: String, table table: String, from from: String, to to: String, value value: String) -> String throws FlockError {
    guard let some removed = try removeEntry(text, table: table, key: from) else {
        throw FlockError.ManifestParse("can't find \(from) under [\(table)] in flock.toml to rewrite it for publishing")
    }
    setEntry(removed, table: table, key: to, value: value)
}

/// Fails unless `store` has a version of each sibling that its requirement
/// matches, so nothing is published that can't be installed.
func requirePublished(store: Store, siblings: Array[(String, String)]) -> () throws FlockError {
    for (name, text) in siblings {
        let req = try VersionReq.parse(text);
        var found = false;
        for entry in try store.versions(of: name) {
            if req.matches(entry.version) { found = true; break }
        }
        if not found {
            throw FlockError.DependencyNotFound("\(name) \(text) isn't in store \(store.name); publish it first, since this package depends on it by path")
        }
    }
    .Ok(())
}

/// The org to publish under: `FLOCK_ORG`, else `[package] org`.
func organization(project: Project) -> String throws FlockError {
    if let some org = Environment.variable("FLOCK_ORG") {
        if not org.isEmpty { return .Ok(org) }
    }
    if let some org = project.manifest.package.org {
        if not org.isEmpty { return .Ok(org.clone()) }
    }
    .Err(FlockError.ManifestParse("no org to publish under: add `org = \"myorg\"` under [package] in flock.toml, or set FLOCK_ORG"))
}

/// The files to pack, relative to the package root, in name order.
public func packageFiles(project: Project) -> Array[String] throws FlockError {
    let root = project.rootDir;
    // Built binaries sit at the package root under their target names.
    var rules = "target/\n*.o\n";
    for bin in try discoverBins(rootDir: root, sourceDir: project.manifest.package.source, packageName: project.package.name.clone(), bins: project.manifest.bins) {
        rules.append("/\(bin.name)\n");
    }
    let finder = Finder(in: Path(root)).readingIgnoreFiles(named: ".gitignore").readingIgnoreFiles(named: ".flockignore").ignoring(rules: rules);
    let found = match finder.files() {
        .Ok(f) => f,
        .Err(e) => throw FlockError.IoError("cannot list the package's files: \(e)")
    };
    var result = Array[String]();
    for path in found {
        result.append((path.relative(to: Path(root)) ?? path.clone()).string);
    }
    .Ok(result)
}

/// The top-level names in `root` that none of `files` comes from, so the
/// person sees what was left out (`target/`, `.env`, `my-tool`).
func skippedTopLevel(root: String, files: Array[String]) -> Array[String] {
    var kept: Set[String] = [];
    for f in files {
        let top = match f.asSlice().firstIndex(of: "/") {
            some i => f.asSlice().subslice(from: 0, to: i.value).toOwned(),
            null => f.clone()
        };
        kept.insert(top);
    }
    var skipped = Array[String]();
    if let .Ok(entries) = Directory.entries(Path(root)) {
        for entry in entries {
            guard let .Ok(e) = entry else { continue }
            if e.name == ".git" or kept.contains(e.name) { continue }
            skipped.append(if e.kind == .Directory { "\(e.name)/" } else { e.name.clone() });
        }
    }
    skipped.sorted(by: { a, b in a < b })
}

/// The package's documentation as JSON from kestrel-doc, or null when
/// kestrel-doc isn't installed or fails. Publishing goes on without it.
func generateDocs(project: Project) -> Array[UInt8]? {
    if not programExists("kestrel-doc") {
        warning("kestrel-doc isn't installed, so no documentation is uploaded");
        return null
    }
    let out = joinPath(base: project.targetDir, rel: "docs-publish");
    let sourceDir = joinPath(base: project.rootDir, rel: project.manifest.package.source);
    let code = runProgram("kestrel-doc", ["--src", sourceDir, "--out", out.clone(), "--bundle", "--format", "json"]) ?? 1;
    if code != 0 {
        warning("kestrel-doc failed, so no documentation is uploaded");
        return null
    }
    match File.readBytes(Path(joinPath(base: out, rel: "docs.json"))) {
        .Ok(bytes) => .Some(bytes),
        .Err(_) => null
    }
}
