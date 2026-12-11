// Source file discovery
//
// Recursively finds all .ks files in a package directory.

module flock.discover

import ignore.(Finder)

import flock.source.(joinPath)
import flock.error.(FlockError)
import flock.manifest.(BinDecl)

// ============================================================================
// BINARY TARGETS
// ============================================================================

/// A resolved binary target: the output `name` and the absolute `entry` source
/// file that supplies its `@main`.
public struct BinTarget: Cloneable {
    public var name: String
    public var entry: String

    public init(name name: String, entry entry: String) {
        self.name = name;
        self.entry = entry;
    }

    public func clone() -> BinTarget {
        BinTarget(name: self.name.clone(), entry: self.entry.clone())
    }
}

/// Discovers a package's binary targets, Cargo-style:
///   - `<src>/main.ks`        -> a bin named after the package
///   - `<src>/bin/*.ks`       -> one bin per direct child, named after the stem
///   - `[[bin]] { name, path }` -> overrides a convention bin of the same name,
///                                 or adds a new target (path relative to root)
///
/// Two targets resolving to the same name is a hard error (`DuplicateBinary`).
public func discoverBins(rootDir rootDir: String, sourceDir sourceDir: String, packageName packageName: String, bins bins: Array[BinDecl]) -> Array[BinTarget] throws FlockError {
    var result = [];
    let srcDir = joinPath(base: rootDir, rel: sourceDir);

    // src/main.ks -> default bin named after the package.
    let mainPath = joinPath(base: srcDir, rel: "main.ks");
    if Path(mainPath).exists() {
        result.append(BinTarget(name: packageName, entry: mainPath))
    }

    // src/bin/*.ks -> one bin each (direct children only).
    let binDir = joinPath(base: srcDir, rel: "bin");
    if Path(binDir).isDirectory() {
        let finder = Finder(in: Path(binDir)).matching("*.ks").maximumDepth(1);
        let files = match finder.files() {
            .Ok(files) => files,
            .Err(e) => throw FlockError.IoError("\(e)")
        };
        for file in files {
            let stem = file.stem ?? "";
            result.append(BinTarget(name: stem, entry: file.string))
        }
    }

    // Apply [[bin]] (Cargo merge): a decl whose name matches a convention bin
    // overrides it; a new name adds a target. Rebuild to avoid subscript-set.
    if bins.count > 0 {
        var merged = [];
        var i: Int64 = 0;
        while i < result.count {
            let target = unsafe result(unchecked: i);
            i = i + 1;
            if not declsContainName(bins: bins, name: target.name) {
                merged.append(target)
            }
        }
        i = 0;
        while i < bins.count {
            let decl = unsafe bins(unchecked: i);
            i = i + 1;
            merged.append(BinTarget(name: decl.name, entry: joinPath(base: rootDir, rel: decl.path)))
        }
        result = merged
    }

    // Reject duplicate names (e.g. package `foo` with both src/main.ks and
    // src/bin/foo.ks, or two [[bin]] entries sharing a name).
    var i: Int64 = 0;
    while i < result.count {
        var j = i + 1;
        while j < result.count {
            if unsafe result(unchecked: i).name == unsafe result(unchecked: j).name {
                throw FlockError.DuplicateBinary(unsafe result(unchecked: i).name)
            }
            j = j + 1
        }
        i = i + 1
    }

    .Ok(result)
}

/// True if any `[[bin]]` declaration carries the given name.
func declsContainName(bins bins: Array[BinDecl], name name: String) -> Bool {
    for element in bins {
        if element.name == name {
            return true
        }
    }
    false
}

// ============================================================================
// SOURCE DISCOVERY
// ============================================================================

/// Every .ks file under a package's source directory, in name order.
/// Hidden entries (starting with ".") and anything named "target" are
/// skipped without being walked into.
public func discoverSources(rootDir rootDir: String) -> Array[String] throws FlockError {
    let finder = Finder(in: Path(rootDir)).matching("**/*.ks").ignoring(rules: "target");
    let files = match finder.files() {
        .Ok(files) => files,
        .Err(e) => throw FlockError.IoError("\(e)")
    };
    var result = [];
    for file in files {
        result.append(file.string)
    }
    .Ok(result)
}
