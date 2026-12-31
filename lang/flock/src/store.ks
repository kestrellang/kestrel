// Package stores: the places registry packages come from and go to.
//
// A store is either a registry server reached over HTTP or a plain
// directory (a mirror, a vendored set, or a team share). flock reads its
// stores from ~/.flock/config.toml:
//
//   [registry]                 # the store named "default"
//   url = "https://registry.kestrel-lang.com"
//
//   [[store]]
//   name = "work"
//   url = "https://pkgs.acme.dev"
//   token-env = "ACME_TOKEN"
//
//   [[store]]
//   name = "local"
//   path = "/Users/me/kestrel-pkgs"
//
// "default" is always first. A dependency without `store = "..."` is looked
// up in the stores in order and flock.lock records the store it came from,
// so a later store can't quietly replace a package with the same name.
//
// A directory store keeps, for each package:
//
//   <root>/<org>/<pkg>/index.jsonl       one JSON object per version
//   <root>/<org>/<pkg>/<version>.tar.gz  the archive
//
// Each index line is {"version", "checksum", "description", "dependencies"}.

module flock.store

import quill.value.(Value)
import quill.object.(Object)
import quill.toml.parser.(parseToml)
import quill.toml.emitter.(emitToml)
import quill.json.(Json)
import quill.json.lines.(parseJsonLines)
import swoop.swoop.(Swoop)
import swoop.response.(Response)
import http.content.(Bytes)
import http.url.(percentEncode)
import semver.(Version)
import flock.error.(FlockError)
import flock.analytics.(downloadAnalytics)
import flock.source.(joinPath, flockHome)
import flock.registry.(splitPackageName)

/// The registry used when nothing else is configured.
public let defaultRegistryUrl: String = "https://registry.kestrel-lang.com"

// ============================================================================
// STORE
// ============================================================================

/// Where a store keeps its packages.
public enum StoreLocation: Cloneable {
    /// A registry server's base URL.
    case Http(String)
    /// A directory on disk.
    case Directory(String)

    public func clone() -> StoreLocation {
        match self {
            .Http(u) => .Http(u.clone()),
            .Directory(p) => .Directory(p.clone())
        }
    }
}

/// One named store.
public struct Store: Cloneable {
    public var name: String
    public var location: StoreLocation
    /// Environment variable holding the token for publishing (HTTP only).
    public var tokenEnv: String?

    public init(name name: String, location location: StoreLocation, tokenEnv tokenEnv: String?) {
        self.name = name;
        self.location = location;
        self.tokenEnv = tokenEnv;
    }

    public func clone() -> Store {
        Store(name: self.name.clone(), location: self.location.clone(), tokenEnv: self.tokenEnv.clone())
    }

    /// The URL or directory, for display.
    public var address: String {
        match self.location {
            .Http(u) => u.clone(),
            .Directory(p) => p.clone()
        }
    }

    /// How publishing authenticates, for `flock store list`.
    public var authDescription: String {
        match self.location {
            .Directory(_) => return "—",
            .Http(_) => {}
        };
        if let some env = self.tokenEnv { return "$\(env)" }
        if self.name == "default" { return "token (credentials or $FLOCK_TOKEN)" }
        "none"
    }

    /// The token used to publish: the store's `token-env` variable, or for
    /// "default" the ~/.flock/credentials file, then $FLOCK_TOKEN.
    public func token() -> String? {
        if let some env = self.tokenEnv {
            return Environment.variable(env)
        }
        if self.name != "default" { return null }
        if let .Ok(text) = File.readText(Path(joinPath(base: flockHome(), rel: "credentials"))) {
            let trimmed = text.trimmed().toOwned();
            if not trimmed.isEmpty { return .Some(trimmed) }
        }
        Environment.variable("FLOCK_TOKEN")
    }
}

// ============================================================================
// METADATA
// ============================================================================

/// One published version of a package, as a store reports it.
public struct VersionEntry: Cloneable {
    public var version: Version
    /// `sha256:<hex>` of the archive, when the store reports it up front.
    public var checksum: String?
    public var description: String?
    /// `(name, requirement)` pairs, when the store reports them.
    public var dependencies: Array[(String, String)]
    /// The version's `kestrel` requirement, when the store reports it.
    public var kestrel: String?

    public init(version version: Version, checksum checksum: String?, description description: String?, dependencies dependencies: Array[(String, String)]) {
        self.version = version;
        self.checksum = checksum;
        self.description = description;
        self.dependencies = dependencies;
        self.kestrel = null;
    }

