// Build-time grants: what a fetched dependency's [build] section may do.
//
// A registry package's flock.toml can run shell commands (`link-cmd`,
// `c-flags-cmd`), compile C (`c-sources`) and link system libraries
// (`link`), all on the developer's machine during `flock build`. None of
// that runs unless the root package grants it in `[grants]`:
//
//   [grants]
//   "kestrel/swoop" = ["build-exec", "link"]
//
// Only the root's manifest grants. A dependency's own `[grants]` is
// ignored, so a compromised update can't grant itself. Path dependencies
// and the root aren't checked: they're source the user already has on disk.

module flock.grants

import flock.error.(FlockError)
import flock.manifest.(BuildConfig, Grant)
import flock.graph.(DepNode)

/// Every build-time capability, as spelled in `[grants]`.
public func buildCapabilities() -> Array[String] {
    ["build-exec", "build-c", "link"]
}

/// The `[build]` keys in `build` that need `capability`; empty when none do.
func keysUsing(build: BuildConfig, capability: String) -> Array[String] {
    var keys: Array[String] = [];
    if capability == "build-exec" {
        if build.linkCmd.isSome { keys.append("link-cmd"); }
        if build.cFlagsCmd.isSome { keys.append("c-flags-cmd"); }
    } else if capability == "build-c" {
        if not build.cSources.isEmpty { keys.append("c-sources"); }
        if not build.cFlags.isEmpty { keys.append("c-flags"); }
    } else if capability == "link" {
        if not build.link.isEmpty { keys.append("link"); }
        if not build.linkPaths.isEmpty { keys.append("link-paths"); }
        if not build.frameworks.isEmpty { keys.append("frameworks"); }
    }
    keys
}

/// What `grants` gives the package named `key`.
func grantedTo(key: String, grants: Array[Grant]) -> Set[String] {
    var granted: Set[String] = [];
    for grant in grants {
        if grant.package != key { continue }
        for c in grant.capabilities { granted.insert(c.clone()); }
    }
    granted
}

/// Fails, before any build step runs, if a registry package in `nodes`
/// uses a build capability the root hasn't granted. The error lists every
/// such package at once, with a `[grants]` block that would allow them.
public func checkGrants(nodes: Array[DepNode], grants grants: Array[Grant]) -> () throws FlockError {
    for grant in grants {
        for c in grant.capabilities { try validateCapability(c, package: grant.package); }
    }
    var uses: Array[String] = [];
    var fix: Array[String] = [];
    for node in nodes {
        if not node.isRegistry { continue }
        let granted = grantedTo(node.key, grants);
        var wanted: Array[String] = [];
        var missing = false;
        for capability in buildCapabilities() {
            let keys = keysUsing(node.build, capability);
            if keys.isEmpty { continue }
            wanted.append("\"\(capability)\"");
            if granted.contains(capability) { continue }
            missing = true;
            uses.append("  \(node.key) \(node.version) uses \(capability) (\(keys.joined(by: ", ")))");
        }
        if missing { fix.append("\"\(node.key)\" = [\(wanted.joined(by: ", "))]"); }
    }
    if uses.isEmpty { return .Ok(()) }
    throw FlockError.NotGranted("\(uses.joined(by: "\n"))\nThese steps run on your machine during the build. If you trust these packages, add to flock.toml:\n\n[grants]\n\(fix.joined(by: "\n"))")
}

/// Rejects a capability name `[grants]` doesn't know, so a typo can't
/// silently grant nothing.
func validateCapability(name: String, package package: String) -> () throws FlockError {
    for c in buildCapabilities() {
        if c == name { return .Ok(()) }
    }
    throw FlockError.ManifestParse("grants.\"\(package)\": unknown capability '\(name)' (expected one of \(buildCapabilities().joined(by: ", ")))")
}
