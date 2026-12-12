// jessup's commands. Each returns normally or throws; main turns that into
// an exit code.

module jessup.commands

import tui.(Confirm, Select, Line)
import tar.(TarReader)
import deflate.(GzipDecoder)
import datetime.(Instant, TimeZone)
import ansi.(Style, standardOutput)
import clutch.output.(status, statusQuiet, detail, warning, note, help, error, formatBytes, formatElapsed, printTable, isInteractive)
import jessup.error.(JessupError)
import jessup.config.(jessupHome, binDir, readConfig, writeConfig, JessupConfig)
import jessup.files.(removeTree, removeFile, makeExecutable, toolchainBinaries)
import jessup.platform.(detectTarget)
import jessup.github.(Release, fetchRelease, fetchJessupRelease, downloadAsset, releasesApi, githubClient, namedChannels, isNamedChannel)
import jessup.toolchain.(Toolchain, installedToolchains, findInstalled, toolchainName, installRelease, directorySize)
import jessup.proxy.(Request, activeRequest, resolve, activeToolchain, currentDirectory, linkBinaries, isProxy, exitCode, kestrelRequirement)
import semver.(Version, VersionReq)

// ============================================================================
// INSTALL
// ============================================================================

/// Installs the newest release of `channel` (or the version `channel`
/// names). It becomes the default when there is none yet.
public func installCommand(channel: String) -> () throws JessupError {
    let clock = Stopwatch.start();
    let target = try detectTarget();
    statusQuiet("Resolving", "\(channel) for \(target.assetTarget())");
    let release = try fetchRelease(channel, target);
    let name = toolchainName(channel, release);
    let before = try installedToolchains();
    if let some existing = named(before, name) {
        // Same name and same bytes: nothing to do. A rolling channel can be
        // republished on the same day, so a different digest reinstalls.
        if existing.record.digest.isEmpty or existing.record.digest == release.digest {
            statusQuiet("Unchanged", "\(name) is already installed");
            return .Ok(())
        }
    }
    let tc = try installRelease(release, name, channel);
    status("Installed", "\(name) in \(formatElapsed(clock.elapsed))");

    let config = readConfig();
    if config.defaultChannel.isEmpty or named(before, config.defaultChannel).isNone {
        try setDefault(tc);
    }
    if before.isEmpty { printIntegrationHints(); }
    .Ok(())
}

/// The toolchain in `list` called exactly `name`.
func named(list: Array[Toolchain], name: String) -> Toolchain? {
    list.iter().find(where: { it.name == name }).map({ it.clone() })
}

// ============================================================================
// DEFAULT
// ============================================================================

/// Makes `spec` the default. With no `spec`, asks which.
public func defaultCommand(spec: String?) -> () throws JessupError {
    let tc = match spec {
        some s => try installedOrHint(s),
        null => try pickInstalled("Default toolchain")
    };
    try setDefault(tc);
    // Say so when a pin here means the new default won't be used here.
    if let some request = activeRequest(currentDirectory(), null) {
        if request.source != "the default" {
            note("\(request.source) selects \(request.spec) in this directory");
        }
    }
    .Ok(())
}

/// Points the default and the links in ~/.jessup/bin at `tc`.
public func setDefault(tc: Toolchain) -> () throws JessupError {
    try linkBinaries(tc);
    try writeConfig(JessupConfig(defaultChannel: tc.name.clone()));
    status("Default", tc.name);
    .Ok(())
}

/// The installed toolchain `spec` names, or an error that says how to get it.
func installedOrHint(spec: String) -> Toolchain throws JessupError {
    match try findInstalled(spec) {
        some tc => .Ok(tc),
        null => throw JessupError.NotInstalled(name: spec.clone(), source: "the command line")
    }
}