    public func clone() -> VersionEntry {
        var entry = VersionEntry(version: self.version.clone(), checksum: self.checksum.clone(), description: self.description.clone(), dependencies: self.dependencies.clone());
        entry.kestrel = self.kestrel.clone();
        entry
    }
}

/// A search result: a package's newest version in one store.
public struct PackageSummary: Cloneable {
    public var name: String
    public var version: Version
    public var description: String
    public var store: String

    public init(name name: String, version version: Version, description description: String, store store: String) {
        self.name = name;
        self.version = version;
        self.description = description;
        self.store = store;
    }

    public func clone() -> PackageSummary {
        PackageSummary(name: self.name.clone(), version: self.version.clone(), description: self.description.clone(), store: self.store.clone())
    }
}

/// What a store reports about a package as a whole.
public struct PackageDetails: Cloneable {
    public var name: String
    public var store: String
    /// Newest first.
    public var versions: Array[VersionEntry]
    public var description: String?
    public var license: String?
    public var repository: String?
    /// The `org/pkg` this package was renamed to, when the store reports one.
    public var renamedTo: String?

    public init(name name: String, store store: String, versions versions: Array[VersionEntry]) {
        self.name = name;
        self.store = store;
        self.versions = versions;
        self.description = null;
        self.license = null;
        self.repository = null;
        self.renamedTo = null;
    }

    public func clone() -> PackageDetails {
        var d = PackageDetails(name: self.name.clone(), store: self.store.clone(), versions: self.versions.clone());
        d.description = self.description.clone();
        d.license = self.license.clone();
        d.repository = self.repository.clone();
        d.renamedTo = self.renamedTo.clone();
        d
    }
}

// ============================================================================
// STORE OPERATIONS
// ============================================================================

