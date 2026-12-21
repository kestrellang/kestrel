// Installed toolchains: listing them, finding one by name, channel or
// version, and installing a downloaded release into place.

module jessup.toolchain

import semver.(Version)
import tar.(TarReader)
import deflate.(GzipDecoder)
import datetime.(Instant)
import clutch.output.(status, detail, warning, formatBytes)
import jessup.error.(JessupError)
import jessup.config.(toolchainsDir, toolchainDir, readRecord, writeRecord, ToolchainRecord)
import jessup.files.(createDirectory, removeTree, makeExecutable, toolchainBinaries)
import jessup.github.(Release, downloadAsset, namedChannels)

// ============================================================================
// INSTALLED TOOLCHAINS
// ============================================================================

/// A toolchain under ~/.jessup/toolchains.
public struct Toolchain: Cloneable {
    /// The directory name: `nightly-2026-12-10`, `preview-0.16.2`, `0.15.0`.
    public var name: String
    public var dir: String
    public var record: ToolchainRecord

    public func clone() -> Toolchain {
        Toolchain(name: self.name.clone(), dir: self.dir.clone(), record: self.record.clone())
    }

    /// The channel it tracks: from its record, else the name's prefix
    /// (`nightly-…`), else the name itself (a version install).
    public var channel: String {
        if not self.record.channel.isEmpty { return self.record.channel.clone() }
        for channel in namedChannels {
            if self.name.starts(with: "\(channel)-") { return channel.clone() }
        }
        self.name.clone()
    }

    /// What follows the channel in the name: a version or a date.
    public var release: String {
        let channel = self.channel;
        if self.name.starts(with: "\(channel)-") {
            return self.name.asSlice().subslice(from: channel.bytes.count + 1, to: self.name.bytes.count).toOwned()
        }
        self.name.clone()
    }

    /// The path of binary `tool` in this toolchain.
    public func binary(tool: String) -> String { "\(self.dir)/bin/\(tool)" }
}

/// Every installed toolchain, by channel (stable, preview, beta, nightly,
/// then versions), newest first within a channel.
public func installedToolchains() -> Array[Toolchain] throws JessupError {
    let root = try toolchainsDir();
    var found = Array[Toolchain]();
    guard let .Ok(entries) = Directory.entries(Path(root)) else { return .Ok(found) }
    for entry in entries {
        guard let .Ok(e) = entry else { continue }
        if e.name.starts(with: ".") or e.kind != .Directory { continue }
        let dir = "\(root)/\(e.name)";
        found.append(Toolchain(name: e.name.clone(), dir: dir, record: readRecord(dir)));
    }
    .Ok(found.sorted(by: { a, b in comesBefore(a, b) }))
}

/// Sort order for `installedToolchains`.
func comesBefore(a: Toolchain, b: Toolchain) -> Bool {
    let ra = channelRank(a.channel);
    let rb = channelRank(b.channel);
    if ra != rb { return ra < rb }
    // Versions compare as semver; dates (and anything else) as text.
    if let .Ok(va) = Version.parse(a.release) {
        if let .Ok(vb) = Version.parse(b.release) { return va > vb }
    }
    a.release > b.release
}

func channelRank(channel: String) -> Int64 {
    for (i, c) in namedChannels.iter().enumerate() {
        if c == channel { return i }
    }
    namedChannels.count
}

/// The installed toolchain `spec` names: an exact directory name, a
/// channel (its newest install), or a version (`0.16.2` matches
/// `preview-0.16.2`).
public func findInstalled(spec: String) -> Toolchain? throws JessupError {
    let all = try installedToolchains();
    for tc in all { if tc.name == spec { return .Ok(.Some(tc.clone())) } }
    for tc in all { if tc.channel == spec { return .Ok(.Some(tc.clone())) } }
    for tc in all { if tc.release == spec or tc.release == "v\(spec)" { return .Ok(.Some(tc.clone())) } }
    .Ok(null)
}

/// The directory name a release of `channel` installs as.
///   stable, preview: `<channel>-<version>` (`preview-0.16.2`)
///   beta, nightly:   `<channel>-<publication date>`; the tag never changes
///   a version:       the version itself
public func toolchainName(channel: String, release: Release) -> String {
    if channel == "nightly" or channel == "beta" {
        let day = if release.publishedOn.isEmpty { "\(Instant.now())".asSlice().subslice(from: 0, to: 10).toOwned() } else { release.publishedOn.clone() };
        return "\(channel)-\(day)"
    }
    if channel == "stable" or channel == "preview" {
        return "\(channel)-\(stripV(release.tagName))"
    }
    channel.clone()
}

