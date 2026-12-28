<p align="center">
<img src="docs/images/kestrel-hovering.png" alt="Kestrel" width="180">
</p>

<h1 align="center">Kestrel</h1>

<p align="center">
Clean syntax. Powerful types. Deterministic memory.
</p>

<p align="center">
<a href="https://kestrel-lang.com"><img src="https://img.shields.io/badge/website-kestrel--lang.com-orange" alt="Website"></a>
<a href="https://kestrel-lang.com/docs"><img src="https://img.shields.io/badge/docs-kestrel--lang.com-blue" alt="Docs"></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-green" alt="License"></a>
</p>

<p align="center">
<img src="docs/images/lsp-completions.png" alt="LSP Completions" width="600">
</p>

<p align="center">
<img src="docs/images/weather.jpeg" alt="Weather Dashboard" width="260">
<img src="docs/images/pokedex.jpeg" alt="Pokédex" width="260">
<img src="docs/images/apod.jpeg" alt="APOD Viewer" width="260">
</p>
<table align="center"><tr>
<td align="center" valign="middle"><img src="docs/images/wordle.jpeg" alt="Wordle" width="260"></td>
<td align="center" valign="middle"><img src="docs/images/life.png" alt="Game of Life" width="260"></td>
</tr></table>

## What is Kestrel?

Kestrel is a compiled programming language with deterministic memory management — no garbage collector, no borrow checker. It compiles to native code via Cranelift (fast debug builds) or LLVM (optimized builds) and ships with a full ecosystem: package manager, toolchain manager, web framework, HTTP client, serialization, compression, image codecs, terminal UIs, GPU bindings, a VS Code extension, and more — almost all of it written in Kestrel itself.

Kestrel is in its second preview series. People use it today for web apps, CLI and terminal tools, 2D games, and GPU programs.

