// Turning a project into what the compiler needs: resolve dependencies,
// record them in flock.lock, find each package's sources, compile C
// sources, and collect link flags.

module flock.build

import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.context.(Project)
import flock.graph.(DepNode, Resolution, ResolveOptions, resolve)
import flock.discover.(discoverSources, discoverBins, BinTarget)
import flock.compiler.(CompileUnit)
import flock.process.(runProgram, shellOutput)
import flock.lock.(LockFile)
import flock.grants.(checkGrants)
import crypto.digest.(SHA256)
import clutch.output.(status)

/// Everything needed to build a project's binaries.
public struct BuildPlan: Cloneable {
    public var project: Project
    public var resolution: Resolution
    /// Every package's library sources, dependencies first. No package's
    /// bin entries are here, so a dependency's `@main` can't leak in.
    public var shared: Array[String]
    /// The project's own binary targets.
    public var bins: Array[BinTarget]
    public var linkLibs: Array[String]
    public var linkPaths: Array[String]
    public var frameworks: Array[String]

    public init(project project: Project, resolution resolution: Resolution) {
        self.project = project;
        self.resolution = resolution;
        self.shared = [];
        self.bins = [];
        self.linkLibs = [];
        self.linkPaths = [];
        self.frameworks = [];
    }

    public func clone() -> BuildPlan {
        var p = BuildPlan(project: self.project.clone(), resolution: self.resolution.clone());
        p.shared = self.shared.clone();
        p.bins = self.bins.clone();
        p.linkLibs = self.linkLibs.clone();
        p.linkPaths = self.linkPaths.clone();
        p.frameworks = self.frameworks.clone();
        p
    }

    /// The compile unit for the shared sources plus `extra` (a bin entry,
    /// or a test and its helpers).
    public func unit(extra: Array[String]) -> CompileUnit {
        var sources = self.shared.clone();
        for s in extra { sources.append(s.clone()); }
        CompileUnit(sources: sources, linkLibs: self.linkLibs.clone(), linkPaths: self.linkPaths.clone(), frameworks: self.frameworks.clone())
    }

    /// `<name> v<version>` of the project, for status lines.
    public var title: String {
        "\(self.project.package.name) v\(self.project.package.version)"
    }
}

/// Resolves `project` and prepares its build. Writes flock.lock when the
/// resolution changed it.
public func plan(project: Project, options options: ResolveOptions) -> BuildPlan throws FlockError {
    let stores = try project.stores();
    let oldLock = try project.lock();
    let resolution = try resolve(root: project.package, stores: stores, lock: oldLock, options: options, lockDir: project.lockDir);
    let newLock = mergedLock(oldLock, resolution.lock, project);
    if newLock.render() != oldLock.render() {
        let count = resolution.nodes.count - 1;
        status("Locking", "\(count) package\(if count == 1 { "" } else { "s" })");
        try newLock.write(project.lockPath);
    }

    // Before any dependency's build step runs.
    try checkGrants(resolution.nodes, grants: project.manifest.grants);
    var plan = BuildPlan(project: project.clone(), resolution: resolution.clone());
    for node in resolution.nodes {
        try addNode(plan, node);
    }
    plan.bins = try discoverBins(rootDir: project.rootDir, sourceDir: project.manifest.package.source, packageName: project.package.name.clone(), bins: project.manifest.bins);
    .Ok(plan)
}

/// The lock to write. In a workspace the lock is shared, so entries other
/// members need are kept; a lone package's lock is exactly its resolution.
func mergedLock(old: LockFile, new: LockFile, project: Project) -> LockFile {
    if project.lockDir == project.rootDir { return new.clone() }
    var merged = new.clone();
    for entry in old.packages {
        var present = false;
        for e in new.packages {
            if e.name == entry.name { present = true; break }
        }
        if not present { merged.packages.append(entry.clone()); }
    }
    merged
}