func stripV(tag: String) -> String {
    if tag.starts(with: "v") { tag.asSlice().subslice(from: 1, to: tag.bytes.count).toOwned() } else { tag.clone() }
}

// ============================================================================
// INSTALLING
// ============================================================================

/// Downloads `release`, checks its digest, and unpacks it as toolchain
/// `name`. The archive is unpacked beside the toolchains first, and a
/// toolchain already called `name` is only replaced once the new one is
/// complete, so a failed download or unpack leaves it untouched.
public func installRelease(release: Release, name: String, channel: String) -> Toolchain throws JessupError {
    status("Downloading", "\(name) (\(release.tagName))");
    let bytes = try downloadAsset(release);
    if release.digest.isEmpty {
        warning("GitHub published no digest for this download, so it could not be verified");
    } else {
        // The first 12 hex digits identify it; the full digest is in .jessup.toml.
        let short = release.digest.asSlice().subslice(from: 0, to: 19).toOwned();
        detail("\(formatBytes(bytes.count)), \(short)… verified");
    }

    status("Unpacking", name);
    let root = try toolchainsDir();
    try createDirectory(root);
    let staging = "\(root)/.staging-\(name)";
    removeTree(staging);
    var reader = TarReader(Cursor(bytes: bytes).transformed(by: GzipDecoder()));
    if let .Err(e) = reader.extractAll(to: Path(staging)) {
        removeTree(staging);
        throw JessupError.InstallError("cannot unpack \(name): \(e)")
    }
    // Release archives hold one top-level directory (kestrel-<target>/).
    let unpacked = singleChild(staging) ?? staging.clone();
    if not Path("\(unpacked)/bin/kestrel").exists() {
        removeTree(staging);
        throw JessupError.InstallError("the \(name) archive has no bin/kestrel")
    }
    for tool in toolchainBinaries {
        let bin = "\(unpacked)/bin/\(tool)";
        if Path(bin).exists() { try makeExecutable(bin); }
    }
    let record = ToolchainRecord(channel: channel.clone(), tag: release.tagName.clone(), digest: release.digest.clone(), installedAt: Instant.now().secondsSinceEpoch);
    try writeRecord(unpacked, record);

    let destination = try toolchainDir(name);
    let placed = replaceDirectory(unpacked, with: destination, aside: "\(root)/.old-\(name)");
    removeTree(staging);
    try placed;
    .Ok(Toolchain(name: name.clone(), dir: destination, record: record))
}

/// The only entry of `dir`, when it is a single directory.
func singleChild(dir: String) -> String? {
    guard let .Ok(entries) = Directory.entries(Path(dir)) else { return null }
    var names = Array[String]();
    for entry in entries {
        guard let .Ok(e) = entry else { continue }
        if e.kind != .Directory { return null }
        names.append(e.name.clone());
    }
    if names.count != 1 { return null }
    "\(dir)/\(names(0))"
}

/// Moves directory `source` to `destination`. Anything already at
/// `destination` is moved to `aside` first and removed only after `source`
/// is in place; if that move fails, it is put back.
func replaceDirectory(source: String, with destination: String, aside aside: String) -> () throws JessupError {
    let hadOld = Path(destination).exists();
    if hadOld {
        removeTree(aside);
        if let .Err(e) = File.rename(Path(destination), to: Path(aside)) {
            throw JessupError.IoError("cannot move \(destination) aside: \(e)")
        }
    }
    if let .Err(e) = File.rename(Path(source), to: Path(destination)) {
        if hadOld { let _ = File.rename(Path(aside), to: Path(destination)); }
        throw JessupError.IoError("cannot move the new toolchain into \(destination): \(e)")
    }
    if hadOld { removeTree(aside); }
    .Ok(())
}

/// The total size of the files under `dir`.
public func directorySize(dir: String) -> Int64 {
    var bytes: Int64 = 0;
    for entry in Directory.walk(Path(dir)) {
        guard let .Ok(e) = entry else { continue }
        if not e.isFile { continue }
        if let .Ok(meta) = e.path.metadata() { bytes = bytes + meta.size; }
    }
    bytes
}
