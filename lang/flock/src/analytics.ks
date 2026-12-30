// Optional, pseudonymous metadata on official package archive GETs only.
module flock.analytics

import crypto.random.(randomBytes)
import crypto.digest.(SHA256)
import semver.(Version)
import flock.source.(flockHome, joinPath)
import std.files.(OpenOptions, Permissions)
import std.streams.(Writable)

public let flockVersion: String = "0.3.0"

// Create a private random seed once. Never use a hostname, account or hardware ID.
// A missing home, read-only cache or invalid seed must not block resolution.
func installation() -> String {
    guard let some home = Environment.variable("HOME") else { return "-" }
    if not Path(home).isAbsolute { return "-" }
    let dir = flockHome();
    let path = Path(joinPath(base: dir, rel: "analytics-seed"));
    if not path.exists() {
        guard let .Ok(_) = Directory.createAll(Path(dir)) else { return "-" }
        var options = OpenOptions.writing;
        options.createNew = true;
        options.permissions = Permissions(0o600);
        if let .Ok(file) = File.open(path, options) {
            var output = file;
            let seed = randomBytes(count: 32);
            guard let .Ok(_) = output.writeAll(from: seed.asSlice()) else { return "-" }
        }
    }
    guard let .Ok(meta) = path.metadata() else { return "-" }
    if meta.size != 32 or not path.isFile() { return "-" }
    guard let .Ok(bytes) = File.readBytes(path) else { return "-" }
    if bytes.count != 32 { return "-" }
    SHA256.hash(bytes.asSlice()).hexString
}

func ciEnvironment() -> Bool {
    for key in ["CI", "GITHUB_ACTIONS", "GITLAB_CI", "BUILDKITE", "TF_BUILD", "JENKINS_URL", "CIRCLECI"] {
        if let some value = Environment.variable(key) {
            if not value.isEmpty and value != "0" and value.lowercased() != "false" { return true }
        }
    }
    false
}

public func downloadAnalytics(direct: Bool, compiler: Version?) -> String {
    if Environment.variable("DO_NOT_TRACK") == .Some("1") { return "off" }
    if let some flag = Environment.variable("FLOCK_ANALYTICS") {
        if flag != "1" and flag.lowercased() != "true" { return "off" }
    }
    let platform = Platform.current;
    let version = match compiler {
        some v => "\(v.major).\(v.minor).\(v.patch)",
        null => "-"
    };
    let kind = if direct { "direct" } else { "transitive" };
    let environment = if ciEnvironment() { "ci" } else { "local" };
    "1 \(installation()) \(platform.operatingSystem) \(platform.architecture) \(version) \(flockVersion) \(kind) \(environment)"
}