/// Adds one package's sources, C objects and link flags to `plan`.
func addNode(mutating plan: BuildPlan, node: DepNode) -> () throws FlockError {
    let srcDir = joinPath(base: node.rootDir, rel: node.sourceDir);
    let sources = try discoverSources(rootDir: srcDir);
    var entries: Set[String] = [];
    for target in try discoverBins(rootDir: node.rootDir, sourceDir: node.sourceDir, packageName: node.name.clone(), bins: node.bins) {
        entries.insert(target.entry.clone());
    }
    var libCount: Int64 = 0;
    for s in sources {
        if entries.contains(s) { continue }
        plan.shared.append(s.clone());
        libCount = libCount + 1;
    }
    // A dependency must have a library; the root builds its own binaries.
    if not node.isRoot and libCount == 0 {
        throw FlockError.NoLibraryTarget(node.key.clone())
    }

    let build = node.build.clone();
    var cFlags = build.cFlags.clone();
    if let some script = build.cFlagsCmd {
        for flag in splitWhitespace(try shellOutput(script, node.rootDir)) { cFlags.append(flag); }
    }
    let objectDir = joinPath(base: plan.project.targetDir, rel: "c/\(sanitize(node.key))");
    for cSource in build.cSources {
        let object = try compileC(joinPath(base: node.rootDir, rel: cSource), objectDir: objectDir, flags: cFlags);
        // A leading ':' tells the compiler this is an object file, not a library name.
        plan.linkLibs.append(":\(object)");
    }

    if let some script = build.linkCmd {
        let flags = splitWhitespace(try shellOutput(script, node.rootDir));
        var i: Int64 = 0;
        while i < flags.count {
            let flag = flags(i).clone();
            i = i + 1;
            if flag == "-framework" and i < flags.count {
                plan.frameworks.append(flags(i).clone());
                i = i + 1;
            } else if flag.starts(with: "-l") {
                plan.linkLibs.append(flag.asSlice().subslice(from: 2, to: flag.bytes.count).toOwned());
            } else if flag.starts(with: "-L") {
                plan.linkPaths.append(flag.asSlice().subslice(from: 2, to: flag.bytes.count).toOwned());
            }
        }
    }
    for lib in build.link { plan.linkLibs.append(lib.clone()); }
    for path in build.linkPaths { plan.linkPaths.append(joinPath(base: node.rootDir, rel: path)); }
    for fw in build.frameworks { plan.frameworks.append(fw.clone()); }
    .Ok(())
}

/// Compiles one C file into `objectDir` and returns the object's path. The
/// object is reused while the source and flags are unchanged: a `.stamp`
/// beside it holds the SHA-256 of both.
func compileC(source: String, objectDir objectDir: String, flags flags: Array[String]) -> String throws FlockError {
    if let .Err(e) = Directory.createAll(Path(objectDir)) {
        throw FlockError.IoError("cannot create \(objectDir): \(e)")
    }
    let base = Path(source).name ?? "source.c";
    let object = joinPath(base: objectDir, rel: "\(base).o");
    let stampPath = "\(object).stamp";
    let content = match File.readBytes(Path(source)) {
        .Ok(b) => b,
        .Err(e) => throw FlockError.IoError("cannot read \(source): \(e)")
    };
    var hasher = SHA256();
    hasher.update(content.asSlice());
    hasher.update(flags.joined(by: " ").bytes.asSlice());
    let stamp = hasher.finalize().hexString;
    if Path(object).exists() {
        if let .Ok(old) = File.readText(Path(stampPath)) {
            if old.trimmed() == stamp { return .Ok(object) }
        }
    }
    status("Compiling", base);
    var args = ["-c"];
    for f in flags { args.append(f.clone()); }
    args.append(source);
    args.append("-o");
    args.append(object.clone());
    let code = try runProgram("cc", args);
    if code != 0 { throw FlockError.CompilerFailed(code) }
    let _ = File.writeText(Path(stampPath), stamp);
    .Ok(object)
}

/// `key` usable as one directory name: `kestrel/swoop` becomes `kestrel-swoop`.
func sanitize(key: String) -> String {
    key.replaced("/", with: "-")
}

/// Splits on spaces, tabs and newlines.
public func splitWhitespace(text: String) -> Array[String] {
    var result = Array[String]();
    for word in text.words {
        result.append(word.toOwned());
    }
    result
}
