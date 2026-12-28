# Zstd

Zstandard (RFC 8878) compression and decompression for Kestrel, over the
system libzstd's stable streaming API, plus the `zstd` Content-Encoding.

Needs libzstd at link time (`libzstd-dev` on
Debian and Ubuntu, `zstd` in Homebrew). The package links it through
`[build] link = ["zstd"]`.

## Installation

```toml
[dependencies]
zstd = { path = "../../lang/zstd" }
```

## Usage

```kestrel
import zstd.(Zstd, ZstdDecoder, ZstdEncoder)

let packed = try Zstd.compress(data, level: 19);      // Result[Array[UInt8], ZstdError]
let unpacked = try Zstd.decompress(packed);           // concatenated frames decode as one
```

`ZstdDecoder` and `ZstdEncoder` are `std.streams.Transform`s:

```kestrel
var reader = (try File.open("data.zst")).buffered().transformed(by: ZstdDecoder());
let text = try reader.readText();                     // a truncated file is IoError.UnexpectedEnd

var writer = TransformWriter(try File.create("log.zst"), transform: ZstdEncoder(level: 3));
try writer.writeAll(from: data);
let file = try writer.finish();
```

Frames are written with a content checksum. `ZstdDecoder(maxWindowLog:)`
refuses frames with larger windows than `1 << maxWindowLog` bytes; the
default accepts libzstd's limit (128 MiB).

### Content-Encoding

`ZstdDecoding` plugs `zstd` into http's `ContentDecoders`. It lives here, not
in http, so http doesn't link libzstd. It refuses windows over 8 MiB, as RFC
9659 allows.

```kestrel
import zstd.(ZstdDecoding)
import http.encoding.(ContentDecoders)
import swoop.swoop.(Swoop)

let decoders = ContentDecoders.standard().adding(ZstdDecoding());
let client = Swoop().contentDecoders(decoders);       // Accept-Encoding: gzip, deflate, br, zstd
```

## Tests

```sh
lang/zstd/tests/run.sh
ZSTD_TESTDATA=path/to/zstd/tests lang/zstd/tests/run.sh
```

- `checks.ks`: round trips at several levels and read and write sizes,
  frame boundaries, truncated and corrupt input, and the Content-Encoding.
- With the `zstd` tool: its output (levels, `--fast`, `--long=27`,
  `--no-check`, multithreaded, several frames) decodes here, and this
  package's output decodes there.
- With `ZSTD_TESTDATA` (a github.com/facebook/zstd checkout's `tests`), the
  golden files: every file decodes here exactly when the `zstd` tool, on the
  same libzstd, decodes it.