extend Store {
    /// Every version of `name` (`org/pkg`), newest first. A store that doesn't
    /// have the package returns an empty list rather than an error, so the
    /// next store can be tried.
    public func versions(of name: String) -> Array[VersionEntry] throws FlockError {
        guard let some details = try self.details(of: name) else { return .Ok([]) }
        .Ok(details.versions)
    }

    /// The package's details, or null when this store doesn't have it.
    public func details(of name: String) -> PackageDetails? throws FlockError {
        let (org, pkg) = try splitName(name);
        match self.location {
            .Http(url) => {
                let response = try httpGet(self, "\(url)/api/v1/packages/\(org)/\(pkg)");
                if response.status.code == 404 { return .Ok(null) }
                let json = try jsonBody(response, what: name);
                var details = PackageDetails(name: name.clone(), store: self.name.clone(), versions: []);
                details.description = stringField(json, "description");
                details.license = stringField(json, "license");
                details.repository = stringField(json, "repository");
                details.renamedTo = stringField(json, "renamed_to").map({ "\(org)/\(it)" });
                if let some list = json.value(for: "versions").andThen({ it.asArray() }) {
                    for item in list {
                        // Either "1.2.0" or {"version": "1.2.0", "checksum": ...}.
                        if let some text = item.asString() {
                            if let .Ok(v) = Version.parse(text) {
                                details.versions.append(VersionEntry(version: v, checksum: null, description: null, dependencies: []));
                            }
                        } else if let some entry = parseVersionEntry(item) {
                            details.versions.append(entry);
                        }
                    }
                }
                // flock-registry: {"kestrel_requirements": {"1.2.0": ">=0.17"}}.
                if let some reqs = json.value(for: "kestrel_requirements") {
                    for i in 0..<details.versions.count {
                        let key = "\(details.versions(i).version)";
                        details.versions(i).kestrel = reqs.value(for: key).andThen({ it.asString() });
                    }
                }
                details.versions = newestFirst(details.versions);
                .Ok(.Some(details))
            },
            .Directory(root) => {
                let indexPath = joinPath(base: root, rel: "\(org)/\(pkg)/index.jsonl");
                guard let .Ok(text) = File.readText(Path(indexPath)) else { return .Ok(null) }
                let lines = match parseJsonLines(text) {
                    .Ok(l) => l,
                    .Err(e) => throw FlockError.RegistryError("\(indexPath): \(e)")
                };
                var entries = Array[VersionEntry]();
                for line in lines {
                    if let some entry = parseVersionEntry(line) { entries.append(entry); }
                }
                var details = PackageDetails(name: name.clone(), store: self.name.clone(), versions: newestFirst(entries));
                if let some newest = details.versions.first {
                    details.description = newest.description.clone();
                }
                .Ok(.Some(details))
            }
        }
    }

    /// The checksum of `name@version`'s archive, asking the store when the
    /// version list didn't carry it.
    public func checksum(of name: String, version version: Version) -> String throws FlockError {
        let (org, pkg) = try splitName(name);
        match self.location {
            .Http(url) => {
                let response = try httpGet(self, "\(url)/api/v1/packages/\(org)/\(pkg)/\(version)");
                if not response.status.isSuccess() {
                    throw FlockError.RegistryError("\(name)@\(version): \(self.name) returned status \(response.status.code)")
                }
                let json = try jsonBody(response, what: "\(name)@\(version)");
                guard let some sum = stringField(json, "checksum") else {
                    throw FlockError.RegistryError("\(name)@\(version): \(self.name) sent no checksum")
                }
                .Ok(sum)
            },
            .Directory(_) => {
                for entry in try self.versions(of: name) {
                    if entry.version == version {
                        if let some sum = entry.checksum { return .Ok(sum) }
                    }
                }
                .Err(FlockError.RegistryError("\(name)@\(version) has no checksum in store \(self.name)"))
            }
        }
    }

    /// The archive bytes of `name@version`. The caller verifies them.
    public func download(name: String, version version: Version, direct direct: Bool, compiler compiler: Version?) -> Array[UInt8] throws FlockError {
        let (org, pkg) = try splitName(name);
        match self.location {
            .Http(url) => {
                // The version metadata names the archive's URL.
                let meta = try httpGet(self, "\(url)/api/v1/packages/\(org)/\(pkg)/\(version)");
                if not meta.status.isSuccess() {
                    throw FlockError.RegistryError("\(name)@\(version): \(self.name) returned status \(meta.status.code)")
                }
                let json = try jsonBody(meta, what: "\(name)@\(version)");
                let archive = stringField(json, "archive_url") ?? "/api/v1/packages/\(org)/\(pkg)/\(version)/download";
                let archiveUrl = if archive.starts(with: "http") { archive } else { "\(url)\(archive)" };
                // Never send the installation identifier to mirrors, arbitrary archive
                // URLs or redirect targets. Retry redirects without the header.
                let response = if url == defaultRegistryUrl and archiveUrl == "\(defaultRegistryUrl)/api/v1/packages/\(org)/\(pkg)/\(version)/download" {
                    let client = Swoop().header("X-Flock-Analytics", downloadAnalytics(direct, compiler));
                    let first = try request(self, client, archiveUrl);
                    if first.status.isRedirect() { try httpGet(self, archiveUrl) } else { first }
                } else {
                    try httpGet(self, archiveUrl)
                };
                if not response.status.isSuccess() {
                    throw FlockError.RegistryError("downloading \(name)@\(version): status \(response.status.code)")
                }
                .Ok(response.bodyBytes)
            },
            .Directory(root) => {
                let path = joinPath(base: root, rel: "\(org)/\(pkg)/\(version).tar.gz");
                match File.readBytes(Path(path)) {
                    .Ok(bytes) => .Ok(bytes),
                    .Err(e) => .Err(FlockError.RegistryError("cannot read \(path): \(e)"))
                }
            }
        }
    }

    /// Publishes an archive, and the documentation JSON when there is some.
    /// `entry` describes the version for a directory store's index.
    public func publish(name: String, entry entry: VersionEntry, archive archive: Array[UInt8], docs docs: Array[UInt8]?) -> () throws FlockError {
        let (org, pkg) = try splitName(name);
        let version = entry.version.clone();
        match self.location {
            .Http(url) => {
                guard let some token = self.token() else {
                    throw FlockError.RegistryError(noTokenMessage(self))
                }
                let client = Swoop().header("Authorization", "Bearer \(token)");
                let packageUrl = "\(url)/api/v1/packages/\(org)/\(pkg)/\(version)";
                let response = match client.header("Content-Type", "application/gzip").put(packageUrl, Bytes(archive)) {
                    .Ok(r) => r,
                    .Err(e) => throw FlockError.RegistryError("cannot reach \(url): \(e)")
                };
                if not response.status.isSuccess() {
                    throw FlockError.RegistryError("\(self.name) refused \(name)@\(version) (status \(response.status.code)): \(response.body.trimmed())")
                }
                if let some json = docs {
                    // Docs are best-effort: the package is already published.
                    let _ = client.header("Content-Type", "application/json").put("\(packageUrl)/docs", Bytes(json));
                }
                .Ok(())
            },
            .Directory(root) => {
                let dir = joinPath(base: root, rel: "\(org)/\(pkg)");
                if let .Err(e) = Directory.createAll(Path(dir)) {
                    throw FlockError.IoError("cannot create \(dir): \(e)")
                }
                let archivePath = joinPath(base: dir, rel: "\(version).tar.gz");
                if Path(archivePath).exists() {
                    throw FlockError.RegistryError("\(name)@\(version) is already in store \(self.name)")
                }
                if let .Err(e) = File.writeBytes(Path(archivePath), archive.asSlice()) {
                    throw FlockError.IoError("cannot write \(archivePath): \(e)")
                }
                let line = match Json.encode(versionEntryValue(entry)) {
                    .Ok(text) => text,
                    .Err(e) => throw FlockError.IoError("cannot encode index entry: \(e)")
                };
                if let .Err(e) = File.appendText(Path(joinPath(base: dir, rel: "index.jsonl")), "\(line)\n") {
                    throw FlockError.IoError("cannot update the index in \(dir): \(e)")
                }
                .Ok(())
            }
        }
    }

    /// Packages whose name or description contains `query` (case-insensitive).
    public func search(query: String) -> Array[PackageSummary] throws FlockError {
        match self.location {
            .Http(url) => {
                // flock-registry: GET /api/v1/packages?q= matches package names and descriptions.
                let response = try httpGet(self, "\(url)/api/v1/packages?q=\(percentEncode(query))");
                if response.status.code == 404 {
                    throw FlockError.RegistryError("store \(self.name) doesn't support search")
                }
                let json = try jsonBody(response, what: "search");
                var results = Array[PackageSummary]();
                guard let some list = json.value(for: "packages").andThen({ it.asArray() }) else { return .Ok(results) }
                for item in list {
                    guard let some org = stringField(item, "org") else { continue }
                    guard let some pkg = stringField(item, "name") else { continue }
                    let name = "\(org)/\(pkg)";
                    guard let some versionText = stringField(item, "latest_version") else { continue }
                    guard let .Ok(version) = Version.parse(versionText) else { continue }
                    results.append(PackageSummary(name: name, version: version, description: stringField(item, "description") ?? "", store: self.name.clone()));
                }
                .Ok(results)
            },
            .Directory(root) => {
                var results = Array[PackageSummary]();
                let needle = query.lowercased();
                for org in entryNames(root) {
                    for name in packagesUnder(root, org) {
                        guard let some details = try self.details(of: name) else { continue }
                        guard let some newest = details.versions.first else { continue }
                        let description = newest.description ?? "";
                        if not needle.isEmpty and not name.lowercased().contains(needle) and not description.lowercased().contains(needle) {
                            continue
                        }
                        results.append(PackageSummary(name: name, version: newest.version.clone(), description: description, store: self.name.clone()));
                    }
                }
                .Ok(results)
            }
        }
    }
}

