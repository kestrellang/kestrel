// A small tar tool over the tar package, driven by tests/run.sh:
//
//   tartool list <archive>             prints "<kind> <size> <mode> <path> -> <link>"
//   tartool extract <archive> <dir>    unpacks (.tar.gz/.tgz through GzipDecoder)
//   tartool create <dir> <archive>     packs <dir>'s contents (gzip for .tar.gz)
//
// Exits 1 and prints the error on failure.

module tar.tests

import tar.(TarReader, TarWriter, TarHeader, EntryKind)
import deflate.(GzipDecoder, GzipEncoder)

func kindName(kind: EntryKind) -> String {
    match kind {
        .File => "file", .HardLink => "hardlink", .SymbolicLink => "symlink",
        .CharacterDevice => "chardev", .BlockDevice => "blockdev",
        .Directory => "dir", .Fifo => "fifo", .Other(f) => "other(\(f))"
    }
}

func isGzip(path: String) -> Bool {
    path.ends(with: ".gz") or path.ends(with: ".tgz")
}

func list[R](mutating archive: TarReader[R]) -> Result[(), IoError] where R: Readable, R: not Copyable, R: not Static {
    while let .Some(header) = try archive.next() {
        println("\(kindName(header.kind)) \(header.size) \(header.mode) \(header.path) -> \(header.linkTarget)");
    }
    .Ok(())
}

func run(args: Array[String]) -> Result[(), IoError] {
    let command = args(1);
    if command == "list" {
        let file = try File.open(Path(args(2)));
        if isGzip(args(2)) {
            var archive = TarReader(file.buffered().transformed(by: GzipDecoder()));
            return list(archive)
        }
        var archive = TarReader(file.buffered());
        return list(archive)
    }
    if command == "extract" {
        let file = try File.open(Path(args(2)));
        let count = if isGzip(args(2)) {
            var archive = TarReader(file.buffered().transformed(by: GzipDecoder()));
            try archive.extractAll(to: Path(args(3)))
        } else {
            var archive = TarReader(file.buffered());
            try archive.extractAll(to: Path(args(3)))
        };
        println("extracted \(count)");
        return .Ok(())
    }
    if command == "create" {
        let source = Path(args(2));
        var names = Array[String]();
        for entry in try Directory.entries(source) { names.append((try entry).name); }
        names.sort();
        let out = try File.create(Path(args(3)));
        if isGzip(args(3)) {
            var writer = TarWriter(TransformWriter(BufferedWriter(out), transform: GzipEncoder()));
            for name in names { try writer.appendTree(from: source.joined(with: Path(name)), as: name); }
            var gz = try writer.finish();
            var buffered = try gz.finish();
            return buffered.flush()
        }
        var writer = TarWriter(BufferedWriter(out));
        for name in names { try writer.appendTree(from: source.joined(with: Path(name)), as: name); }
        var buffered = try writer.finish();
        return buffered.flush()
    }
    .Err(IoError(kind: .InvalidInput))
}

@main
func main() -> Int64 {
    match run(Process.arguments()) {
        .Ok(_) => 0,
        .Err(e) => {
            println("error: \(e)");
            1
        }
    }
}
