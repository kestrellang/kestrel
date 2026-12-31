// Source file discovery
//
// Recursively finds all .ks files in a package directory.

module flock.discover

import ignore.(Finder)

import flock.source.(joinPath)
import flock.error.(FlockError)
import flock.manifest.(BinDecl)
import flock.registry.(shortName)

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
///   - `<src>/main.ks`        -> a bin named after the package (`jpeg` for
///                               `images/jpeg`)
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
        result.append(BinTarget(name: shortName(packageName), entry: mainPath))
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

// ============================================================================
// TEST DISCOVERY
// ============================================================================

/// A package's tests: `tests/*.ks` files with an `@main` are test programs;
/// the other `.ks` files there are helpers compiled into every one of them.
public struct TestFiles: Cloneable {
    public var entries: Array[BinTarget]
    public var helpers: Array[String]

    public init(entries entries: Array[BinTarget], helpers helpers: Array[String]) {
        self.entries = entries;
        self.helpers = helpers;
    }

    public func clone() -> TestFiles {
        TestFiles(entries: self.entries.clone(), helpers: self.helpers.clone())
    }
}

/// Finds the test programs and helpers directly under `<rootDir>/tests`.
public func discoverTests(rootDir rootDir: String) -> TestFiles throws FlockError {
    var entries = Array[BinTarget]();
    var helpers = Array[String]();
    let testsDir = joinPath(base: rootDir, rel: "tests");
    if not Path(testsDir).isDirectory() { return .Ok(TestFiles(entries: entries, helpers: helpers)) }
    let files = match Finder(in: Path(testsDir)).matching("*.ks").maximumDepth(1).files() {
        .Ok(f) => f,
        .Err(e) => throw FlockError.IoError("\(e)")
    };
    for file in files {
        let text = File.readText(file) ?? "";
        if hasMainAttribute(text) {
            entries.append(BinTarget(name: file.stem ?? "test", entry: file.string));
        } else {
            helpers.append(file.string);
        }
    }
    .Ok(TestFiles(entries: entries, helpers: helpers))
}

/// True if a line of `text` starts with `@main` (ignoring indentation).
func hasMainAttribute(text: String) -> Bool {
    for line in text.lines {
        if line.trimmed().starts(with: "@main") { return true }
    }
    false
}