> **See it live:** [wall.kestrel-lang.com](https://wall.kestrel-lang.com) is a public community sticky-note wall built entirely in Kestrel — Perch backend, SQLite, and an htmx frontend.

## Quick Start

```bash
# Install Kestrel
curl -fsSL https://kestrel-lang.com/install | sh

# Compile and run a program
kestrel build hello.ks && ./hello

# Or use Flock (package manager)
mkdir myproject && cd myproject && flock init && flock run
```

Or [build from source](#building-from-source) if you prefer.

## Contents

- [A Taste of Kestrel](#a-taste-of-kestrel)
- [Features](#features)
- [Ecosystem](#ecosystem)
- [Examples](#examples)
- [Editor Support](#editor-support)
- [Standard Library](#standard-library)
- [Building from Source](#building-from-source)

## A Taste of Kestrel

```kestrel
module Cafe

enum Roast {
    case Light
    case Dark
    case Custom(String)
}

struct Order {
    let drink: String
    let roast: Roast
    let shots: Int64

    var price: Int64 { self.shots * 250 }

    func receipt() -> String {
        let roast = match self.roast {
            .Light => "light",
            .Dark => "dark",
            .Custom(name) => name
        };
        "\(self.drink) (\(roast)) — $\(self.price / 100)"
    }
}

@main
func main() {
    let orders = [
        Order(drink: "Cortado", roast: .Dark, shots: 2),
        Order(drink: "Oat Latte", roast: .Light, shots: 3),
    ];

    orders.iter().filter { it.shots > 2 }.forEach { println(it.receipt()) };
}
```

## Features

### Type System

- **Protocols and extensions** — polymorphism with retroactive conformance and conditional conformance (`extend Box[T]: Equatable where T: Equatable`)
- **Monomorphized generics** — zero-cost abstractions with `where` clause constraints and associated types
- **Opaque and existential types** — `some P` keeps the concrete type static; `any P` boxes it for dynamic dispatch, with `as?` / `is` casts
- **Algebraic data types** — enums with associated values, `indirect` recursive enums, and exhaustive pattern matching
- **Derived conformances** — `@derive(Equatable, Hashable, Cloneable, Comparable)`
- **Type inference** — bidirectional constraint-based inference

### Memory Model

- **Value semantics** — copy-on-assignment, `not Copyable` for move-only types
- **References** — `&T` borrowed views with compile-time escape checking — no lifetime annotations, ever
- **Copy-on-write collections** — Array, Dictionary, Set, and the ordered and sorted maps and sets
- **RAII** — deterministic cleanup via `deinit`
- **Allocators** — collections and boxes take an allocator parameter; arenas are built in
- **`unsafe`** — raw pointers and unchecked operations are fenced behind `unsafe` functions and blocks
- **No GC, no borrow checker** — ownership is simple and predictable

### Ergonomics

- **Error handling** — `throws` / `try` sugar over `Result[T, E]`, and an `Error` protocol with causes
- **Closures** — trailing closure syntax, implicit `it` parameter; a closure's type says how it captures (`(T) -> U` views, `mutating`, or boxed `any`), and `some (T) -> U` parameters take any callable with no boxing
- **Expression sugar** — optional chaining (`a?.b`), the pipe operator (`x |> f`), and placeholder arguments (`f(_, 1)`)
- **Properties** — computed properties, `lazy` properties, and `willSet` / `didSet` observers
- **String interpolation** — `"\(expr)"` via the Formattable protocol, with format specifiers (`"\(x:.2)"`, `"\(n:#x)"`)
- **Iterators** — `for`-`in` loops with 20+ adapters (map, filter, zip, scan, take, ...)
- **C interop** — `@extern(.C)` for calling C functions and linking native libraries
- **Parameter labels** — named parameters for readable call sites
- **Flexible entry points** — mark any function `@main`; return `ExitCode`, an integer, `()`, or a throwing `Result` via the `Exitable` protocol

## Ecosystem

Kestrel ships with **Flock**, a package manager written in Kestrel:

```bash
mkdir myproject && cd myproject
flock init && flock run
```

Install tools globally with `flock install` — it builds optimized binaries (pass `--debug` to opt out) and drops them into `~/.flock/bin`:

```bash
flock install <org>/<pkg>   # install from the registry
flock install               # install the current package's binaries
```

See the [Flock README](lang/flock/README.md) for the full command reference.

Packages in this repository, by area. Each links to its README.

**Web and networking**

| Package | Description |
| --- | --- |
| [perch](lang/perch) | Web framework — typed extractors, typed middleware context, throwing handlers, response compression |
| [swoop](lang/swoop) | HTTP/HTTPS client |
| [http](lang/http) | Shared HTTP types and content encodings |
| [html-builder](lang/html-builder) | Type-safe HTML DSL |
| [plume](lang/plume) | String templates |

**Serialization**

| Package | Description |
| --- | --- |
| [quill](lang/quill) | Format-agnostic serialization (`Serialize` / `Deserialize`) |
| [quill-json](lang/quill-json) | JSON, JSON5/JSONC and JSON Lines |
| [quill-toml](lang/quill-toml) | TOML 1.0 |
| [quill-yaml](lang/quill-yaml) | YAML 1.2 |
| [quill-csv](lang/quill-csv) | CSV and TSV |
| [quill-msgpack](lang/quill-msgpack) | MessagePack |
| [quill-cbor](lang/quill-cbor) | CBOR |
| [quill-form](lang/quill-form) | `application/x-www-form-urlencoded` |
| [quill-env](lang/quill-env) | `.env` files |

**Compression and archives**

| Package | Description |
| --- | --- |
| [deflate](lang/deflate) | DEFLATE, zlib and gzip |
| [brotli](lang/brotli) | Brotli decompression |
| [zstd](lang/zstd) | Zstandard, over the system libzstd |
| [tar](lang/tar) | tar archives (ustar, PAX, GNU) |

**Text, data and math**

| Package | Description |
| --- | --- |
| [regex](lang/regex) | Regular expressions, matched in linear time |
| [encoding](lang/encoding) | Base64, hex, percent-encoding and charset decoding |
| [bignum](lang/bignum) | `BigInt` and `Decimal` |
| [containers](lang/containers) | SlotMap, LRU cache, BitSet, Multiset, MultiMap, BiMap, Trie, Rope, IntervalMap, … |
| [datetime](lang/datetime) | Dates, times and time zones |
| [semver](lang/semver) | Semantic versions and version requirements |
| [uuid](lang/uuid) | UUID generation and parsing |
| [linalg](lang/linalg) | Float32 vectors and matrices for graphics |

**Images**

| Package | Description |
| --- | --- |
| [images](lang/images) | Image decoding, encoding and processing; PNG, QOI, BMP and ICO built in |
| [images-jpeg](lang/images-jpeg) | JPEG |
| [images-webp](lang/images-webp) | WebP |
| [images-gif](lang/images-gif) | GIF, still and animated |
| [images-tiff](lang/images-tiff) | TIFF |
| [images-exr](lang/images-exr) | OpenEXR |
| [images-hdr](lang/images-hdr) | Radiance HDR |
| [images-dds](lang/images-dds) | DDS (BC1–BC7) |
| [images-tga](lang/images-tga) | TGA |
| [images-pnm](lang/images-pnm) | Netpbm and PFM |
| [images-psd](lang/images-psd) | Photoshop PSD/PSB |
| [images-heif](lang/images-heif) | AVIF and HEIC headers and metadata |
| [images-jxl](lang/images-jxl) | JPEG XL headers and metadata |

**Terminal and CLI**

| Package | Description |
| --- | --- |
| [clutch](lang/clutch) | CLI argument parser with help and shell completions |
| [ansi](lang/ansi) | ANSI styling and color detection |
| [tui](lang/tui) | Terminal UIs: widgets, layout, input, inline and fullscreen |
| [ignore](lang/ignore) | gitignore-style rules and a filtered file finder |

**Graphics, games and native**

| Package | Description |
| --- | --- |
| [sdl](lang/sdl) | SDL2 bindings |
| [wgpu](lang/wgpu) | WebGPU bindings over wgpu-native |
| [talon-sqlite](lang/talon-sqlite) | SQLite |
| [crypto](lang/crypto) | Hashes, HMAC, KDFs, password hashing and AEAD |

Also included: **[Jessup](lang/jessup)**, the toolchain manager (like rustup): `jessup install nightly`, per-project toolchains, and `jessup doctor`.

## Examples

| Example | Description | Complexity |
| --- | --- | --- |
| [Notes App](examples/notes-frontend/) | Full-stack web app with htmx, perch backend, and SQLite database | Advanced |
| [Weather Dashboard](examples/weather) | Full-stack web app with Perch, htmx, and Open-Meteo API | Advanced |
| [Pokédex](examples/pokedex) | Kanto Pokédex using PokéAPI, Perch, and Plume | Advanced |
| [Wordle](examples/wordle) | Wordle clone with shareable URL state | Intermediate |
| [APOD](examples/apod) | NASA Astronomy Picture of the Day viewer | Intermediate |
| [Counter](examples/counter) | HTMX counter app with Perch | Beginner |
| [Game of Life](examples/life) | Conway's Game of Life with SDL2 | Intermediate |
| [Breakout](examples/breakout) | Terminal brick breaker with Iterator-based game loop | Intermediate |
| [Snake](examples/snake) | Terminal snake with RAII terminal management | Intermediate |
| [Pong](examples/pong) | Terminal pong with AI opponent | Intermediate |
| [SDL Pong](examples/sdl_pong) | Graphical pong via SDL2 FFI bindings | Intermediate |
| [Kestrelcraft](examples/aerie) | Voxel sandbox on floating islands, drawn with wgpu | Advanced |
| [wgpu samples](examples/wgpu_triangle) | Triangle, cube, scene and compute programs on WebGPU (`examples/wgpu_*`) | Intermediate |
| [Rosetta Code](examples/rosetta) | 232 Rosetta Code tasks using only the standard library | Beginner–Advanced |
| [Benchmarks Game](examples/benchmarks-game) | The ten Benchmarks Game programs, with a harness comparing other languages | Advanced |
| [wgpu Compute](examples/wgpu_compute) | Headless GPU compute with a WGSL shader via wgpu | Intermediate |

## Editor Support

Kestrel ships with a language server (`kestrel-lsp`) with diagnostics, completions, go-to-definition, rename, and more. Install the [VS Code extension](https://github.com/kestrellang/vscode-kestrel) to get started.

<p align="center">
<img src="docs/images/lsp-editor.png" alt="Kestrel in VS Code" width="600">
</p>

## Standard Library

All public stdlib types are auto-imported — no `import` statements needed. The standard library covers:

| Module | Contents |
| --- | --- |
| `std.core` | Primitive protocols, operators, ranges, the calling protocols behind closures |
| `std.collections` | `Array`, `Dictionary`, `Set`, `Deque`, `Heap`, ordered and sorted maps and sets, slices |
| `std.text` | `String`, `Char`, formatting, Unicode, display width |
| `std.numeric` | Integer and float types, overflow-checked and wrapping arithmetic, random numbers |
| `std.iter` | `Iterator` and its adapters |
| `std.result` | `Optional`, `Result`, the `Error` protocol |
| `std.memory` | Allocators, arenas, `Box`, `RcBox`, `CowBox`, pointers |
| `std.files` | `File`, `Path`, `Directory` (with `walk`), `Glob`, metadata |
| `std.streams` | `Readable` / `Writable` streams, buffering, and `Transform` adapters |
| `std.network` | TCP, UDP and Unix sockets, name lookup |
| `std.system` | Processes (`Command`), environment, platform, exit codes |
| `std.time` | `Duration`, clocks |
| `std.ffi` | C strings and C interop helpers |

See the full [Standard Library Reference](https://kestrel-lang.com/reference/stdlib) (generated copy in [docs/stdlib](docs/stdlib/std.md)).

## Status

Kestrel is in preview — expect breaking changes between releases. The latest release is 0.17; the `nightly` branch is 0.20, the last stretch of the Preview 2 series (see the [roadmap](ROADMAP.md)). `jessup install nightly` installs it.

- **macOS** is the primary platform; **Linux** is supported but less tested
- **Two codegen backends** — Cranelift for unoptimized builds (`-O0`, fast compiles) and LLVM 18 for optimized builds (`-O1`, `-O2`)
- **Optimized builds** — `kestrel build -O 2` for release binaries; `flock install` builds optimized by default
- **WebAssembly** — `--target wasm64-unknown-emscripten` builds for the browser through `emcc` (see [tooling](docs/tooling.md))
- **Windows** is not currently supported

## Building from Source

Requires Rust (the version is pinned in `rust-toolchain.toml`, so `rustup` picks it up) and LLVM 18 with its development files (`brew install llvm@18`, or `llvm-18-dev` on Debian/Ubuntu). If the build can't find LLVM, point it there with `LLVM_SYS_181_PREFIX` (for example `/usr/lib/llvm-18` or `$(brew --prefix llvm@18)`).

```bash
git clone https://github.com/kestrellang/kestrel
cd kestrel
cargo install --path .

# Flock is written in Kestrel; bootstrap it with the compiler you just built
cargo build --release --bin kestrel
lang/flock/bootstrap.sh
```

Development happens on the `nightly` branch; `main` holds releases. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Apache-2.0 — see [LICENSE](LICENSE).