// ============================================================================
// STORE SET
// ============================================================================

/// The configured stores, "default" first.
public struct StoreSet: Cloneable {
    public var stores: Array[Store]

    public init(stores stores: Array[Store]) {
        self.stores = stores;
    }

    public func clone() -> StoreSet {
        StoreSet(stores: self.stores.clone())
    }

    /// Loads the stores from ~/.flock/config.toml. `projectUrl` is a
    /// manifest's `[registry] url`, which overrides the default store's URL.
    public static func load(projectUrl projectUrl: String?) -> StoreSet throws FlockError {
        let config = try readConfig();
        var defaultUrl = defaultRegistryUrl;
        if let some url = config.value(for: "registry").andThen({ stringField(it, "url") }) {
            defaultUrl = url;
        }
        if let some url = projectUrl { defaultUrl = url; }
        var stores = [Store(name: "default", location: .Http(defaultUrl), tokenEnv: null)];
        if let some list = config.value(for: "store").andThen({ it.asArray() }) {
            for item in list {
                guard let some name = stringField(item, "name") else { continue }
                if name == "default" { continue }
                let location = if let some url = stringField(item, "url") {
                    StoreLocation.Http(url)
                } else if let some path = stringField(item, "path") {
                    StoreLocation.Directory(path)
                } else {
                    continue
                };
                stores.append(Store(name: name, location: location, tokenEnv: stringField(item, "token-env")));
            }
        }
        .Ok(StoreSet(stores: stores))
    }

