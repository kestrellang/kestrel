// build, run, check, test and install.

module flock.cmd_build

import flock.error.(FlockError)
import flock.source.(joinPath, flockHome)
import flock.context.(Project, Location, locate, projectAt, projectsOf, currentDir, members)
import flock.graph.(ResolveOptions)
import flock.build.(BuildPlan, plan)
import flock.compiler.(build, check, compilerVersion)
import flock.discover.(BinTarget, discoverTests)
import flock.process.(runProgram)
import flock.store.(StoreSet)
import flock.cache.(fetchPackage)
import flock.registry.(isRegistryName, shortName, directoryName)
import flock.manifest.(readManifest)
import flock.source.(ResolvedPackage)
import semver.(Version, VersionReq)
import clutch.output.(status, statusQuiet, detail, error, formatElapsed)

/// Options shared by the commands that build.
public struct BuildOptions: Cloneable {
    public var release: Bool
    public var bin: String?
    public var offline: Bool
    /// Every member of the workspace, not just the current package.
    public var workspace: Bool

    public init() {
        self.release = false;
        self.bin = null;
        self.offline = false;
        self.workspace = false;
    }

    public func clone() -> BuildOptions {
        var o = BuildOptions();
        o.release = self.release;
        o.bin = self.bin.clone();
        o.offline = self.offline;
        o.workspace = self.workspace;
        o
    }

    func resolveOptions() -> ResolveOptions {
        var r = ResolveOptions();
        r.offline = self.offline;
        r
    }

    var profile: String { if self.release { "release" } else { "debug" } }
}

/// The projects a build-like command covers from the current directory.
public func targetProjects(workspace: Bool) -> Array[Project] throws FlockError {
    let location = try locate(currentDir());
    match location {
        .Package(p) => {
            if workspace and p.lockDir != p.rootDir {
                return members(p.lockDir, try readManifest(p.lockDir))
            }
            .Ok([p.clone()])
        },
        .Workspace(_, m) => .Ok(m.clone())
    }
}

// ============================================================================
// BUILD
// ============================================================================

/// `flock build`: every selected binary of every selected package.
public func buildCommand(options: BuildOptions) -> () throws FlockError {
    let watch = Stopwatch.start();
    for project in try targetProjects(options.workspace) {
        let p = try plan(project, options: options.resolveOptions());
        if p.bins.isEmpty {
            // A library: check it compiles.
            status("Checking", p.title);
            try check(p.shared);
            continue
        }
        for bin in try selectBins(p, options.bin, all: options.workspace) {
            status("Compiling", "\(p.title) (\(bin.name), \(options.profile))");
            let output = joinPath(base: project.rootDir, rel: bin.name);
            try build(p.unit([bin.entry.clone()]), output: output, release: options.release);
        }
    }
    status("Finished", "\(options.profile) in \(formatElapsed(watch.elapsed))");
    .Ok(())
}

/// `flock run`: build one binary into target/flock and run it with `args`.
/// Returns the program's exit code.
public func runCommand(options: BuildOptions, args: Array[String]) -> Int32 throws FlockError {
    let watch = Stopwatch.start();
    let project = try singleProject();
    let p = try plan(project, options: options.resolveOptions());
    let bin = try selectBin(p.bins, options.bin, packageName: project.package.name.clone());
    let dir = joinPath(base: project.targetDir, rel: options.profile);
    if let .Err(e) = Directory.createAll(Path(dir)) {
        throw FlockError.IoError("cannot create \(dir): \(e)")
    }
    let output = joinPath(base: dir, rel: bin.name);
    status("Compiling", "\(p.title) (\(bin.name), \(options.profile))");
    try build(p.unit([bin.entry.clone()]), output: output.clone(), release: options.release);
    status("Finished", "\(options.profile) in \(formatElapsed(watch.elapsed))");
    status("Running", "\(bin.name)\(if args.isEmpty { "" } else { " " + args.joined(by: " ") })");
    runProgram(output, args)
}

/// `flock check`: type-check every package without building.
public func checkCommand(options: BuildOptions) -> () throws FlockError {
    let watch = Stopwatch.start();
    for project in try targetProjects(options.workspace) {
        let p = try plan(project, options: options.resolveOptions());
        var sources = p.shared.clone();
        for bin in p.bins { sources.append(bin.entry.clone()); }
        status("Checking", p.title);
        try check(sources);
    }
    status("Finished", "check in \(formatElapsed(watch.elapsed))");
    .Ok(())
}

