// The package cache and package archives.
//
// Registry packages are unpacked into ~/.flock/packages/<org>/<pkg>/<version>/
// once, next to a `.flock-checksum` file naming the archive they came from.
// Every archive is checked against its SHA-256 before it is unpacked, and a
// cached copy whose checksum doesn't match the lock is fetched again.
//
// Archives are .tar.gz, packed and unpacked in process with the tar and
// deflate packages; unpacking refuses entries that would land outside the
// package's directory.

module flock.cache

import flock.error.(FlockError)
import semver.(Version)
import flock.source.(joinPath, flockHome)
import flock.store.(Store)
import tar.(TarReader, TarWriter, TarHeader)
import deflate.(GzipDecoder, GzipEncoder)
import crypto.digest.(SHA256)
import std.streams.(Buffer)

/// The name of the file beside a cached package holding its archive checksum.
let checksumFile: String = ".flock-checksum"

/// ~/.flock/packages
public func cacheRoot() -> String {
    joinPath(base: flockHome(), rel: "packages")
}

/// Where `name` (`org/pkg`) at `version` is unpacked.
public func cachePath(name: String, version: Version) -> String {
    joinPath(base: cacheRoot(), rel: "\(name)/\(version)")
}

/// `sha256:<hex>` of `bytes`, the form stores and flock.lock use.
public func checksumOf(bytes: &Slice[UInt8]) -> String {
    "sha256:\(SHA256.hash(bytes).hexString)"
}

/// A package ready to build: where it is, and its archive's checksum.
public struct FetchedPackage: Cloneable {
    public var dir: String
    public var checksum: String
    /// True when it was downloaded now rather than found in the cache.
    public var downloaded: Bool

    public init(dir dir: String, checksum checksum: String, downloaded downloaded: Bool) {
        self.dir = dir;
        self.checksum = checksum;
        self.downloaded = downloaded;
    }

    public func clone() -> FetchedPackage {
        FetchedPackage(dir: self.dir.clone(), checksum: self.checksum.clone(), downloaded: self.downloaded)
    }
}

/// Makes `name@version` available in the cache and returns it.
///
/// `expected` is the checksum the lock (or the store's version list)
/// promises. A cached copy is used when its recorded checksum matches, or
/// when nothing is expected; otherwise the archive is downloaded, checked
/// against `expected` (or the checksum the store reports), and unpacked.
///
/// # Errors
///
/// `ChecksumMismatch` when the downloaded archive isn't the one expected.
/// That means the store's copy changed after it was locked, or something
/// between here and the store altered it.
public func fetchPackage(store: Store, name: String, version version: Version, expected expected: String?, offline offline: Bool, direct direct: Bool, compiler compiler: Version?) -> FetchedPackage throws FlockError {
    let dir = cachePath(name, version);
    let cached = cachedChecksum(dir);
    if let some have = cached {
        match expected {
            some want => if have == want { return .Ok(FetchedPackage(dir: dir, checksum: have, downloaded: false)) },
            null => return .Ok(FetchedPackage(dir: dir, checksum: have, downloaded: false))
        };
    }
    if offline {
        throw FlockError.RegistryError("\(name)@\(version) isn't in the cache and --offline is set")
    }

    let want = match expected {
        some w => w,
        null => try store.checksum(of: name, version: version)
    };
    let archive = try store.download(name, version: version, direct: direct, compiler: compiler);
    let got = checksumOf(archive.asSlice());
    if got != want {
        throw FlockError.ChecksumMismatch("\(name)@\(version) from store \(store.name): expected \(want), got \(got)")
    }
    try unpackInto(archive, dir: dir);
    if let .Err(e) = File.writeText(Path(joinPath(base: dir, rel: checksumFile)), "\(got)\n") {
        throw FlockError.CacheError("cannot record the checksum in \(dir): \(e)")
    }
    .Ok(FetchedPackage(dir: dir, checksum: got, downloaded: true))
}

