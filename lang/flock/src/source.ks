// Resolved packages and path helpers.

module flock.source

import flock.error.(FlockError)
import semver.(Version)
import flock.manifest.(Manifest)

// ============================================================================
// RESOLVED PACKAGE
// ============================================================================

/// A fully resolved package with its manifest and location.
public struct ResolvedPackage: Cloneable {
    public var name: String
    public var version: Version
    public var rootDir: String
    public var manifest: Manifest

    public init(name name: String, version version: Version, rootDir rootDir: String, manifest manifest: Manifest) {
        self.name = name;
        self.version = version;
        self.rootDir = rootDir;
        self.manifest = manifest;
    }

    public func clone() -> ResolvedPackage {
        ResolvedPackage(name: self.name.clone(), version: self.version.clone(), rootDir: self.rootDir.clone(), manifest: self.manifest.clone())
    }
}

// ============================================================================
// PATH UTILITIES
// ============================================================================

/// Joins a base path with a relative path.
/// Handles trailing slashes and normalizes ".." segments.
public func joinPath(base base: String, rel rel: String) -> String {
    if rel.bytes.count == 0 {
        return base
    }

    // If rel is absolute, return it directly
    if rel.starts(with: "/") {
        return rel
    }

    // Strip trailing slash from base
    var cleanBase = base;
    if cleanBase.bytes.count > 1 and cleanBase.ends(with: "/") {
        cleanBase = cleanBase.asSlice().subslice(from: 0, to: cleanBase.bytes.count - 1).toOwned()
    }

    // Split relative path and process ".." segments
    var parts = splitOnSlash(cleanBase);
    let relParts = splitOnSlash(rel);

    for part in relParts {
        if part == ".." {
            if parts.count > 0 {
                 parts.popLast();
            }
        } else if part == "." {
            // skip current dir
        } else if part.bytes.count > 0 {
            parts.append(part)
        }
    }

    // Rebuild path
    if parts.count == 0 {
        return "/"
    }

    var result = String();
    for (index, part) in parts.iter().enumerate() {
        if index > 0 or base.starts(with: "/") {
            result.append("/")
        }
        result.append(part)
    }

    result
}

/// Returns flock's home directory (`~/.flock`), performing a one-time migration
/// from the legacy `~/.kestrel` location.
///
/// flock owns this directory — the package cache, credentials, registry config,
/// and installed binaries all live under it; the compiler toolchain lives under
/// `~/.jessup`. This mirrors Rust's `~/.cargo` (package manager) vs `~/.rustup`
/// (toolchains) split.
///
/// Migration: if `~/.flock` is absent but `~/.kestrel` exists, the old directory
/// is renamed in place (a one-time move). If the rename fails, the legacy path is
/// returned so existing data stays reachable.
public func flockHome() -> String {
    match Environment.variable("HOME") {
        .None => ".flock",
        .Some(home) => {
            let flockDir = joinPath(base: home, rel: ".flock");
            // ~/.flock already present (post-migration, or fresh) — use it.
            if Path(flockDir).isDirectory() {
                return flockDir
            }
            // One-time move of the legacy ~/.kestrel home.
            let kestrelDir = joinPath(base: home, rel: ".kestrel");
            if Path(kestrelDir).isDirectory() {
                match File.rename(Path(kestrelDir), to: Path(flockDir)) {
                    .Ok(_) => flockDir,
                    .Err(_) => kestrelDir
                }
            } else {
                flockDir
            }
        }
    }
}

/// Splits a path on "/" characters.
func splitOnSlash(s: String) -> Array[String] {
    var result = [];
    var start: Int64 = 0;
    var i: Int64 = 0;
    let len = s.bytes.count;

    while i < len {
        let byte = unsafe s.bytes(unchecked: i);
        if byte == 47 { // '/'
            if i > start {
                result.append(s.asSlice().subslice(from: start, to: i).toOwned())
            }
            start = i + 1
        }
        i = i + 1
    }

    if start < len {
        result.append(s.asSlice().subslice(from: start, to: len).toOwned())
    }

    result
}
