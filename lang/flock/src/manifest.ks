// Package manifest parsing (flock.toml)

module flock.manifest

import quill.value.(Value)
import quill.toml.parser.(parseToml)
import flock.error.(FlockError)
import semver.(Version, VersionReq)
import flock.dependency.(Dependency, parseDependencies)

// ============================================================================
// PACKAGE INFO
// ============================================================================

/// Metadata from the [package] section of flock.toml.
public struct PackageInfo: Cloneable {
    public var name: String
    public var version: Version
    public var description: String?
    public var author: String?
    public var license: String?
    public var repository: String?
    public var website: String?
    public var documentation: String?
    /// Organization / namespace this package publishes under, forming the
    /// `org/name` scope. Used by `flock publish`; `FLOCK_ORG` overrides it.
    public var org: String?
    /// Source directory relative to the package root. Defaults to "src".
    public var source: String
    /// The toolchain this package builds with (`"nightly"`, `"0.17.0"`);
    /// jessup's proxies read it.
    public var toolchain: String?
    /// The compiler versions this package builds with (`kestrel = ">=0.17"`),
    /// like Cargo's `rust-version`. flock checks it before building and
    /// skips dependency versions that need a newer compiler.
    public var kestrel: VersionReq?
    /// The name this package was published under before a rename, in the same
    /// org. Publishing it points the old name to this one.
    public var renamedFrom: String?

    public init(name name: String, version version: Version, description description: String?, source source: String) {
        self.name = name;
        self.version = version;
        self.description = description;
        self.author = .None;
        self.license = .None;
        self.repository = .None;
        self.website = .None;
        self.documentation = .None;
        self.org = .None;
        self.source = source;
        self.toolchain = null;
        self.kestrel = null;
        self.renamedFrom = null;
    }

    public func clone() -> PackageInfo {
        var info = PackageInfo(name: self.name.clone(), version: self.version.clone(), description: self.description.clone(), source: self.source.clone());
        info.author = self.author.clone();
        info.license = self.license.clone();
        info.repository = self.repository.clone();
        info.website = self.website.clone();
        info.documentation = self.documentation.clone();
        info.org = self.org.clone();
        info.toolchain = self.toolchain.clone();
        info.kestrel = self.kestrel.clone();
        info.renamedFrom = self.renamedFrom.clone();
        info
    }
}

// ============================================================================
// BUILD CONFIG
// ============================================================================

/// Build configuration from the [build] section of flock.toml, with the
/// `[build.macos]` or `[build.linux]` table for this platform added on.
///
/// Every key is declarative: flock never runs a command a manifest names.
/// `link` and `link-paths` entries may read environment variables as
/// `${NAME}` or `${NAME:-default}` (see flock.build).
public struct BuildConfig: Cloneable {
    /// C source files to compile (relative to package root).
    public var cSources: Array[String]
    /// Flags passed to cc when compiling C sources.
    public var cFlags: Array[String]
    /// pkg-config package names; flock runs `pkg-config` for their C and
    /// link flags.
    public var pkgConfig: Array[String]
    /// Library names to link (become -l flags); `:path` links that file.
    public var link: Array[String]
    /// Library search paths (become -L flags).
    public var linkPaths: Array[String]
    /// macOS frameworks (become --framework flags).
    public var frameworks: Array[String]

    public init() {
        self.cSources = [];
        self.cFlags = [];
        self.pkgConfig = [];
        self.link = [];
        self.linkPaths = [];
        self.frameworks = [];
    }

    public func clone() -> BuildConfig {
        var cfg = BuildConfig();
        cfg.cSources = self.cSources.clone();
        cfg.cFlags = self.cFlags.clone();
        cfg.pkgConfig = self.pkgConfig.clone();
        cfg.link = self.link.clone();
        cfg.linkPaths = self.linkPaths.clone();
        cfg.frameworks = self.frameworks.clone();
        cfg
    }

