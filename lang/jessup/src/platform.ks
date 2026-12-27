// The release target for this machine, from std's `Platform.current`.

module jessup.platform

import jessup.error.(JessupError)

/// The OS and architecture halves of a release asset name.
public struct Target: Cloneable {
    /// `apple-darwin` or `unknown-linux`.
    public var os: String
    /// `aarch64` or `x86_64`.
    public var arch: String

    public func clone() -> Target { Target(os: self.os.clone(), arch: self.arch.clone()) }

    /// The asset suffix: `aarch64-apple-darwin`, `x86_64-unknown-linux`.
    public func assetTarget() -> String { "\(self.arch)-\(self.os)" }

    /// The VS Code extension target: `darwin-arm64`, `linux-x64`.
    public func vsceTarget() -> String {
        let os = if self.os == "apple-darwin" { "darwin" } else { "linux" };
        let arch = if self.arch == "aarch64" { "arm64" } else { "x64" };
        "\(os)-\(arch)"
    }
}

/// The target this jessup runs on.
public func detectTarget() -> Target throws JessupError {
    let platform = Platform.current;
    let os = match platform.operatingSystem {
        .Darwin => "apple-darwin",
        .Linux => "unknown-linux",
        _ => throw JessupError.InstallError("unsupported operating system: \(platform.operatingSystem)")
    };
    let arch = match platform.architecture {
        .Arm64 => "aarch64",
        .X86_64 => "x86_64",
        _ => throw JessupError.InstallError("unsupported architecture: \(platform.architecture)")
    };
    .Ok(Target(os: os, arch: arch))
}
