// Compiler invocation.
//
// The kestrel binary has `build` and `dump`; flock builds `run` (build to a
// temporary file, then run it) and `check` (`dump diagnostics`) on top.
// The compiler is `$KESTREL` when set, else `kestrel` from PATH.

module flock.compiler

import flock.error.(FlockError)
import flock.process.(runProgram, programOutput)
import semver.(Version, VersionReq)

/// What to compile and link.
public struct CompileUnit: Cloneable {
    /// Every .ks file, dependencies first.
    public var sources: Array[String]
    /// Libraries to link (`-l`); a leading `:` names an object file.
    public var linkLibs: Array[String]
    /// Library search paths (`-L`).
    public var linkPaths: Array[String]
    /// macOS frameworks (`--framework`).
    public var frameworks: Array[String]

    public init(sources sources: Array[String], linkLibs linkLibs: Array[String], linkPaths linkPaths: Array[String], frameworks frameworks: Array[String]) {
        self.sources = sources;
        self.linkLibs = linkLibs;
        self.linkPaths = linkPaths;
        self.frameworks = frameworks;
    }

    public func clone() -> CompileUnit {
        CompileUnit(sources: self.sources.clone(), linkLibs: self.linkLibs.clone(), linkPaths: self.linkPaths.clone(), frameworks: self.frameworks.clone())
    }
}

/// The compiler to run.
public func compilerPath() -> String {
    Environment.variable("KESTREL") ?? "kestrel"
}

/// The compiler's version from `kestrel --version` ("kestrel 0.20.0"),
/// without its pre-release part, so a nightly of 0.21.0 counts as 0.21.0
/// (as Cargo treats `rust-version`). Null when it can't be run or read;
/// then nothing is checked.
public func compilerVersion() -> Version? {
    guard let .Ok(text) = programOutput(compilerPath(), ["--version"]) else { return null }
    for word in text.words {
        guard let .Ok(v) = Version.parse(word) else { continue }
        return Version(major: v.major, minor: v.minor, patch: v.patch)
    }
    null
}

/// Whether `compiler` satisfies a package's `kestrel` requirement.
public func compilerSatisfies(requirement: VersionReq, compiler: Version) -> Bool {
    requirement.matches(compiler)
}

/// Builds `unit` into the executable `output`. `release` passes `-O 2`.
public func build(unit: CompileUnit, output output: String, release release: Bool) -> () throws FlockError {
    var args = ["build"];
    if release {
        args.append("-O");
        args.append("2");
    }
    for s in unit.sources { args.append(s.clone()); }
    args.append("-o");
    args.append(output);
    for lib in unit.linkLibs { args.append("-l"); args.append(lib.clone()); }
    for path in unit.linkPaths { args.append("-L"); args.append(path.clone()); }
    for fw in unit.frameworks { args.append("--framework"); args.append(fw.clone()); }
    let code = try runProgram(compilerPath(), args);
    if code != 0 { throw FlockError.CompilerFailed(code) }
    .Ok(())
}

/// Type-checks `sources` without building (`kestrel dump diagnostics`).
public func check(sources: Array[String]) -> () throws FlockError {
    var args = ["dump", "diagnostics"];
    for s in sources { args.append(s.clone()); }
    let code = try runProgram(compilerPath(), args);
    if code != 0 { throw FlockError.CompilerFailed(code) }
    .Ok(())
}