// ============================================================================
// TEST
// ============================================================================

/// `flock test`: build and run each test program under tests/. A test fails
/// when it exits non-zero or prints a line starting with `FAIL`. Returns
/// the number of failed tests.
public func testCommand(options: BuildOptions, filter filter: String?) -> Int64 throws FlockError {
    let watch = Stopwatch.start();
    var passed: Int64 = 0;
    var failed = Array[String]();
    for project in try targetProjects(options.workspace) {
        let tests = try discoverTests(rootDir: project.rootDir);
        if tests.entries.isEmpty { continue }
        var resolveOptions = options.resolveOptions();
        resolveOptions.includeDev = true;
        let p = try plan(project, options: resolveOptions);
        let dir = joinPath(base: project.targetDir, rel: "test");
        if let .Err(e) = Directory.createAll(Path(dir)) {
            throw FlockError.IoError("cannot create \(dir): \(e)")
        }
        for test in tests.entries {
            if let some f = filter {
                if not test.name.contains(f) { continue }
            }
            var extra = tests.helpers.clone();
            extra.append(test.entry.clone());
            status("Compiling", "\(p.title) test \(test.name)");
            let output = joinPath(base: dir, rel: test.name);
            try build(p.unit(extra), output: output.clone(), release: options.release);
            status("Running", "tests/\(test.name).ks");
            let (ok, summary) = try runTest(output);
            if ok {
                statusQuiet("ok", "\(test.name)\(summary)");
                passed = passed + 1;
            } else {
                error("\(test.name) failed\(summary)");
                failed.append("\(project.package.name)/\(test.name)");
            }
        }
    }
    if passed == 0 and failed.isEmpty {
        statusQuiet("Finished", "no tests found (add tests/*.ks files with an @main)");
        return .Ok(0)
    }
    status("Finished", "\(passed) passed, \(failed.count) failed in \(formatElapsed(watch.elapsed))");
    for f in failed { detail("failed: \(f)"); }
    .Ok(failed.count)
}

/// Runs one test binary, echoing its output. Returns whether it passed and
/// a `(N checks, M failed)` note when it printed PASS/FAIL lines.
func runTest(path: String) -> (Bool, String) throws FlockError {
    var command = Command(path.clone());
    let output = match command.output() {
        .Ok(o) => o,
        .Err(e) => throw FlockError.IoError("cannot run \(path): \(e)")
    };
    let text = output.standardOutputText() ?? "";
    let errText = output.standardErrorText() ?? "";
    var pass: Int64 = 0;
    var fail: Int64 = 0;
    for line in text.lines {
        if line.starts(with: "PASS") { pass = pass + 1; }
        if line.starts(with: "FAIL") { fail = fail + 1; }
    }
    let ok = output.status.isSuccess and fail == 0;
    // Passing output stays quiet unless it is short; failures show everything.
    if not ok {
        print(text);
        eprint(errText);
    }
    let summary = if pass + fail > 0 { " (\(pass + fail) checks, \(fail) failed)" } else { "" };
    .Ok((ok, summary))
}

// ============================================================================
// INSTALL
// ============================================================================

/// `flock install [target]`: build binaries optimized and copy them into
/// ~/.flock/bin. `target` is a registry `org/pkg[@req]`, a local path, or
/// nothing for the current package.
public func installCommand(target: String?, options: BuildOptions, force force: Bool) -> () throws FlockError {
    let watch = Stopwatch.start();
    let project = try installProject(target, offline: options.offline);
    var resolution = options.resolveOptions();
    if let some t = target {
        resolution.installingRegistryPackage = isRegistryName(name: t) and not Path(t).isDirectory();
    }
    let p = try plan(project, options: resolution);
    if p.bins.isEmpty { throw FlockError.NoBinaryTargets(project.package.name.clone()) }
    let targets = match options.bin {
        some name => [try selectBin(p.bins, .Some(name.clone()), packageName: project.package.name.clone())],
        null => p.bins.clone()
    };
    let binDir = joinPath(base: flockHome(), rel: "bin");
    if let .Err(e) = Directory.createAll(Path(binDir)) {
        throw FlockError.IoError("cannot create \(binDir): \(e)")
    }
    for bin in targets {
        if bin.name == "flock" or bin.name == "kestrel" or bin.name == "jessup" or bin.name == "kestrel-lsp" {
            throw FlockError.IoError("refusing to install a binary named '\(bin.name)' (it would shadow the toolchain)")
        }
        let dest = joinPath(base: binDir, rel: bin.name);
        if Path(dest).exists() and not force { throw FlockError.BinaryExists(bin.name.clone()) }
        status("Compiling", "\(p.title) (\(bin.name), \(options.profile))");
        let tmp = "\(dest).tmp";
        try build(p.unit([bin.entry.clone()]), output: tmp.clone(), release: options.release);
        if let .Err(e) = File.rename(Path(tmp), to: Path(dest.clone())) {
            throw FlockError.IoError("cannot move the binary into \(binDir): \(e)")
        }
        status("Installed", "\(bin.name) -> \(dest)");
    }
    status("Finished", "\(options.profile) in \(formatElapsed(watch.elapsed))");
    printPathHint(binDir);
    .Ok(())
}