/// Asks which installed toolchain to use.
func pickInstalled(prompt: String) -> Toolchain throws JessupError {
    let all = try installedToolchains();
    if all.isEmpty { throw JessupError.NotFound("no toolchains installed; run `jessup install`") }
    if not isInteractive() { throw JessupError.ConfigError("name a toolchain: \(all.map({ it.name.clone() }).joined(by: ", "))") }
    let current = readConfig().defaultChannel;
    var options = Array[Line]();
    var start: Int64 = 0;
    for (i, tc) in all.iter().enumerate() {
        if tc.name == current { start = i; }
        options.append(Line(text: tc.name.clone()));
    }
    match Select(prompt, options: options).startingAt(start).ask() {
        .Ok(some i) => .Ok(all(i).clone()),
        _ => throw JessupError.Cancelled
    }
}

// ============================================================================
// LIST AND SHOW
// ============================================================================

/// Prints the installed toolchains as a table: the default marked `*`.
public func listCommand() -> () throws JessupError {
    let all = try installedToolchains();
    if all.isEmpty {
        statusQuiet("Finished", "no toolchains installed");
        help("`jessup install` installs the preview channel");
        return .Ok(())
    }
    let current = readConfig().defaultChannel;
    var rows: Array[Array[String]] = [["", "TOOLCHAIN", "CHANNEL", "TAG", "INSTALLED", "SIZE"]];
    for tc in all {
        let mark = if tc.name == current { "*" } else { "" };
        let tag = if tc.record.tag.isEmpty { "-" } else { tc.record.tag.clone() };
        rows.append([mark, tc.name.clone(), tc.channel, tag, installedOn(tc), formatBytes(directorySize(tc.dir))]);
    }
    printTable(rows);
    .Ok(())
}

/// The day `tc` was installed: from its record, else the directory's
/// modification time.
func installedOn(tc: Toolchain) -> String {
    var seconds = tc.record.installedAt;
    if seconds == 0 {
        if let .Ok(meta) = Path(tc.dir).metadata() { seconds = meta.modified / 1_000_000_000; }
    }
    if seconds == 0 { return "-" }
    "\(Instant(secondsSinceEpoch: seconds).toDate(in: TimeZone.system()))"
}

/// Prints the toolchain that applies here, why, and its compiler version.
public func showCommand() -> () throws JessupError {
    guard let some request = activeRequest(currentDirectory(), null) else {
        throw JessupError.NotFound("no default toolchain; run `jessup install` first")
    }
    let tc = try resolve(request);
    let version = commandOutput(tc.binary("kestrel"), ["--version"]) ?? "unknown";
    printTable([
        ["toolchain", tc.name.clone()],
        ["selected by", request.source.clone()],
        ["location", tc.dir.clone()],
        ["compiler", version]
    ]);
    .Ok(())
}

/// Prints where `tool` comes from in this directory.
public func whichCommand(tool: String) -> () throws JessupError {
    let tc = try activeToolchain(null);
    let path = tc.binary(tool);
    if not Path(path).exists() { throw JessupError.NotFound("\(tc.name) has no \(tool)") }
    println(path);
    .Ok(())
}

// ============================================================================
// UPDATE
// ============================================================================

/// Brings every installed channel to its newest release. A channel whose
/// release hasn't changed (same digest) is left alone. The new toolchain
/// is installed and made the default before the old one is removed, so a
/// failure never leaves you without a compiler. Returns how many channels
/// failed.
public func updateCommand(keep: Bool) -> Int64 throws JessupError {
    let all = try installedToolchains();
    let target = try detectTarget();
    var failed: Int64 = 0;
    var checked: Int64 = 0;
    for channel in namedChannels {
        // installedToolchains lists the newest of each channel first.
        guard let some current = all.iter().find(where: { it.channel == channel }) else { continue }
        checked = checked + 1;
        let release = match fetchRelease(channel, target) {
            .Ok(r) => r,
            .Err(e) => { error("\(channel): \(e.description())"); failed = failed + 1; continue }
        };
        if not release.digest.isEmpty and release.digest == current.record.digest {
            statusQuiet("Unchanged", "\(channel) (\(current.name))");
            continue
        }
        let name = toolchainName(channel, release);
        let tc = match installRelease(release, name, channel) {
            .Ok(t) => t,
            .Err(e) => { error("\(channel): \(e.description())"); failed = failed + 1; continue }
        };
        status("Updated", "\(channel) \(current.release) -> \(tc.release)");
        if readConfig().defaultChannel == current.name { try setDefault(tc); }
        if current.name != name and not keep {
            removeTree(current.dir);
            detail("removed \(current.name)");
        }
    }
    if checked == 0 {
        statusQuiet("Finished", "no channel toolchains installed");
        help("`jessup install nightly` (or stable, preview, beta) installs one");
    }
    .Ok(failed)
}

