// The ~/.jessup layout, config.toml, and the record jessup keeps beside
// each installed toolchain.
//
//   ~/.jessup/
//     config.toml            [config] default_channel = "<toolchain>"
//     bin/                   jessup, and proxies (kestrel, flock, …) that
//                            link to it
//     toolchains/<name>/     bin/, lib/std/, and .jessup.toml (below)

module jessup.config

import quill.value.(Value)
import quill.object.(Object)
import quill.toml.parser.(parseToml)
import quill.toml.emitter.(emitToml)
import jessup.error.(JessupError)
import jessup.files.(createDirectory)

// ============================================================================
// PATHS
// ============================================================================

/// `JESSUP_HOME`, or ~/.jessup.
public func jessupHome() -> String throws JessupError {
    if let some home = Environment.variable("JESSUP_HOME") { return .Ok(home) }
    guard let some home = Environment.variable("HOME") else {
        throw JessupError.ConfigError("HOME environment variable not set")
    }
    .Ok("\(home)/.jessup")
}

/// ~/.jessup/bin
public func binDir() -> String throws JessupError { .Ok("\(try jessupHome())/bin") }

/// ~/.jessup/toolchains
public func toolchainsDir() -> String throws JessupError { .Ok("\(try jessupHome())/toolchains") }

/// ~/.jessup/toolchains/<name>
public func toolchainDir(name: String) -> String throws JessupError { .Ok("\(try toolchainsDir())/\(name)") }

/// ~/.jessup/config.toml
public func configPath() -> String throws JessupError { .Ok("\(try jessupHome())/config.toml") }

/// Ensures all jessup directories exist.
public func ensureDirectories() -> () throws JessupError {
    try createDirectory(try binDir());
    createDirectory(try toolchainsDir())
}

// ============================================================================
// CONFIG
// ============================================================================

/// Configuration stored in ~/.jessup/config.toml.
public struct JessupConfig: Cloneable {
    /// The default toolchain's directory name, or "" when none is set.
    public var defaultChannel: String

    public func clone() -> JessupConfig { JessupConfig(defaultChannel: self.defaultChannel.clone()) }
}

/// Reads the config, or an empty one if the file is missing or unreadable.
public func readConfig() -> JessupConfig {
    let root = readToml(configPath() ?? "");
    let channel = root.value(for: "config").andThen({ it.value(for: "default_channel") }).andThen({ it.asString() });
    JessupConfig(defaultChannel: channel ?? "")
}

/// Writes the config.
public func writeConfig(config: JessupConfig) -> () throws JessupError {
    var section = Object();
    let _ = section.insert("default_channel", Value.Str(config.defaultChannel.clone()));
    var root = Object();
    let _ = root.insert("config", Value.Obj(section));
    try createDirectory(try jessupHome());
    writeToml(try configPath(), Value.Obj(root))
}

// ============================================================================
// TOOLCHAIN RECORDS
// ============================================================================

/// What jessup recorded when it installed a toolchain, in
/// `<toolchain>/.jessup.toml`. Toolchains installed by older versions have
/// none; every field is then empty.
public struct ToolchainRecord: Cloneable {
    /// The channel it came from (`nightly`), or a version for a pinned install.
    public var channel: String
    /// The release tag (`v0.16.2`, `nightly`).
    public var tag: String
    /// `sha256:<hex>` of the archive, as GitHub published it.
    public var digest: String
    /// When it was installed, in seconds since the Unix epoch.
    public var installedAt: Int64

    public func clone() -> ToolchainRecord {
        ToolchainRecord(channel: self.channel.clone(), tag: self.tag.clone(), digest: self.digest.clone(), installedAt: self.installedAt)
    }
}

let recordFile: String = ".jessup.toml"

/// The record in toolchain directory `dir`.
public func readRecord(dir: String) -> ToolchainRecord {
    let root = readToml("\(dir)/\(recordFile)");
    let installed = root.value(for: "installed_at").andThen({ it.asInt() }) ?? 0;
    ToolchainRecord(channel: stringAt(root, "channel"), tag: stringAt(root, "tag"), digest: stringAt(root, "digest"), installedAt: installed)
}

/// Writes `record` into toolchain directory `dir`.
public func writeRecord(dir: String, record: ToolchainRecord) -> () throws JessupError {
    var root = Object();
    let _ = root.insert("channel", Value.Str(record.channel.clone()));
    let _ = root.insert("tag", Value.Str(record.tag.clone()));
    let _ = root.insert("digest", Value.Str(record.digest.clone()));
    let _ = root.insert("installed_at", Value.Int(record.installedAt));
    writeToml("\(dir)/\(recordFile)", Value.Obj(root))
}

// ============================================================================
// TOML FILES
// ============================================================================

/// Parses the TOML file at `path`; an empty table if it is missing or bad.
public func readToml(path: String) -> Value {
    guard let .Ok(text) = File.readText(Path(path)) else { return Value.Obj(Object()) }
    parseToml(text) ?? Value.Obj(Object())
}

/// The string at `key` in table `root`, or "".
public func stringAt(root: Value, key: String) -> String {
    root.value(for: key).andThen({ it.asString() }) ?? ""
}

func writeToml(path: String, value: Value) -> () throws JessupError {
    let text = match emitToml(value) {
        .Ok(t) => t,
        .Err(e) => throw JessupError.IoError("cannot write \(path): \(e)")
    };
    match File.writeText(Path(path), text) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw JessupError.IoError("cannot write \(path): \(e)")
    }
}
