# tar

Read and write tar archives over any stream, in pure Kestrel. It reads
ustar, PAX and GNU archives, so anything GNU tar or bsdtar writes
works. It writes POSIX ustar, with PAX headers for names that don't fit.
There's no compression inside: stack a codec from `deflate` (or another
`std.streams.Transform`) under it.

## Installation

```toml
[dependencies]
tar = { path = "../../lang/tar" }
```

## Usage

```kestrel
import tar.(TarReader, TarWriter, TarHeader)
import deflate.(GzipDecoder, GzipEncoder)

// Unpack a .tar.gz, streaming: nothing is held in memory.
var archive = TarReader((try File.open("pkg.tar.gz")).buffered().transformed(by: GzipDecoder()));
try archive.extractAll(to: Path("out"));

// Walk entries and read the ones you want.
var logs = TarReader((try File.open("logs.tar")).buffered());
while let some header = try logs.next() {
    if header.path.ends(with: ".log") { println(try logs.readText()); }
}

// Pack a directory into a .tar.gz.
var writer = TarWriter(TransformWriter(try File.create("src.tar.gz"), transform: GzipEncoder()));
try writer.appendTree(from: Path("src"), as: "src");
let gzip = try writer.finish();      // writes the end-of-archive blocks
try gzip.finish();                   // writes the gzip trailer
```

## API

| Item | What it is |
|---|---|
| **TarReader[R]** | `next()` returns each entry's `TarHeader`. The reader is then `Readable` over that entry's data. `extractAll(to:)` unpacks everything. |
| **TarWriter[W]** | `append(header, data:)` and `append(header, from: reader)` add entries. `appendPath` adds one file, directory or link from disk, and `appendTree` adds a directory recursively. `finish()` ends the archive. |
| **TarHeader** | path, kind, size, mode, modified (seconds), user and group ids and names, link target. `TarHeader.file`, `.directory` and `.symbolicLink` build one. |
| **EntryKind** | `File`, `HardLink`, `SymbolicLink`, `Directory`, devices, `Fifo`, `Other(flag)` |
| **TarError** | The cause of the `IoError`s this package returns: bad header, bad PAX record, truncated, unsafe path, size mismatch. Conforms to `Error`. |

## Extraction safety

`extractAll` refuses (`PermissionDenied`, cause `UnsafePath`) any entry
with an absolute path or a `..` component. It also refuses any symbolic
link whose target is absolute or climbs above the extraction directory.
Directories are created one component at a time. A component that is
already a link must resolve inside the target, so links planted by
earlier entries can't redirect later writes. An existing link at a file's
destination is replaced, not followed.

What isn't restored: modification times, owners, devices and FIFOs.
Hard links are extracted as copies, because std has no hard-link call.
`appendTree` stores hard-linked files as separate copies.

## Tests

```sh
lang/tar/tests/run.sh
```

It runs in-memory round trips and malformed-archive checks
(`tests/checks.ks`). It then reads archives that GNU tar and bsdtar made
from a fixture tree with long, split and non-ASCII names, links and odd
modes, and checks the extracted tree is byte for byte the same. The
archives this package writes must extract the same way with both tools.
Last, it checks that archives built to escape the target directory are
all refused.