// ============================================================================
// REMOVE
// ============================================================================

/// Removes a toolchain. Removing the default asks first (or needs `-y`).
public func removeCommand(spec: String?, yes yes: Bool) -> () throws JessupError {
    let tc = match spec {
        some s => try installedOrHint(s),
        null => try pickInstalled("Remove which toolchain?")
    };
    let config = readConfig();
    let isDefault = tc.name == config.defaultChannel;
    if isDefault and not yes {
        if not isInteractive() {
            throw JessupError.ConfigError("\(tc.name) is the default toolchain; pass -y to remove it anyway")
        }
        let answer = Confirm("\(tc.name) is the default toolchain. Remove it?").defaulting(to: false).ask() ?? null;
        if answer != .Some(true) { throw JessupError.Cancelled }
    }
    removeTree(tc.dir);
    status("Removed", tc.name);
    if isDefault {
        try writeConfig(JessupConfig(defaultChannel: ""));
        // Direct links would now dangle; proxies just report "no default".
        let bin = try binDir();
        for tool in toolchainBinaries {
            let link = "\(bin)/\(tool)";
            if not isProxy(link) { removeFile(link); }
        }
        warning("there is no default toolchain now");
        help("`jessup default` picks one");
    }
    .Ok(())
}

// ============================================================================
// RUN
// ============================================================================

/// Runs `command` with toolchain `spec` first on PATH and
/// KESTREL_TOOLCHAIN set, and returns its exit code.
public func runCommand(spec: String, command: Array[String]) -> Int64 throws JessupError {
    let tc = try resolve(Request(spec: spec.clone(), source: "jessup run"));
    guard let some program = command.first else {
        throw JessupError.ConfigError("nothing to run: jessup run \(spec) -- <command> [args…]")
    }
    // A toolchain binary runs straight from the toolchain; anything else
    // finds the toolchain's binaries first on PATH.
    let resolved = if toolchainBinaries.contains(program) { tc.binary(program) } else { program.clone() };
    var child = Command(resolved);
    child.arguments(command(1..<command.count).map({ it.clone() }));
    child.environment("KESTREL_TOOLCHAIN", to: tc.name.clone());
    child.environment("PATH", to: "\(tc.dir)/bin:\(Environment.variable("PATH") ?? "")");
    match child.run() {
        .Ok(s) => .Ok(exitCode(s)),
        .Err(e) => throw JessupError.IoError("cannot run \(program): \(e)")
    }
}

// ============================================================================
// DOCTOR
// ============================================================================