    /// Adds `other`'s entries after this config's own.
    public mutating func append(other: BuildConfig) {
        for x in other.cSources { self.cSources.append(x.clone()); }
        for x in other.cFlags { self.cFlags.append(x.clone()); }
        for x in other.pkgConfig { self.pkgConfig.append(x.clone()); }
        for x in other.link { self.link.append(x.clone()); }
        for x in other.linkPaths { self.linkPaths.append(x.clone()); }
        for x in other.frameworks { self.frameworks.append(x.clone()); }
    }
}

// ============================================================================
// GRANTS
// ============================================================================

/// One `[grants]` entry: the build-time capabilities the root package lets
/// a registry dependency use (see flock.grants).
public struct Grant: Cloneable {
    /// The dependency's key, as `[dependencies]` names it (`org/pkg`).
    public var package: String
    public var capabilities: Array[String]

    public init(package package: String, capabilities capabilities: Array[String]) {
        self.package = package;
        self.capabilities = capabilities;
    }

    public func clone() -> Grant {
        Grant(package: self.package.clone(), capabilities: self.capabilities.clone())
    }
}

// ============================================================================
// BINARY TARGET DECLARATION
// ============================================================================

/// A `[[bin]]` entry from flock.toml. Overrides or adds a binary target on top
/// of the convention-discovered ones (src/main.ks, src/bin/*.ks). `path` is
/// relative to the package root.
public struct BinDecl: Cloneable {
    public var name: String
    public var path: String

    public init(name name: String, path path: String) {
        self.name = name;
        self.path = path;
    }

    public func clone() -> BinDecl {
        BinDecl(name: self.name.clone(), path: self.path.clone())
    }
}

// ============================================================================
// MANIFEST
// ============================================================================

/// A parsed flock.toml file.
public struct Manifest: Cloneable {
    public var package: PackageInfo
    public var dependencies: Array[Dependency]
    public var build: BuildConfig
    /// Optional registry URL override from [registry] section.
    public var registryUrl: String?
    /// `[[bin]]` declarations — binary targets that override or add to the
    /// convention-discovered ones. Empty for typical lib/single-bin packages.
    public var bins: Array[BinDecl]
    /// `[dev-dependencies]`: used by `flock test` only, never by dependents.
    public var devDependencies: Array[Dependency]
    /// `[workspace] members`: package directories, relative to this manifest.
    public var workspaceMembers: Array[String]
    /// True for a workspace root with no `[package]` of its own.
    public var isVirtual: Bool
    /// `[grants]`: build capabilities given to registry dependencies. Only
    /// the root package's grants are read.
    public var grants: Array[Grant]

    public init(package package: PackageInfo, dependencies dependencies: Array[Dependency]) {
        self.package = package;
        self.dependencies = dependencies;
        self.build = BuildConfig();
        self.registryUrl = .None;
        self.bins = [];
        self.devDependencies = [];
        self.workspaceMembers = [];
        self.isVirtual = false;
        self.grants = [];
    }

    public init(package package: PackageInfo, dependencies dependencies: Array[Dependency], build build: BuildConfig, registryUrl registryUrl: String?) {
        self.package = package;
        self.dependencies = dependencies;
        self.build = build;
        self.registryUrl = registryUrl;
        self.bins = [];
        self.devDependencies = [];
        self.workspaceMembers = [];
        self.isVirtual = false;
        self.grants = [];
    }

    public func clone() -> Manifest {
        var m = Manifest(package: self.package.clone(), dependencies: self.dependencies.clone(), build: self.build.clone(), registryUrl: self.registryUrl.clone());
        m.bins = self.bins.clone();
        m.devDependencies = self.devDependencies.clone();
        m.workspaceMembers = self.workspaceMembers.clone();
        m.isVirtual = self.isVirtual;
        m.grants = self.grants.clone();
        m
    }
}

// ============================================================================
// PARSING
// ============================================================================

