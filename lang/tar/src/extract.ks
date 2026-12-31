module tar

// Unpacking entries onto disk, with a guard against paths that escape the
// target directory ("zip slip").
//
// An entry's path must be relative and must not contain `..`. A symbolic
// link's target must be relative and stay inside the directory when
// resolved from the link's own directory. Directories are created one
// component at a time, and any component that is already a link must
// resolve (with `canonical()`) inside the target, so a link planted by an
// earlier entry can't redirect a later write. An existing link at the
// destination is replaced, not followed.

extend TarReader[R] {
    /// Unpacks every remaining entry into `directory`, creating it if
    /// needed. Returns how many entries were written.
    ///
    /// Files get their mode bits; times and owners aren't restored. Device
    /// files, FIFOs and unknown kinds are skipped.
    ///
    /// # Errors
    ///
    /// `PermissionDenied` with cause `UnsafePath` for an entry that would
    /// land outside `directory`; nothing from that entry is written. Read
    /// and write errors as they happen.
    ///
    /// # Examples
    ///
    /// ```
    /// var archive = TarReader((try File.open("site.tar")).buffered());
    /// try archive.extractAll(to: Path("public"));
    /// ```
    public mutating func extractAll(to directory: Path) -> Result[Int64, IoError] {
        try Directory.createAll(directory);
        let root = try directory.canonical();
        var count: Int64 = 0;
        while let .Some(header) = try self.next() {
            if try self.extractCurrent(header, root) {
                count = count + 1;
            }
        }
        .Ok(count)
    }

    /// Unpacks the entry `header`, which `next()` just returned, under
    /// `root` (already canonical). `false` when the entry was skipped.
    internal mutating func extractCurrent(header: &TarHeader, root: &Path) -> Result[Bool, IoError] {
        // "./" and "." name the root itself: nothing to create.
        guard let .Some(relative) = try safeRelativePath(header.path) else {
            return .Ok(false)
        }
        let destination = root.joined(with: relative);
        match header.kind {
            .Directory => {
                try makeDirectories(root, relative.components());
                try File.setPermissions(destination, Permissions(header.mode | 448));
                .Ok(true)
            },
            .File => {
                try prepareParent(root, relative);
                var file = try File.create(destination);
                try self.copyData(into: file);
                try File.setPermissions(destination, Permissions(header.mode));
                .Ok(true)
            },
            .SymbolicLink => {
                try checkLinkTarget(header.path, header.linkTarget);
                try prepareParent(root, relative);
                try SymbolicLink.create(at: destination, to: Path(header.linkTarget));
                .Ok(true)
            },
            .HardLink => {
                // No hard-link call in std: copy the earlier entry instead.
                guard let .Some(targetRelative) = try safeRelativePath(header.linkTarget) else {
                    return .Err(tarError(.PermissionDenied, .UnsafePath(header.linkTarget.clone())))
                }
                let target = root.joined(with: targetRelative);
                try ensureInside(root, target);
                try prepareParent(root, relative);
                try File.copy(target, to: destination);
                .Ok(true)
            },
            _ => .Ok(false)
        }
    }

    /// Copies the current entry's data into `writer`.
    internal mutating func copyData[W](mutating into writer: W) -> Result[(), IoError] where W: Writable, W: not Copyable, W: not Static {
        var buffer = Array[UInt8](repeating: 0, count: 32768);
        loop {
            let n = try self.read(into: buffer.asMutableSlice());
            if n == 0 { break; }
            try writer.writeAll(from: buffer(0..<n));
        }
        writer.flush()
    }
}

/// Creates the directories of `relative` under `root` and removes a link or
/// file already at `relative` itself, so a write there can't be redirected.
func prepareParent(root: &Path, relative: &Path) -> Result[(), IoError] {
    var parts = relative.components();
    parts.popLast();
    try makeDirectories(root, parts);
    let destination = root.joined(with: relative);
    if let .Ok(existing) = Metadata.ofSymbolicLink(destination) {
        if not existing.isDirectory {
            try File.remove(destination);
        }
    }
    .Ok(())
}

/// Creates `root/parts...` one component at a time. A component that is
/// already a symbolic link must resolve inside `root`.
func makeDirectories(root: &Path, parts: &Array[String]) -> Result[(), IoError] {
    var current = root.clone();
    for part in parts {
        current = current.joined(with: Path(part));
        match Metadata.ofSymbolicLink(current) {
            .Ok(meta) => {
                if meta.isSymbolicLink {
                    try ensureInside(root, current);
                } else if not meta.isDirectory {
                    return .Err(IoError(kind: .NotADirectory).at(path: current.string))
                }
            },
            .Err(e) if e.kind == .NotFound => try Directory.create(current),
            .Err(e) => return .Err(e)
        }
    }
    .Ok(())
}

/// `path` as a relative path with `.` and empty components dropped, or
/// `None` when nothing is left (the archive root).
///
/// # Errors
///
/// `PermissionDenied` with cause `UnsafePath` for an absolute path or one
/// with a `..` component.
func safeRelativePath(path: String) -> Result[Optional[Path], IoError] {
    if path.starts(with: "/") {
        return .Err(tarError(.PermissionDenied, .UnsafePath(path.clone())))
    }
    var kept = String();
    for part in path.split(by: "/") {
        if part.isEmpty or part == "." { continue; }
        if part == ".." {
            return .Err(tarError(.PermissionDenied, .UnsafePath(path.clone())))
        }
        if not kept.isEmpty { kept.append("/"); }
        kept.append(part);
    }
    if kept.isEmpty { return .Ok(.None) }
    .Ok(.Some(Path(kept)))
}

/// Fails unless a link at `linkPath` pointing to `target` stays inside the
/// extraction directory: `target` is relative and its `..`s never climb
/// above the root, counting from the link's own directory.
func checkLinkTarget(linkPath: String, target: String) -> Result[(), IoError] {
    if target.starts(with: "/") or target.isEmpty {
        return .Err(tarError(.PermissionDenied, .UnsafePath(target.clone())))
    }
    // Depth of the link's directory below the root.
    var depth: Int64 = -1;
    for part in linkPath.split(by: "/") {
        if not part.isEmpty and part != "." { depth = depth + 1; }
    }
    for part in target.split(by: "/") {
        if part.isEmpty or part == "." { continue; }
        depth = if part == ".." { depth - 1 } else { depth + 1 };
        if depth < 0 {
            return .Err(tarError(.PermissionDenied, .UnsafePath(target.clone())))
        }
    }
    .Ok(())
}

/// Fails unless `path` resolves (following links) to `root` or below it.
func ensureInside(root: &Path, path: &Path) -> Result[(), IoError] {
    let resolved = try path.canonical();
    let r = root.string;
    let p = resolved.string;
    let prefix = if r.ends(with: "/") { r.clone() } else { r + "/" };
    if p == r or p.starts(with: prefix) {
        return .Ok(())
    }
    .Err(tarError(.PermissionDenied, .UnsafePath(path.string)))
}
