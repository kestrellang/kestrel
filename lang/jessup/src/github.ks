// GitHub Releases: finding the release for a channel, and downloading and
// verifying its assets.
//
// `JESSUP_GITHUB_API` replaces the releases endpoint
// (https://api.github.com/repos/kestrellang/kestrel/releases), which the
// tests use to point jessup at a local server.

module jessup.github

import swoop.swoop.(Swoop)
import quill.value.(Value)
import crypto.digest.(SHA256)
import jessup.error.(JessupError)
import jessup.platform.(Target)
import jessup.version.(jessupVersion)

// ============================================================================
// RELEASES
// ============================================================================

/// One downloadable asset of a release.
public struct Release: Cloneable {
    public var tagName: String
    /// The asset's download URL.
    public var assetUrl: String
    /// `sha256:<hex>`, or "" when GitHub didn't publish one.
    public var digest: String
    /// The release's publication date, `YYYY-MM-DD`, or "".
    public var publishedOn: String

    public func clone() -> Release {
        Release(tagName: self.tagName.clone(), assetUrl: self.assetUrl.clone(), digest: self.digest.clone(), publishedOn: self.publishedOn.clone())
    }
}

public func releasesApi() -> String {
    Environment.variable("JESSUP_GITHUB_API") ?? "https://api.github.com/repos/kestrellang/kestrel/releases"
}

/// A client with GitHub's headers, redirects followed (asset downloads
/// redirect to a CDN), and `GITHUB_TOKEN` when set. swoop drops the token
/// when a redirect leaves the host.
public func githubClient() -> Swoop {
    var client = Swoop()
        .followingRedirects(max: 5)
        .header("Accept", "application/vnd.github+json")
        .header("User-Agent", "jessup/\(jessupVersion)");
    if let some token = Environment.variable("GITHUB_TOKEN") {
        if not token.isEmpty { client = client.header("Authorization", "Bearer \(token)"); }
    }
    client
}

/// GETs `url` and parses the JSON body.
func fetchJson(url: String, what what: String) -> Value throws JessupError {
    let response = match githubClient().fetch(url) {
        .Ok(r) => r,
        .Err(e) => throw JessupError.NetworkError("cannot fetch \(what): \(e)")
    };
    if response.status.code == 404 { throw JessupError.NotFound(what) }
    if not response.status.isSuccess() {
        throw JessupError.NetworkError("GitHub returned \(response.status.code) for \(what)")
    }
    match response.json() {
        .Ok(json) => .Ok(json),
        .Err(_) => throw JessupError.ParseError("invalid JSON for \(what)")
    }
}

/// The newest toolchain release for `channel` (stable, preview, beta,
/// nightly) that has an asset for `target`, or the release tagged
/// `v<channel>` when `channel` is a version.
public func fetchRelease(channel: String, target: Target) -> Release throws JessupError {
    let pattern = ["kestrel-", target.assetTarget(), ".tar.gz"];
    if not isNamedChannel(channel) {
        let json = try fetchJson("\(releasesApi())/tags/v\(channel)", what: "release v\(channel)");
        guard let some release = releaseAsset(json, pattern) else {
            throw JessupError.NotFound("release v\(channel) has no toolchain for \(target.assetTarget())")
        }
        return .Ok(release)
    }
    let json = try fetchJson("\(releasesApi())?per_page=100", what: "the release list");
    guard let some releases = json.asArray() else {
        throw JessupError.ParseError("the release list is not an array")
    }
    // Newest first; a channel release without an asset for this target is
    // skipped so we land on the newest installable one.
    for release in releases {
        let tag = stringField(release, "tag_name") ?? "";
        if not tagMatchesChannel(tag, channel) { continue }
        if let some found = releaseAsset(release, pattern) { return .Ok(found) }
    }
    throw JessupError.NotFound("no \(channel) release for \(target.assetTarget())")
}

/// The jessup binary in the latest release, for `self update`.
public func fetchJessupRelease(target: Target) -> Release throws JessupError {
    let json = try fetchJson("\(releasesApi())/latest", what: "the latest release");
    guard let some release = releaseAsset(json, ["jessup-", target.assetTarget()]) else {
        throw JessupError.NotFound("no jessup binary for \(target.assetTarget()) in the latest release")
    }
    .Ok(release)
}

/// Downloads `release`'s asset and checks it against the published digest.
/// An asset with no published digest is accepted, with a note from the
/// caller.
public func downloadAsset(release: Release) -> Array[UInt8] throws JessupError {
    let response = match githubClient().header("Accept", "application/octet-stream").fetch(release.assetUrl) {
        .Ok(r) => r,
        .Err(e) => throw JessupError.NetworkError("cannot download \(release.assetUrl): \(e)")
    };
    if not response.status.isSuccess() {
        throw JessupError.NetworkError("download returned \(response.status.code): \(release.assetUrl)")
    }
    let bytes = response.bodyBytes;
    if not release.digest.isEmpty {
        let actual = sha256Of(bytes);
        if actual != release.digest {
            throw JessupError.DigestMismatch("\(release.assetUrl)\n  expected \(release.digest)\n  got      \(actual)")
        }
    }
    .Ok(bytes)
}

/// `sha256:<hex>` of `bytes`, in the form GitHub publishes digests.
public func sha256Of(bytes: Array[UInt8]) -> String {
    "sha256:\(SHA256.hash(bytes).hexString)"
}

// ============================================================================
// JSON
// ============================================================================

/// The first asset of `release` whose name contains every fragment.
func releaseAsset(release: Value, fragments: Array[String]) -> Release? {
    let tag = stringField(release, "tag_name") ?? "";
    let published = stringField(release, "published_at") ?? "";
    let day = if published.bytes.count >= 10 { published.asSlice().subslice(from: 0, to: 10).toOwned() } else { "" };
    for asset in release.value(for: "assets").andThen({ it.asArray() }) ?? [] {
        let name = stringField(asset, "name") ?? "";
        if not fragments.iter().all(where: { name.contains(it) }) { continue }
        guard let some url = stringField(asset, "browser_download_url") else { continue }
        return Release(tagName: tag, assetUrl: url, digest: stringField(asset, "digest") ?? "", publishedOn: day)
    }
    null
}

func stringField(parent: Value, key: String) -> String? {
    parent.value(for: key).andThen({ it.asString() })
}

// ============================================================================
// CHANNELS
// ============================================================================

/// The four channels resolved by scanning the release list. Any other
/// string is a version.
public let namedChannels: Array[String] = ["stable", "preview", "beta", "nightly"]

public func isNamedChannel(channel: String) -> Bool {
    namedChannels.contains(channel)
}

/// Whether release `tag` belongs to `channel`, by each branch's tag naming:
///   - stable:  `v1.X.Y` and up, no prerelease suffix
///   - preview: `v0.X.Y`, no prerelease suffix
///   - beta, nightly: the rolling tag of the same name
func tagMatchesChannel(tag: String, channel: String) -> Bool {
    if channel == "nightly" or channel == "beta" { return tag == channel }
    if not tag.starts(with: "v") or tag.contains("-") { return false }
    if channel == "preview" { return tag.starts(with: "v0.") }
    channel == "stable" and not tag.starts(with: "v0.")
}