/// Parses a flock.toml source string into a Manifest.
public func parseManifest(source source: String) -> Manifest throws FlockError {
    try parseManifestText(source)
}

/// Reads and parses `<dir>/flock.toml`.
public func readManifest(dir: String) -> Manifest throws FlockError {
    let path = if dir.ends(with: "/") { "\(dir)flock.toml" } else { "\(dir)/flock.toml" };
    if not Path(path).exists() { throw FlockError.ManifestNotFound(path) }
    match File.readText(Path(path)) {
        .Ok(text) => parseManifestText(text),
        .Err(e) => .Err(FlockError.IoError("cannot read \(path): \(e)"))
    }
}

func parseManifestText(source: String) -> Manifest throws FlockError {
    let root = match parseToml(source) {
        .Ok(v) => v,
        .Err(e) => throw FlockError.ManifestParse(e.description())
    };

    // [workspace] members = ["a", "b"]
    let members = root.value(for: "workspace").map { parseStringArray(it, "members") } ?? [];

    guard let some pkg = root.value(for: "package") else {
        if root.value(for: "workspace").isSome {
            // A virtual workspace root: members, but no package of its own.
            var virtual = Manifest(package: PackageInfo(name: "workspace", version: Version(major: 0, minor: 0, patch: 0), description: null, source: "src"), dependencies: []);
            virtual.workspaceMembers = members;
            virtual.isVirtual = true;
            return .Ok(virtual)
        }
        throw FlockError.ManifestParse("missing [package] section")
    }

    let name = try requireString(pkg, "name", path: "package.name");
    let versionText = try requireString(pkg, "version", path: "package.version");
    let version = try Version.parse(versionText);

    var packageInfo = PackageInfo(
        name: name,
        version: version,
        description: parseOptionalString(pkg, "description"),
        source: parseOptionalString(pkg, "source").unwrap(or: "src")
    );
    packageInfo.author = parseOptionalString(pkg, "author");
    packageInfo.license = parseOptionalString(pkg, "license");
    packageInfo.repository = parseOptionalString(pkg, "repository");
    packageInfo.website = parseOptionalString(pkg, "website");
    packageInfo.documentation = parseOptionalString(pkg, "documentation");
    packageInfo.org = parseOptionalString(pkg, "org");
    packageInfo.toolchain = parseOptionalString(pkg, "toolchain");
    packageInfo.renamedFrom = parseOptionalString(pkg, "renamed-from");
    if let some text = parseOptionalString(pkg, "kestrel") {
        packageInfo.kestrel = match VersionReq.parse(text) {
            .Ok(r) => .Some(r),
            .Err(e) => throw FlockError.ManifestParse("package.kestrel: \(e)")
        };
    }

    // [dependencies] — a manifest with none is still valid
    var deps: [Dependency] = [];
    if let some depsVal = root.value(for: "dependencies") {
        deps = try parseDependencies(depsValue: depsVal)
    }

    // [build]
    var buildCfg = BuildConfig();
    if let some buildVal = root.value(for: "build") {
        buildCfg = try parseBuildTable(buildVal, path: "build");
        let os = if Platform.current.operatingSystem == .Darwin { "macos" } else { "linux" };
        if let some platformVal = buildVal.value(for: os) {
            buildCfg.append(try parseBuildTable(platformVal, path: "build.\(os)"));
        }
    }

    // [registry]
    var registryUrl: String? = .None;
    if let some regVal = root.value(for: "registry") {
        registryUrl = parseOptionalString(regVal, "url")
    }

    var manifest = Manifest(package: packageInfo, dependencies: deps, build: buildCfg, registryUrl: registryUrl);
    manifest.bins = parseBinDecls(root);
    manifest.workspaceMembers = members;
    if let some grantsVal = root.value(for: "grants") {
        manifest.grants = try parseGrants(grantsVal)
    }
    if let some devVal = root.value(for: "dev-dependencies") {
        manifest.devDependencies = try parseDependencies(depsValue: devVal)
    }
    .Ok(manifest)
}

