// Dependency specification types

module flock.dependency

import quill.value.(Value)
import flock.error.(FlockError)
import semver.(VersionReq)

// ============================================================================
// DEPENDENCY SPEC
// ============================================================================

/// How a dependency is specified in flock.toml.
public enum DependencySpec: Cloneable {
    /// Local path dependency: { path = "../quill" }
    case Path(String)
    /// Registry dependency with version constraint: "^1.0.0" (future)
    case Registry(VersionReq)

    public func clone() -> DependencySpec {
        match self {
            .Path(s) => .Path(s.clone()),
            .Registry(c) => .Registry(c.clone())
        }
    }
}

// ============================================================================
// DEPENDENCY
// ============================================================================

/// A single dependency declaration from [dependencies] in flock.toml.
public struct Dependency: Cloneable {
    public var name: String
    public var spec: DependencySpec
    /// The store a registry dependency must come from (`store = "work"`);
    /// null searches the stores in order.
    public var store: String?

    public init(name name: String, spec spec: DependencySpec) {
        self.name = name;
        self.spec = spec;
        self.store = null;
    }

    public func clone() -> Dependency {
        var d = Dependency(name: self.name.clone(), spec: self.spec.clone());
        d.store = self.store.clone();
        d
    }
}

// ============================================================================
// PARSING
// ============================================================================

/// Parses the [dependencies] table from a quill Value.
/// Each entry is either a string version or an object with a "path" key.
public func parseDependencies(depsValue depsValue: Value) -> Array[Dependency] throws FlockError {
    match depsValue.asObject() {
        .None => .Ok([]),
        .Some(obj) => {
            var result = [];

            for (key, val) in obj.iter() {
                match parseSingleDep(name: key, value: val) {
                    .Ok(dep) => result.append(dep),
                    .Err(e) => throw e
                }
            }

            .Ok(result)
        }
    }
}

/// Parses a single dependency value.
func parseSingleDep(name name: String, value value: Value) -> Dependency throws FlockError {
    // String value: version constraint (e.g. "^1.0.0")
    match value.asString() {
        .Some(versionStr) => {
            let constraint = try VersionReq.parse(versionStr);
            return .Ok(Dependency(name: name, spec: DependencySpec.Registry(constraint)))
        },
        .None => {}
    }

    // Object value: look for "path" key
    match value.value(for: "path") {
        .Some(pathVal) => {
            match pathVal.asString() {
                .Some(pathStr) => return .Ok(Dependency(
                    name: name,
                    spec: DependencySpec.Path(pathStr)
                )),
                .None => throw FlockError.ManifestParse(
                    "dependency '" + name + "' path must be a string"
                )
            }
        },
        .None => {}
    }

    // Object value: look for "version" key
    match value.value(for: "version") {
        .Some(versionVal) => {
            match versionVal.asString() {
                .Some(versionStr) => {
                    let constraint = try VersionReq.parse(versionStr);
                    var dep = Dependency(name: name, spec: DependencySpec.Registry(constraint));
                    dep.store = value.value(for: "store").andThen { it.asString() };
                    return .Ok(dep)
                },
                .None => throw FlockError.ManifestParse(
                    "dependency '" + name + "' version must be a string"
                )
            }
        },
        .None => {}
    }

    .Err(FlockError.ManifestParse(
        "dependency '" + name + "' must be a version string or object with 'path' or 'version'"
    ))
}