    /// The store called `name`.
    public func named(name: String) -> Store throws FlockError {
        for store in self.stores {
            if store.name == name { return .Ok(store.clone()) }
        }
        let names = self.stores.map { it.name.clone() }.joined(by: ", ");
        .Err(FlockError.RegistryError("no store named '\(name)' (stores: \(names))"))
    }

    /// The first store that has `name`, with its versions. Only `pinned`
    /// is asked when it is set.
    public func find(name: String, pinned pinned: String?) -> (Store, Array[VersionEntry])? throws FlockError {
        if let some storeName = pinned {
            let store = try self.named(storeName);
            let versions = try store.versions(of: name);
            if versions.isEmpty { return .Ok(null) }
            return .Ok(.Some((store, versions)))
        }
        for store in self.stores {
            let versions = try store.versions(of: name);
            if not versions.isEmpty { return .Ok(.Some((store.clone(), versions))) }
        }
        .Ok(null)
    }
}

// ============================================================================
// CONFIG FILE
// ============================================================================

/// The path of ~/.flock/config.toml.
public func configPath() -> String {
    joinPath(base: flockHome(), rel: "config.toml")
}

/// The parsed config file, or an empty table when there is none.
func readConfig() -> Value throws FlockError {
    let path = configPath();
    guard let .Ok(text) = File.readText(Path(path)) else { return .Ok(Value.Obj(Object())) }
    match parseToml(text) {
        .Ok(v) => .Ok(v),
        .Err(e) => .Err(FlockError.ManifestParse("\(path): \(e.description())"))
    }
}

/// Adds a `[[store]]` entry to the config file, keeping its other settings.
public func addStore(store: Store) -> () throws FlockError {
    if store.name == "default" {
        throw FlockError.RegistryError("'default' is built in; set [registry] url in \(configPath()) to change it")
    }
    var root = try readConfig();
    var table = Object();
    let _ = table.insert("name", Value.Str(store.name.clone()));
    match store.location {
        .Http(url) => { let _ = table.insert("url", Value.Str(url.clone())); },
        .Directory(path) => { let _ = table.insert("path", Value.Str(path.clone())); }
    };
    if let some env = store.tokenEnv { let _ = table.insert("token-env", Value.Str(env.clone())); }
    var list = Array[Value]();
    for item in root.value(for: "store").andThen({ it.asArray() }) ?? [] {
        if stringField(item, "name") == .Some(store.name.clone()) {
            throw FlockError.RegistryError("a store named '\(store.name)' already exists")
        }
        list.append(item.clone());
    }
    list.append(Value.Obj(table));
    try writeStores(root, list)
}

/// Removes the `[[store]]` entry called `name`. Returns false if there was none.
public func removeStore(name: String) -> Bool throws FlockError {
    var root = try readConfig();
    var list = Array[Value]();
    var found = false;
    for item in root.value(for: "store").andThen({ it.asArray() }) ?? [] {
        if stringField(item, "name") == .Some(name.clone()) { found = true; continue }
        list.append(item.clone());
    }
    if not found { return .Ok(false) }
    try writeStores(root, list);
    .Ok(true)
}

/// Writes `root` back with its `store` array replaced by `list`.
func writeStores(root: Value, list: Array[Value]) -> () throws FlockError {
    var table = root.asObject() ?? Object();
    let _ = table.remove("store");
    if not list.isEmpty { let _ = table.insert("store", Value.Arr(list)); }
    let text = match emitToml(Value.Obj(table)) {
        .Ok(t) => t,
        .Err(e) => throw FlockError.IoError("cannot write config: \(e)")
    };
    if let .Err(e) = Directory.createAll(Path(flockHome())) {
        throw FlockError.IoError("cannot create \(flockHome()): \(e)")
    }
    match File.writeText(Path(configPath()), text) {
        .Ok(_) => .Ok(()),
        .Err(e) => .Err(FlockError.IoError("cannot write \(configPath()): \(e)"))
    }
}

// ============================================================================
// HELPERS
// ============================================================================