// ============================================================================
// HELPERS
// ============================================================================

/// Reads a required string field, keeping "missing" and "wrong type" distinct
/// so the diagnostic names the actual problem.
func requireString(parent: Value, key: String, path path: String) -> String throws FlockError {
    guard let some raw = parent.value(for: key) else {
        throw FlockError.ManifestParse("missing " + path)
    }

    guard let some text = raw.asString() else {
        throw FlockError.ManifestParse(path + " must be a string")
    }

    .Ok(text)
}

/// Parses `[[bin]]` array-of-tables from the manifest root. Each table needs a
/// `name` and a `path`; entries missing either field are skipped (binary-target
/// validation happens later, in discovery).
func parseBinDecls(root: Value) -> [BinDecl] {
    var result: [BinDecl] = [];

    guard let some binVal = root.value(for: "bin") else { return result }
    guard let some entries = binVal.asArray() else { return result }

    for entry in entries {
        guard let some name = parseOptionalString(entry, "name") else { continue }
        guard let some path = parseOptionalString(entry, "path") else { continue }
        result.append(BinDecl(name: name, path: path))
    }

    result
}

/// Parses a string array field from a TOML value. Non-string entries are skipped.
func parseStringArray(parent: Value, key: String) -> [String] {
    var result: [String] = [];

    guard let some val = parent.value(for: key) else { return result }
    guard let some entries = val.asArray() else { return result }

    for entry in entries {
        if let some text = entry.asString() {
            result.append(text)
        }
    }

    result
}

/// Parses one `[build]` table (or a platform table under it). Rejects the
/// removed command keys with a pointer to what replaces them.
func parseBuildTable(value: Value, path path: String) -> BuildConfig throws FlockError {
    for removed in ["link-cmd", "c-flags-cmd"] {
        if value.value(for: removed).isSome {
            throw FlockError.ManifestParse("\(path).\(removed) is no longer supported: flock doesn't run commands from a manifest. Use pkg-config, link, link-paths, frameworks or c-flags, in [build] or [build.macos] / [build.linux]")
        }
    }
    var cfg = BuildConfig();
    cfg.cSources = parseStringArray(value, "c-sources");
    cfg.cFlags = parseStringArray(value, "c-flags");
    cfg.pkgConfig = parseStringArray(value, "pkg-config");
    cfg.link = parseStringArray(value, "link");
    cfg.linkPaths = parseStringArray(value, "link-paths");
    cfg.frameworks = parseStringArray(value, "frameworks");
    // pkg-config gets each name as its own argument, but a name starting
    // with '-' would still read as an option.
    for name in cfg.pkgConfig {
        if name.isEmpty or name.starts(with: "-") {
            throw FlockError.ManifestParse("\(path).pkg-config: '\(name)' isn't a package name")
        }
    }
    .Ok(cfg)
}

/// Parses `[grants]`: `"org/pkg" = ["build-exec", "link"]` per entry.
/// flock.grants checks the capability names when it applies them.
func parseGrants(value: Value) -> Array[Grant] throws FlockError {
    guard let some obj = value.asObject() else {
        throw FlockError.ManifestParse("[grants] must be a table")
    }
    var grants: Array[Grant] = [];
    for (key, val) in obj.iter() {
        guard let some entries = val.asArray() else {
            throw FlockError.ManifestParse("grants.\"\(key)\" must be an array of capability names")
        }
        var capabilities: Array[String] = [];
        for entry in entries {
            guard let some name = entry.asString() else {
                throw FlockError.ManifestParse("grants.\"\(key)\" must be an array of capability names")
            }
            capabilities.append(name)
        }
        grants.append(Grant(package: key, capabilities: capabilities))
    }
    .Ok(grants)
}

/// Parses an optional string field from a TOML value.
func parseOptionalString(parent: Value, key: String) -> String? {
    guard let some val = parent.value(for: key) else { return .None }
    val.asString()
}
