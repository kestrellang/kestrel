// Local package cache management
//
// Packages are cached at ~/.flock/packages/{org}/{pkg}/{version}/
// Each version directory is a self-contained package root with flock.toml + src/.

module flock.cache

import clutch.shell.(runShell)

import flock.error.(FlockError)
import flock.version.(Version)
import flock.source.(joinPath, flockHome)
import tar.(TarReader, TarWriter)
import deflate.(GzipDecoder, GzipEncoder)

// ============================================================================
// CACHE PATHS
// ============================================================================

/// Returns the cache root directory: ~/.kestrel/packages/
public func cacheRoot() -> String throws FlockError {
    match Environment.variable("HOME") {
        .Some(home) => .Ok(joinPath(base: home, rel: ".kestrel/packages")),
        .None => throw FlockError.CacheError("HOME environment variable not set")
    }
}

/// Returns the cache path for a specific package version.
/// e.g., ~/.kestrel/packages/kestrel/swoop/1.0.0/
public func cachePath(org org: String, pkg pkg: String, version version: Version) -> String throws FlockError {
    match cacheRoot() {
        .Err(e) => throw e,
        .Ok(root) => {
            let orgDir = joinPath(base: root, rel: org);
            let pkgDir = joinPath(base: orgDir, rel: pkg);

            let versionDir = joinPath(base: pkgDir, rel: version.toString());
            .Ok(versionDir)
        }
    }
}

// ============================================================================
// CACHE OPERATIONS
// ============================================================================

/// Checks if a package version is already cached (flock.toml exists in cache dir).
public func isCached(org org: String, pkg pkg: String, version version: Version) -> Bool {
    match cachePath(org: org, pkg: pkg, version: version) {
        .Ok(path) => {
            let manifest = joinPath(base: path, rel: "flock.toml");
            Path(manifest).exists()
        },
        .Err(_) => false
    }
}

/// Ensures the cache directory exists for a given org/pkg/version.
/// Creates all intermediate directories if needed.
/// Returns the full cache path on success.
public func ensureCacheDir(org org: String, pkg pkg: String, version version: Version) -> String throws FlockError {
    match cachePath(org: org, pkg: pkg, version: version) {
        .Err(e) => throw e,
        .Ok(path) => {
            match Directory.createAll(Path(path)) {
                .Ok(_) => .Ok(path),
                .Err(_) => {
                    var msg = String(); msg.append("cannot create cache directory: "); msg.append(path);
                    .Err(FlockError.CacheError(msg))
                }
            }
        }
    }
}

// ============================================================================
// ARCHIVE OPERATIONS
// ============================================================================

/// Downloads a file from a URL to a local path using curl.
public func downloadFile(url url: String, outputPath outputPath: String) -> () throws FlockError {
    var cmd = String(); cmd.append("curl -sL -o "); cmd.append(outputPath); cmd.append(" "); cmd.append(url);
    let exitCode = runShell(cmd);
    if exitCode != 0 {
        var msg = String(); msg.append("download failed: "); msg.append(url);
        throw FlockError.RegistryError(msg)
    }
    .Ok(())
}

/// Extracts a .tar.gz archive into the target directory, in process: no
/// `tar` binary is needed. Entries that would land outside `targetDir`
/// are refused.
public func extractArchive(archivePath archivePath: String, targetDir targetDir: String) -> () throws FlockError {
    match unpackTarGz(Path(archivePath), Path(targetDir)) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw FlockError.CacheError("failed to extract archive \(archivePath): \(e)")
    }
}

/// Packs everything under `sourceDir` into a .tar.gz at `archivePath`, as
/// `tar czf <archive> -C <sourceDir> .` would: entries are `./` and
/// `./<name>...`, in name order.
public func createArchive(sourceDir sourceDir: String, archivePath archivePath: String) -> () throws FlockError {
    match packTarGz(Path(sourceDir), Path(archivePath)) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw FlockError.CacheError("failed to create archive \(archivePath): \(e)")
    }
}

func unpackTarGz(archive: Path, target: Path) -> Result[(), IoError] {
    let file = try File.open(archive);
    var reader = TarReader(file.buffered().transformed(by: GzipDecoder()));
    try reader.extractAll(to: target);
    .Ok(())
}

func packTarGz(source: Path, archive: Path) -> Result[(), IoError] {
    let file = try File.create(archive);
    var writer = TarWriter(TransformWriter(BufferedWriter(file), transform: GzipEncoder()));
    try writer.appendTree(from: source, as: ".");
    var gzip = try writer.finish();
    var buffered = try gzip.finish();
    buffered.flush()
}