/// `org/pkg` split in two, or an error naming the bad name.
func splitName(name: String) -> (String, String) throws FlockError {
    match splitPackageName(name: name) {
        some parts => .Ok(parts),
        null => .Err(FlockError.DependencyNotFound("\(name) (store packages are named org/pkg)"))
    }
}

/// GETs `url`, following redirects, with JSON accepted.
func httpGet(store: Store, url: String) -> Response throws FlockError {
    let client = Swoop().followingRedirects(max: 5).header("Accept", "application/json");
    request(store, client, url)
}

func request(store: Store, client: Swoop, url: String) -> Response throws FlockError {
    match client.fetch(url) {
        .Ok(r) => .Ok(r),
        .Err(e) => .Err(FlockError.RegistryError("cannot reach store \(store.name) (\(store.address)): \(e)"))
    }
}

/// The response's JSON body, or an error naming what was asked for.
func jsonBody(response: Response, what what: String) -> Value throws FlockError {
    if not response.status.isSuccess() {
        throw FlockError.RegistryError("\(what): status \(response.status.code)")
    }
    match response.json() {
        .Ok(v) => .Ok(v),
        .Err(_) => .Err(FlockError.RegistryError("\(what): the store sent invalid JSON"))
    }
}

/// A string field of a JSON or TOML table.
public func stringField(value: Value, key: String) -> String? {
    value.value(for: key).andThen { it.asString() }
}

/// A version entry from an index line or a registry's version object.
func parseVersionEntry(value: Value) -> VersionEntry? {
    guard let some text = stringField(value, "version") else { return null }
    guard let .Ok(version) = Version.parse(text) else { return null }
    var deps = Array[(String, String)]();
    if let some table = value.value(for: "dependencies").andThen({ it.asObject() }) {
        for (name, req) in table.iter() {
            if let some r = req.asString() { deps.append((name, r)); }
        }
    }
    var entry = VersionEntry(version: version, checksum: stringField(value, "checksum"), description: stringField(value, "description"), dependencies: deps);
    entry.kestrel = stringField(value, "kestrel");
    .Some(entry)
}

/// The JSON object a directory store's index line holds for `entry`.
func versionEntryValue(entry: VersionEntry) -> Value {
    var table = Object();
    let _ = table.insert("version", Value.Str("\(entry.version)"));
    if let some sum = entry.checksum { let _ = table.insert("checksum", Value.Str(sum.clone())); }
    if let some d = entry.description { let _ = table.insert("description", Value.Str(d.clone())); }
    if let some k = entry.kestrel { let _ = table.insert("kestrel", Value.Str(k.clone())); }
    var deps = Object();
    for (name, req) in entry.dependencies { let _ = deps.insert(name.clone(), Value.Str(req.clone())); }
    let _ = table.insert("dependencies", Value.Obj(deps));
    Value.Obj(table)
}

/// `entries` sorted newest version first.
func newestFirst(entries: Array[VersionEntry]) -> Array[VersionEntry] {
    entries.sorted(by: { a, b in a.version > b.version })
}

/// The packages in `<root>/<org>`: `org/pkg`, then any `org/pkg/sub` (whether
/// or not `org/pkg` is a package itself).
func packagesUnder(root: String, org: String) -> Array[String] {
    var names = Array[String]();
    for pkg in entryNames(joinPath(base: root, rel: org)) {
        let name = "\(org)/\(pkg)";
        names.append(name.clone());
        for sub in entryNames(joinPath(base: root, rel: name)) {
            if Path(joinPath(base: root, rel: "\(name)/\(sub)/index.jsonl")).exists() { names.append("\(name)/\(sub)"); }
        }
    }
    names
}

/// The non-hidden names in a directory, sorted; empty if it can't be read.
public func entryNames(path: String) -> Array[String] {
    var names = Array[String]();
    if let .Ok(entries) = Directory.entries(Path(path)) {
        for entry in entries {
            if let .Ok(e) = entry {
                if not e.name.starts(with: ".") { names.append(e.name); }
            }
        }
    }
    names.sorted(by: { a, b in a < b })
}

/// What to tell someone who has no token for `store`.
func noTokenMessage(store: Store) -> String {
    if let some env = store.tokenEnv { return "no token for store \(store.name): set $\(env)" }
    if store.name == "default" { return "no auth token: save it to ~/.flock/credentials or set FLOCK_TOKEN" }
    "no token for store \(store.name): add one with `flock store add \(store.name) <url> --token-env <VAR>`"
}
