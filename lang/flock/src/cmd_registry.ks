// search, info, store, cache: commands about where packages come from.

module flock.cmd_registry

import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.store.(Store, StoreSet, StoreLocation, PackageDetails, addStore, removeStore, configPath)
import flock.cmd_deps.(searchAll)
import flock.cache.(cacheRoot, cacheSize, cleanCache)
import clutch.output.(status, statusQuiet, detail, warning, formatBytes, printTable)

// ============================================================================
// SEARCH AND INFO
// ============================================================================

/// `flock search <query>`: matching packages from every store.
public func searchCommand(query: String, store store: String?) -> () throws FlockError {
    let stores = try StoreSet.load(projectUrl: null);
    var any = false;
    var rows = [["PACKAGE", "VERSION", "STORE", "DESCRIPTION"]];
    for s in stores.stores {
        if let some p = store {
            if s.name != p { continue }
        }
        match s.search(query) {
            .Ok(found) => {
                for r in found {
                    rows.append([r.name.clone(), "\(r.version)", r.store.clone(), r.description.clone()]);
                    any = true;
                }
            },
            .Err(e) => warning("\(s.name): \(e.description())")
        };
    }
    if not any {
        statusQuiet("Finished", "nothing matches \"\(query)\"");
        return .Ok(())
    }
    printTable(rows);
    .Ok(())
}

/// `flock info <org/pkg>`: a package's description, links and versions.
public func infoCommand(name: String, store store: String?) -> () throws FlockError {
    let stores = try StoreSet.load(projectUrl: null);
    let details = try findDetails(name, stores, store);
    guard let some newest = details.versions.first else {
        throw FlockError.DependencyNotFound("\(name) has no versions")
    }
    var heading = "\(details.name) \(newest.version)";
    if let some l = details.license { heading.append("  ·  \(l)"); }
    heading.append("  ·  store \(details.store)");
    println(heading);
    if let some d = details.description { println("  \(d)"); }
    if let some r = details.renamedTo { println("  renamed to: \(r)"); }
    if let some r = details.repository { println("  repository: \(r)"); }
    if let some k = newest.kestrel { println("  needs kestrel: \(k)"); }
    var shown = Array[String]();
    for v in details.versions {
        if shown.count == 10 { shown.append("… (\(details.versions.count) in all)"); break }
        shown.append("\(v.version)");
    }
    println("  versions: \(shown.joined(by: ", "))");
    if not newest.dependencies.isEmpty {
        let deps = newest.dependencies.map({ "\(it.0) \(it.1)" }).joined(by: ", ");
        println("  depends on: \(deps)");
    }
    println("  add it: flock add \(details.renamedTo ?? details.name)");
    .Ok(())
}

/// The package's details from the named store or the first that has it.
public func findDetails(name: String, stores: StoreSet, pinned: String?) -> PackageDetails throws FlockError {
    for s in stores.stores {
        if let some p = pinned {
            if s.name != p { continue }
        }
        if let some d = try s.details(of: name) { return .Ok(d) }
    }
    .Err(FlockError.DependencyNotFound("\(name) isn't in any store"))
}

// ============================================================================
// STORES
// ============================================================================

/// `flock store list`.
public func storeListCommand() -> () throws FlockError {
    let stores = try StoreSet.load(projectUrl: null);
    var rows = [["", "NAME", "LOCATION", "PUBLISH AUTH"]];
    for (i, s) in stores.stores.iter().enumerate() {
        rows.append([if i == 0 { "●" } else { " " }, s.name.clone(), s.address, s.authDescription]);
    }
    printTable(rows);
    detail("configured in \(configPath())");
    .Ok(())
}

/// `flock store add <name> <url-or-directory> [--token-env VAR]`.
public func storeAddCommand(name: String, location: String, tokenEnv tokenEnv: String?) -> () throws FlockError {
    let loc = if location.starts(with: "http://") or location.starts(with: "https://") {
        StoreLocation.Http(location.trimmedEnd(where: { it == '/' }).toOwned())
    } else {
        // A directory store: made absolute, and created if it doesn't exist.
        let absolute = if location.starts(with: "/") { location.clone() } else {
            joinPath(base: Environment.currentDirectory().map({ it.string }) ?? ".", rel: location)
        };
        if let .Err(e) = Directory.createAll(Path(absolute.clone())) {
            throw FlockError.IoError("cannot create \(absolute): \(e)")
        }
        StoreLocation.Directory(absolute)
    };
    let store = Store(name: name.clone(), location: loc, tokenEnv: tokenEnv);
    try addStore(store.clone());
    status("Added", "store \(name) (\(store.address))");
    .Ok(())
}

/// `flock store remove <name>`.
public func storeRemoveCommand(name: String) -> () throws FlockError {
    let removed = try removeStore(name);
    if not removed {
        throw FlockError.RegistryError("no store named '\(name)' in \(configPath())")
    }
    status("Removed", "store \(name)");
    .Ok(())
}

// ============================================================================
// CACHE
// ============================================================================

/// `flock cache`: where the package cache is and how big it is.
public func cacheInfoCommand() -> () throws FlockError {
    let (bytes, packages) = cacheSize();
    println("\(cacheRoot())");
    println("  \(packages) package\(if packages == 1 { "" } else { "s" }), \(formatBytes(bytes))");
    .Ok(())
}

/// `flock cache clean`: deletes the package cache. Packages are fetched
/// again, and checked against flock.lock, the next time they're needed.
public func cacheCleanCommand() -> () throws FlockError {
    let (bytes, packages) = cacheSize();
    try cleanCache();
    status("Removed", "\(packages) cached package\(if packages == 1 { "" } else { "s" }) (\(formatBytes(bytes)))");
    .Ok(())
}
