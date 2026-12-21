// Registry package names: `org/pkg`.

module flock.registry


// ============================================================================
// PACKAGE NAMING
// ============================================================================

/// Splits "org/pkg" into (org, pkg). Returns None if no slash found.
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
