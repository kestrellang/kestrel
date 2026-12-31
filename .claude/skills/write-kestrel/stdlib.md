# The standard library

Exact signatures: https://kestrel-lang.com/reference/stdlib, or the std
source itself. Every public std item is auto-imported.

**Check before you call.** Std APIs get renamed between releases. Find the
std the compiler uses with `kestrel build --verbose file.ks` (it prints
`Loading stdlib from <dir>`, normally `<toolchain>/lib/std`), then grep it
before using a method you haven't seen this session:
`rg 'func readText' <dir>`. Each module is a directory (`<dir>/files/`,
`<dir>/system/`, …).

## Where things live

| Module | What's in it |
|---|---|
| `std.core` | `Bool`, ranges (`Range`, `ClosedRange`, …), operator and literal protocols, `Equatable`, `Comparable`, `Hashable`, `Cloneable`, `Defaultable`, `Indirection`, `DecaysFrom`, the `Error` protocol, the calling protocols (`Callable`, `MutatingCallable`, `ConsumingCallable`) |
| `std.numeric` | `Int8`…`UInt64`, `Float32`/`Float64`, `Numeric`/`Integer`/`FloatingPoint`, random (`DefaultRandom`, `SystemRandom`, `ChaCha8`) |
| `std.text` | `String`, `StringSlice`, `Char`, `StringBuilder`, views (`bytes`, `chars`, `graphemes`, `lines`, `words`), formatting (`Formattable`, `Formatter`) |
| `std.collections` | `Array`, `Slice`, `Dictionary`, `Set`, `OrderedDictionary`, `OrderedSet`, `SortedDictionary`, `SortedSet`, `Deque`, `Heap`, hashers, `SeqRange` / `SliceIndex` |
| `std.iter` | `Iterator`, `Iterable` and the adapters (`map`, `filter`, `zip`, `enumerate`, `chain`, …) |
| `std.result` | `Optional`, `Result` |
| `std.memory` | `Pointer`, `RawPointer`, `Allocator`, `SystemAllocator`, `ArenaAllocator`, boxes (`RcBox`, `CowBox`, `OwnedBox`), `Layout`, `UnsafeSlice` |
| `std.streams` | `print` / `println` / `eprintln` / `readLine`, `Readable` / `Writable`, buffered readers and writers, `Transform` (with `TransformReader` / `TransformWriter`), `IoError` |
| `std.files` | `Path`, `File`, `Directory` (incl. `walk`), `Metadata`, `OpenOptions`, `Glob`, `GlobSet` |
| `std.system` | `Process` (arguments, exit), `Environment`, `Command` (run programs), `ExitCode`, `Machine` / `Platform` |
| `std.time` | `Duration`, `Stopwatch`, `sleep(for:)` |
| `std.network` | `TcpListener`, `TcpStream`, `UdpSocket`, `UnixStream`, `IpAddress`, `SocketAddress` |
| `std.ffi` | `CString`, `FFISafe` |

## First-party packages

Reach for these before writing your own. They live in the `kestrel/` org on
the flock registry (https://kestrel-lang.com/flock has each one's page and
docs; check it for what's published). Add one with `flock add kestrel/<name>`.

| Area | Packages |
|---|---|
| CLI and terminal | `clutch` (argument parsing), `ansi` (styling, colors), `tui` (widgets, layout, input) |
| Web | `http` (shared types), `swoop` (client), `perch` (server framework), `html-builder`, `plume` (string templates) |
| Data formats | `quill` (format-agnostic values) with `quill/json`, `quill/toml`, `quill/yaml`, `quill/csv`, `quill/cbor`, `quill/msgpack`, `quill/env`, `quill/form` |
| Text and encoding | `regex`, `encoding` (base64, hex, percent, charsets), `semver`, `uuid` |
| Compression and archives | `deflate` (zlib, gzip), `brotli`, `zstd`, `tar` |
| Security | `crypto` (hashes, HMAC, KDFs, AEAD, signatures, key agreement), `jwt`, `otp` |
| Numbers and collections | `bignum` (BigInt, Decimal), `containers` (SlotMap, LruCache, BitSet, …), `vecmath` |
| Time | `datetime` (dates, times, time zones) |
| Storage | `talon-sqlite` |
| Images | `images` (PNG, QOI, BMP, ICO) plus `images/jpeg`, `/webp`, `/gif`, `/tiff`, `/psd`, `/exr`, `/hdr`, `/tga`, `/pnm`, `/dds`; `/heif` and `/jxl` read headers only |
| Graphics | `sdl` (SDL2), `wgpu` (WebGPU) |
| Files | `ignore` (gitignore rules, filtered file walks) |

## Common call shapes

```kestrel
module StdTour

@main
func main() -> Int64 {
    // Files: single-name params are positional. A string literal is a Path.
    match File.writeText("/tmp/out.txt", "hello\n") { .Ok(_) => (), .Err(e) => { eprintln("write: \(e)"); return 1; } };
    guard let .Ok(text) = File.readText("/tmp/out.txt") else { return 1; }
    print(text);

    // Process and environment
    let args = Process.arguments();                 // Array[String], args(0) is the program
    let home = Environment.variable("HOME") ?? "";

    // Running programs
    match Command("echo").argument("hi").output() {
        .Ok(o) => print(o.standardOutputText() ?? ""),
        .Err(e) => eprintln("\(e)")
    };

    // Text
    let fields = "a,b,,c".split(by: ",");           // lazy view of &StringSlice
    let joined = ["x", "y"].joined(by: "-");
    let n = Int64(parsing: "42") ?? 0;              // parse returns Optional
    let shout = home.trimmed().uppercased();
    var sb = StringBuilder();
    sb.append("built");
    let built = sb.build();

    // Collections
    var counts: [String: Int64] = [:];
    counts("a") = 1;                                // insert or overwrite
    let a = counts("a") ?? 0;                       // lookup is Optional
    for (key, value) in counts { println("\(key)=\(value)"); }
    let _ = counts.remove("a");
    var seen: Set[Int64] = [];
    seen.insert(3);

    // Time
    let watch = Stopwatch.start();
    sleep(for: Duration.milliseconds(1));
    let _ = watch.elapsed;

    println("\(args.count) \(joined) \(n) \(a) \(built) \(shout.isEmpty)");
    0
}
```

## Patterns worth knowing

- String length: `s.bytes.count` (O(1)) or `s.chars.count` (O(n)); no `s.count`.
- `Array`, `String`, `Dictionary` and `Set` take an allocator type parameter
  that defaults to `GlobalAllocator` (= `SystemAllocator`). You only name it
  to use another allocator such as `ArenaAllocator`.
- An `Optional` interpolated whole prints as `Some(…)`; unwrap it first.
- `readLine()` returns `Result[Optional[String], IoError]`: an error, a line,
  or end of input.
- `exit(code)` ends the process immediately. Prefer returning an exit code
  from `@main`.