/// Checks the installation and prints one line per check. Returns how
/// many failed.
public func doctorCommand() -> Int64 throws JessupError {
    var failures: Int64 = 0;
    let home = try jessupHome();
    let bin = try binDir();

    if Path(home).isDirectory() { pass("jessup home is \(home)"); }
    else { failures = failures + fail("\(home) does not exist", "`jessup install` creates it"); }

    if Path("\(bin)/jessup").exists() { pass("toolchain binaries follow pins (jessup is in \(bin))"); }
    else { caution("jessup is not in \(bin), so kestrel and flock link straight to the default and ignore pins", "`jessup self update` installs it there"); }

    let path = Environment.variable("PATH") ?? "";
    if path.split(by: ":").iter().any(where: { it == bin }) {
        pass("\(bin) is on PATH");
    } else {
        failures = failures + fail("\(bin) is not on PATH", "add `export PATH=\"\(bin):$PATH\"` to your shell profile");
    }

    match Command.find("kestrel") {
        some found => {
            if found == "\(bin)/kestrel" { pass("`kestrel` runs \(found)"); }
            else { failures = failures + fail("`kestrel` runs \(found), ahead of jessup's", "put \(bin) earlier on PATH"); }
        },
        null => { failures = failures + fail("no `kestrel` on PATH", "`jessup default` links it"); }
    };

    let all = try installedToolchains();
    let config = readConfig();
    if all.isEmpty {
        failures = failures + fail("no toolchains installed", "`jessup install` installs the preview channel");
    } else if config.defaultChannel.isEmpty {
        failures = failures + fail("no default toolchain", "`jessup default` picks one");
    } else if named(all, config.defaultChannel).isNone {
        failures = failures + fail("the default, \(config.defaultChannel), is not installed", "`jessup default` picks another");
    } else {
        pass("default toolchain is \(config.defaultChannel)");
    }

    for tool in toolchainBinaries {
        let link = "\(bin)/\(tool)";
        if Metadata.ofSymbolicLink(Path(link)).isOk and not Path(link).exists() {
            caution("\(link) is a broken link", "`jessup default` relinks it");
        }
    }

    for tc in all {
        if not Path(tc.binary("kestrel")).exists() {
            failures = failures + fail("\(tc.name) has no bin/kestrel", "reinstall it: `jessup remove \(tc.name)`, then `jessup install \(tc.channel)`");
        } else if not Path("\(tc.dir)/lib/std").isDirectory() {
            failures = failures + fail("\(tc.name) has no lib/std", "reinstall it");
        } else if tc.record.digest.isEmpty {
            caution("\(tc.name) was installed by an older jessup and its download was not verified", "`jessup update` replaces it with a verified copy");
        }
    }

    if let some request = activeRequest(currentDirectory(), null) {
        match resolve(request) {
            .Ok(tc) => {
                match commandOutput(tc.binary("kestrel"), ["--version"]) {
                    some v => {
                        pass("here: \(tc.name) from \(request.source) (\(v))");
                        failures = failures + checkRequirement(tc, v);
                    },
                    null => { failures = failures + fail("here: \(tc.name)'s kestrel does not run", "reinstall it"); }
                }
            },
            .Err(e) => { failures = failures + fail("here: \(e.description())", "`jessup install \(request.spec)`"); }
        }
    }

    match githubClient().fetch("\(releasesApi())?per_page=1") {
        .Ok(r) => {
            if r.status.isSuccess() { pass("GitHub releases are reachable"); }
            else { caution("GitHub returned \(r.status.code) for the release list", "set GITHUB_TOKEN if you are rate limited"); }
        },
        .Err(e) => caution("cannot reach GitHub: \(e)", "installs and updates need the network")
    };
    .Ok(failures)
}

/// Checks the nearest flock.toml's `kestrel` requirement against the
/// compiler version text `versionText`; returns 1 if it isn't met.
func checkRequirement(tc: Toolchain, versionText: String) -> Int64 {
    guard let some (text, manifest) = kestrelRequirement(currentDirectory()) else { return 0 }
    guard let .Ok(requirement) = VersionReq.parse(text) else {
        return fail("\(manifest) has an invalid kestrel requirement: \(text)", "use a semver requirement such as \">=0.17\"")
    }
    // As flock does: the version without any pre-release part.
    for word in versionText.words {
        guard let .Ok(v) = Version.parse(word) else { continue }
        let compiler = Version(major: v.major, minor: v.minor, patch: v.patch);
        if requirement.matches(compiler) {
            pass("\(tc.name) meets kestrel \(text) from \(manifest)");
            return 0
        }
        return fail("\(tc.name) is kestrel \(compiler), but \(manifest) needs kestrel \(text)", "pin a newer toolchain in .kestrel-toolchain, or `jessup update`")
    }
    0
}

func pass(message: String) { checkLine("\(Style.green("✓"))", message, null); }

func caution(message: String, hint: String) { checkLine("\(Style.yellow("!"))", message, .Some(hint)); }

/// Prints a failed check; returns 1 to add to the failure count.
func fail(message: String, hint: String) -> Int64 {
    checkLine("\(Style.red("✗"))", message, .Some(hint));
    1
}

/// One doctor line on standard output, through ansi so a pipe gets no
/// escapes.
func checkLine(mark: String, message: String, hint: String?) {
    var out = standardOutput();
    let _ = out.write(line: "\(mark) \(message)");
    if let some h = hint { let _ = out.write(line: "  \(Style.dim(h))"); }
}

