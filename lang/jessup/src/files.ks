// File-system helpers over std.files, replacing `mkdir -p`, `rm -rf`,
// `rm -f`, `ln -s` and `chmod +x` shell-outs.

module jessup.files

import std.streams.(IoError, IoErrorKind)

import jessup.error.(JessupError)

/// The binaries a toolchain may ship in `bin/`, linked into ~/.jessup/bin.
/// The first two are required; the rest are linked when present.
public let toolchainBinaries: Array[String] = ["kestrel", "flock", "kestrel-lsp", "kestrel-doc"]

/// Creates `path` and any missing parents (`mkdir -p`).
public func createDirectory(path: String) -> () throws JessupError {
    match Directory.createAll(Path(path)) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw JessupError.IoError("cannot create \(path): \(e)")
    }
}

/// Removes `path` and everything in it, if it exists (`rm -rf`). Used for
/// cleanup, so a failure is ignored, as the shell-out's was.
public func removeTree(path: String) {
    let _ = Directory.removeAll(Path(path));
}

/// Removes the file or link `path`, if it exists (`rm -f`).
public func removeFile(path: String) {
    let _ = File.remove(Path(path));
}

/// Adds execute permission for everyone (`chmod +x`).
public func makeExecutable(path: String) -> () throws JessupError {
    match addExecuteBits(Path(path)) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw JessupError.IoError("cannot make \(path) executable: \(e)")
    }
}

/// Replaces whatever is at `link` with a symbolic link to `target`
/// (`rm -f link; ln -s target link`).
public func replaceLink(at link: String, to target: String) -> () throws JessupError {
    removeFile(link);
    match SymbolicLink.create(at: Path(link), to: Path(target)) {
        .Ok(_) => .Ok(()),
        .Err(e) => throw JessupError.IoError("cannot link \(link): \(e)")
    }
}

func addExecuteBits(path: Path) -> Result[(), IoError] {
    let metadata = try Metadata.of(path);
    File.setPermissions(path, Permissions(metadata.permissions.mode | 73))   // 0o111
}