/// The checksum recorded beside a cached package, if it is fully unpacked.
func cachedChecksum(dir: String) -> String? {
    if not Path(joinPath(base: dir, rel: "flock.toml")).exists() { return null }
    guard let .Ok(text) = File.readText(Path(joinPath(base: dir, rel: checksumFile))) else { return null }
    let sum = text.trimmed().toOwned();
    if sum.isEmpty { null } else { .Some(sum) }
}

/// Unpacks `archive` into `dir`, replacing anything there. It is unpacked
/// beside `dir` first and renamed into place, so an interrupted unpack never
/// leaves a half-written package that looks complete.
func unpackInto(archive: Array[UInt8], dir dir: String) -> () throws FlockError {
    let staging = "\(dir).partial";
    let _ = Directory.removeAll(Path(staging));
    if let .Err(e) = Directory.createAll(Path(staging)) {
        throw FlockError.CacheError("cannot create \(staging): \(e)")
    }
    var reader = TarReader(Cursor(bytes: archive).transformed(by: GzipDecoder()));
    if let .Err(e) = reader.extractAll(to: Path(staging)) {
        let _ = Directory.removeAll(Path(staging));
        throw FlockError.CacheError("cannot unpack the archive: \(e)")
    }
    let _ = Directory.removeAll(Path(dir));
    match File.rename(Path(staging), to: Path(dir)) {
        .Ok(_) => .Ok(()),
        .Err(e) => .Err(FlockError.CacheError("cannot move the package into \(dir): \(e)"))
    }
}

/// Packs `files` (each a path relative to `root`) into a .tar.gz in memory,
/// as `./<path>` entries in the order given. `manifest` is packed as
/// flock.toml in place of the file on disk.
public func packArchive(root: String, files: Array[String], manifest manifest: String) -> Array[UInt8] throws FlockError {
    match packTarGz(root, files, manifest) {
        .Ok(bytes) => .Ok(bytes),
        .Err(e) => .Err(FlockError.CacheError("cannot pack the archive: \(e)"))
    }
}

/// Packs `files` from `root`, with `manifest` as the archive's flock.toml in
/// place of the one on disk (publishing rewrites its path dependencies).
func packTarGz(root: String, files: Array[String], manifest: String) -> Result[Array[UInt8], IoError] {
    var writer = TarWriter(TransformWriter(Buffer(), transform: GzipEncoder()));
    for rel in files {
        if rel == "flock.toml" {
            try writer.append(try manifestHeader(root, manifest), data: manifest.bytes);
            continue
        }
        try writer.appendPath(from: Path(joinPath(base: root, rel: rel)), as: "./\(rel)");
    }
    var gzip = try writer.finish();
    let buffer = try gzip.finish();
    .Ok(buffer.toArray())
}

/// The tar header for the packed flock.toml: the size of `manifest`, with
/// the mode and time of the file on disk.
func manifestHeader(root: String, manifest: String) -> TarHeader throws IoError {
    let meta = try Metadata.ofSymbolicLink(Path(joinPath(base: root, rel: "flock.toml")));
    var header = TarHeader.file(path: "./flock.toml", size: manifest.bytes.count);
    header.mode = meta.permissions.mode & 4095;
    // Metadata times are nanoseconds; tar's are seconds.
    header.modified = meta.modified / 1000000000;
    .Ok(header)
}

/// Total size and package count of the cache, for `flock cache`.
public func cacheSize() -> (Int64, Int64) {
    var bytes: Int64 = 0;
    var packages: Int64 = 0;
    for entry in Directory.walk(Path(cacheRoot())) {
        guard let .Ok(e) = entry else { continue }
        if e.name == checksumFile { packages = packages + 1; }
        if let .Ok(meta) = e.path.metadata() {
            if meta.isFile { bytes = bytes + meta.size; }
        }
    }
    (bytes, packages)
}

/// Deletes the whole package cache.
public func cleanCache() -> () throws FlockError {
    let root = cacheRoot();
    if not Path(root).exists() { return .Ok(()) }
    match Directory.removeAll(Path(root)) {
        .Ok(_) => .Ok(()),
        .Err(e) => .Err(FlockError.CacheError("cannot remove \(root): \(e)"))
    }
}