/// The project `flock install` builds.
func installProject(target: String?, offline offline: Bool) -> Project throws FlockError {
    guard let some t = target else { return singleProject() }
    if not isRegistryName(name: t) or Path(t).isDirectory() {
        return projectAt(Path(t).canonical().map({ it.string }) ?? t.clone())
    }
    // org/pkg or org/pkg@req
    var name = t.clone();
    var req = VersionReq.any;
    if let some at = t.asSlice().firstIndex(of: "@") {
        name = t.asSlice().subslice(from: 0, to: at.value).toOwned();
        req = try VersionReq.parse(t.asSlice().subslice(from: at.value + 1, to: t.bytes.count).toOwned());
    }
    let stores = try StoreSet.load(projectUrl: null);
    guard let some (store, versions) = try stores.find(name, pinned: null) else {
        throw FlockError.DependencyNotFound("\(name) isn't in any store")
    }
    var chosen: Version? = null;
    var checksum: String? = null;
    for v in versions {
        if req.matches(v.version) { chosen = .Some(v.version.clone()); checksum = v.checksum.clone(); break }
    }
    guard let some version = chosen else {
        throw FlockError.DependencyNotFound("no version of \(name) matches \(req)")
    }
    let fetched = try fetchPackage(store, name, version: version, expected: checksum, offline: offline, direct: true, compiler: compilerVersion());
    var project = try projectAt(fetched.dir);
    // Keep the lock and build files out of the shared cache directory.
    project.lockDir = joinPath(base: flockHome(), rel: "install/\(directoryName(name))");
    if let .Err(e) = Directory.createAll(Path(project.lockDir)) {
        throw FlockError.IoError("cannot create \(project.lockDir): \(e)")
    }
    .Ok(project)
}

// ============================================================================
// HELPERS
// ============================================================================

/// The one package a command needs (run, install); a workspace root names
/// none, so it is an error there.
public func singleProject() -> Project throws FlockError {
    match try locate(currentDir()) {
        .Package(p) => .Ok(p),
        .Workspace(dir, _) => .Err(FlockError.ManifestParse("\(dir) is a workspace root; run this inside a member package"))
    }
}

/// The binaries `flock build` builds: the `--bin` one, else all of them.
func selectBins(p: BuildPlan, name: String?, all all: Bool) -> Array[BinTarget] throws FlockError {
    match name {
        some n => .Ok([try selectBin(p.bins, .Some(n.clone()), packageName: p.project.package.name.clone())]),
        null => .Ok(p.bins.clone())
    }
}

/// Picks one binary: the `--bin` one, the only one, or the one named
/// after the package.
public func selectBin(bins: Array[BinTarget], name: String?, packageName packageName: String) -> BinTarget throws FlockError {
    if bins.isEmpty { throw FlockError.NoBinaryTargets(packageName) }
    if let some n = name {
        for b in bins {
            if b.name == n { return .Ok(b.clone()) }
        }
        throw FlockError.BinNotFound(n.clone())
    }
    if bins.count == 1 { return .Ok(bins(0).clone()) }
    for b in bins {
        if b.name == shortName(packageName) { return .Ok(b.clone()) }
    }
    .Err(FlockError.AmbiguousBinary(bins.map({ it.name.clone() }).joined(by: ", ")))
}

/// Tells the person to put ~/.flock/bin on PATH when it isn't.
func printPathHint(binDir: String) {
    let path = Environment.variable("PATH") ?? "";
    for segment in path.split(by: ":") {
        if segment == binDir { return }
    }
    detail("\(binDir) isn't on your PATH; add it with:");
    detail("    export PATH=\"$HOME/.flock/bin:$PATH\"");
}
