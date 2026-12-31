// Registry package names: `org/pkg`, or `org/family/pkg` for a package that
// belongs with another (`kestrel/images/jpeg`). A `[package] name` is the
// part after the org.

module flock.registry


// ============================================================================
// PACKAGE NAMING
// ============================================================================

/// Splits "org/pkg" into (org, pkg) at the first slash, so the pkg of
/// "kestrel/images/jpeg" is "images/jpeg". Returns None if no slash found.
public func splitPackageName(name name: String) -> (String, String)? {
    var i: Int64 = 0;
    while i < name.bytes.count {
        if unsafe name.bytes(unchecked: i) == 47 {
            let org = name.asSlice().subslice(from: 0, to: i).toOwned();
            let pkg = name.asSlice().subslice(from: i + 1, to: name.bytes.count).toOwned();
            return .Some((org, pkg))
        }
        i = i + 1
    }
    .None
}

/// Returns true if the name contains a slash (i.e., is an org/pkg name).
public func isRegistryName(name name: String) -> Bool {
    for element in name.bytes {
        if element == 47 {
            return true
        }
    }
    false
}

/// The part of a name after its last slash: "jpeg" for "images/jpeg". A
/// package's default binary is named after it.
public func shortName(name: String) -> String {
    name.split(by: "/").collect().last.map({ it.toOwned() }) ?? name.clone()
}

/// `org/pkg` as one directory name: "kestrel-swoop". A slash inside the pkg
/// becomes `+` ("kestrel-images+jpeg"), which no package name has, so
/// "images/jpeg" and "images-jpeg" stay apart.
public func directoryName(name: String) -> String {
    guard let some (org, pkg) = splitPackageName(name: name) else { return name.clone() }
    "\(org)-\(pkg.replaced("/", with: "+"))"
}