/// The trimmed standard output of `program args`, or null if it fails.
func commandOutput(program: String, args: Array[String]) -> String? {
    var command = Command(program);
    command.arguments(args);
    guard let .Ok(output) = command.output() else { return null }
    if not output.status.isSuccess { return null }
    output.standardOutputText().map({ it.trimmed().toOwned() })
}

// ============================================================================
// SELF UPDATE
// ============================================================================

/// Installs the latest jessup into ~/.jessup/bin, replacing the old one in
/// a single rename. Skips the download when the release's digest matches
/// the last one installed. Once jessup is there, the toolchain links
/// become proxies.
public func selfUpdateCommand() -> () throws JessupError {
    let target = try detectTarget();
    let release = try fetchJessupRelease(target);
    let bin = try binDir();
    let installed = "\(bin)/jessup";
    let digestFile = "\(try jessupHome())/jessup.digest";
    let lastDigest = File.readText(Path(digestFile)).map({ it.trimmed().toOwned() }) ?? "";
    if Path(installed).exists() and not release.digest.isEmpty and release.digest == lastDigest {
        statusQuiet("Unchanged", "jessup is up to date (\(release.tagName))");
        return .Ok(())
    }

    status("Downloading", "jessup (\(release.tagName))");
    let bytes = try downloadAsset(release);
    if release.digest.isEmpty { warning("GitHub published no digest for this download, so it could not be verified"); }
    let binary = try jessupFromArchive(bytes);

    let staged = "\(bin)/.jessup.new";
    if let .Err(e) = Directory.createAll(Path(bin)) { throw JessupError.IoError("cannot create \(bin): \(e)") }
    if let .Err(e) = File.writeBytes(Path(staged), binary) { throw JessupError.IoError("cannot write \(staged): \(e)") }
    try makeExecutable(staged);
    if let .Err(e) = File.rename(Path(staged), to: Path(installed)) {
        removeFile(staged);
        throw JessupError.IoError("cannot replace \(installed): \(e)")
    }
    let _ = File.writeText(Path(digestFile), "\(release.digest)\n");
    status("Updated", "jessup to \(release.tagName)");

    // Turn direct links into proxies now that jessup is in bin/.
    let config = readConfig();
    if let some tc = try findInstalled(config.defaultChannel) {
        if not isProxy("\(bin)/kestrel") {
            try linkBinaries(tc);
            note("kestrel and flock now follow .kestrel-toolchain pins");
        }
    }
    .Ok(())
}

/// The `jessup` file inside a release's jessup-<target>.tar.gz.
func jessupFromArchive(bytes: Array[UInt8]) -> Array[UInt8] throws JessupError {
    var reader = TarReader(Cursor(bytes: bytes).transformed(by: GzipDecoder()));
    loop {
        let header = match reader.next() {
            .Ok(some h) => h,
            .Ok(null) => break,
            .Err(e) => throw JessupError.InstallError("cannot read the jessup archive: \(e)")
        };
        if header.path == "jessup" or header.path.ends(with: "/jessup") {
            match reader.readData() {
                .Ok(data) => return .Ok(data),
                .Err(e) => throw JessupError.InstallError("cannot read jessup from the archive: \(e)")
            }
        }
    }
    throw JessupError.InstallError("the archive has no jessup binary")
}

// ============================================================================
// INTEGRATION HINTS
// ============================================================================

/// Prints how to add the editor extension and agent plugins, after the
/// first install. They aren't installed automatically: installing a
/// toolchain shouldn't change editor or agent config.
func printIntegrationHints() {
    note("optional integrations, if you want them:");
    detail("VS Code / Cursor: the .vsix from https://github.com/kestrellang/kestrel-vscode/releases/latest");
    detail("  code --install-extension <file>.vsix");
    detail("Claude Code: claude plugin marketplace add kestrellang/kestrel-plugin");
    detail("  claude plugin install kestrel-plugin@kestrel");
    detail("Codex: codex plugin marketplace add kestrellang/kestrel-plugin");
    detail("  codex plugin add kestrel-plugin@kestrel");
}
