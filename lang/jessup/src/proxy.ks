// Which toolchain applies where, and the proxies that make `kestrel`,
// `flock`, `kestrel-lsp` and `kestrel-doc` follow it.
//
// ~/.jessup/bin/kestrel (and the others) are links to jessup itself. When
// jessup starts under one of those names it picks the toolchain, first
// match wins:
//
//   1. `+name` as the first argument        kestrel +nightly build …
//   2. KESTREL_TOOLCHAIN
//   3. the nearest .kestrel-toolchain file, or flock.toml with
//      `[package] toolchain = "…"`, in this directory or a parent
//   4. the default (`jessup default`)
//
// and runs that toolchain's binary with KESTREL_TOOLCHAIN set to it, so the
// compiler flock starts comes from the same toolchain.

module jessup.proxy

import clutch.output.(error, help)
import jessup.error.(JessupError)
import jessup.config.(binDir, readConfig, readToml, stringAt)
import jessup.files.(createDirectory, replaceLink, removeFile, toolchainBinaries)
import jessup.toolchain.(Toolchain, findInstalled)

/// The name of a per-directory pin file.
public let pinFile: String = ".kestrel-toolchain"

// ============================================================================
// RESOLVING
// ============================================================================

/// A toolchain request and where it came from, for messages.
public struct Request: Cloneable {
    public var spec: String
    public var source: String

    public func clone() -> Request { Request(spec: self.spec.clone(), source: self.source.clone()) }
}

/// What applies in `directory`, given an optional `+name` override.
public func activeRequest(directory: String, override: String?) -> Request? {
    if let some name = override { return Request(spec: name, source: "+\(name)") }
    if let some name = Environment.variable("KESTREL_TOOLCHAIN") {
        if not name.isEmpty { return Request(spec: name, source: "KESTREL_TOOLCHAIN") }
    }
    if let some pinned = pinIn(directory) { return pinned }
    let config = readConfig();
    if config.defaultChannel.isEmpty { return null }
    Request(spec: config.defaultChannel, source: "the default")
}

/// The nearest pin at or above `directory`.
func pinIn(directory: String) -> Request? {
    var current: Path? = Path(directory);
    while let some dir = current {
        let file = dir.joined(with: Path(pinFile));
        if let .Ok(text) = File.readText(file) {
            for line in text.lines {
                let trimmed = line.trimmed();
                if trimmed.isEmpty or trimmed.starts(with: "#") { continue }
                return Request(spec: trimmed.toOwned(), source: file.string)
            }
        }
        let manifest = dir.joined(with: Path("flock.toml"));
        if manifest.exists() {
            let root = readToml(manifest.string);
            let pinned = root.value(for: "package").andThen({ it.value(for: "toolchain") }).andThen({ it.asString() });
            if let some name = pinned { return Request(spec: name, source: manifest.string) }
        }
        current = dir.parent;
    }
    null
}

/// The `kestrel` requirement (`[package] kestrel = ">=0.17"`) of the nearest
/// flock.toml at or above `directory`, with that file's path.
public func kestrelRequirement(directory: String) -> (String, String)? {
    var current: Path? = Path(directory);
    while let some dir = current {
        let manifest = dir.joined(with: Path("flock.toml"));
        if manifest.exists() {
            let root = readToml(manifest.string);
            let requirement = root.value(for: "package").andThen({ it.value(for: "kestrel") }).andThen({ it.asString() });
            return requirement.map({ (it, manifest.string) })
        }
        current = dir.parent;
    }
    null
}

/// The installed toolchain for `request`.
public func resolve(request: Request) -> Toolchain throws JessupError {
    match try findInstalled(request.spec) {
        some tc => .Ok(tc),
        null => throw JessupError.NotInstalled(name: request.spec.clone(), source: request.source.clone())
    }
}

/// The toolchain that applies in the current directory.
public func activeToolchain(override: String?) -> Toolchain throws JessupError {
    guard let some request = activeRequest(currentDirectory(), override) else {
        throw JessupError.NotFound("no default toolchain; run `jessup install` first")
    }
    resolve(request)
}

public func currentDirectory() -> String {
    Environment.currentDirectory().map({ it.string }) ?? "."
}

// ============================================================================
// RUNNING AS A PROXY
// ============================================================================

/// When jessup was started as one of the toolchain binaries, runs it from
/// the toolchain that applies and returns its exit code. Null otherwise.
public func runAsProxy(arguments: Array[String]) -> Int64? {
    guard let some first = arguments.first else { return null }
    let tool = Path(first).name ?? "";
    if not toolchainBinaries.contains(tool) { return null }

    var rest = Array[String]();
    var override: String? = null;
    for (i, arg) in arguments.iter().enumerate() {
        if i == 0 { continue }
        if i == 1 and arg.starts(with: "+") and arg.bytes.count > 1 {
            override = .Some(arg.asSlice().subslice(from: 1, to: arg.bytes.count).toOwned());
            continue
        }
        rest.append(arg.clone());
    }

    let toolchain = match activeToolchain(override) {
        .Ok(tc) => tc,
        .Err(e) => {
            error(e.description());
            if let .NotInstalled(name: n, source: _) = e { help("run `jessup install \(n)`"); }
            return 1
        }
    };
    let program = toolchain.binary(tool);
    if not Path(program).exists() {
        error("toolchain \(toolchain.name) has no \(tool)");
        return 1
    }
    var command = Command(program);
    command.arguments(rest);
    command.environment("KESTREL_TOOLCHAIN", to: toolchain.name.clone());
    match command.run() {
        .Ok(status) => exitCode(status),
        .Err(e) => { error("cannot run \(program): \(e)"); 1 }
    }
}

/// The exit code a shell would report for `status`: 128 + the signal for
/// a killed process.
public func exitCode(status: ExitStatus) -> Int64 {
    match status.code {
        some code => Int64(from: code.value),
        null => 1
    }
}

// ============================================================================
// LINKS
// ============================================================================

/// Points every toolchain binary in ~/.jessup/bin at jessup, so it follows
/// pins. Without a jessup in ~/.jessup/bin (a build run from elsewhere),
/// the links go straight to `fallback`'s binaries instead, as before pins
/// existed.
public func linkBinaries(fallback: Toolchain) -> () throws JessupError {
    let bin = try binDir();
    try createDirectory(bin);
    let proxied = Path("\(bin)/jessup").exists();
    for tool in toolchainBinaries {
        let link = "\(bin)/\(tool)";
        if proxied {
            try replaceLink(at: link, to: "jessup");
        } else if Path(fallback.binary(tool)).exists() {
            try replaceLink(at: link, to: fallback.binary(tool));
        } else {
            removeFile(link);
        }
    }
    .Ok(())
}

/// True when ~/.jessup/bin/<tool> links to jessup.
public func isProxy(link: String) -> Bool {
    match SymbolicLink.read(Path(link)) {
        .Ok(target) => target.name == .Some("jessup"),
        .Err(_) => false
    }
}
