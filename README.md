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

<table align="center">
<tr>
<td align="center"><img src="docs/images/kestrelcraft.jpeg" alt="Kestrelcraft, a voxel sandbox drawn with wgpu" width="400"><br><sub><a href="examples/aerie">Kestrelcraft</a> · wgpu</sub></td>
<td align="center"><img src="docs/images/wgpu-scene.png" alt="An instanced, lit 3D scene" width="400"><br><sub><a href="examples/wgpu_scene">wgpu scene</a></sub></td>
</tr>
<tr>
<td align="center"><img src="docs/images/tui-dashboard.png" alt="A terminal dashboard built with tui" width="400"><br><sub><a href="lang/tui">tui</a> dashboard</sub></td>
<td align="center"><img src="docs/images/flock-browse.png" alt="Flock's package browser" width="400"><br><sub><a href="lang/flock">flock</a> package browser</sub></td>
</tr>
<tr>
<td align="center" colspan="2"><img src="docs/images/lsp-completions.png" alt="Completions from kestrel-lsp in VS Code" width="600"><br><sub><a href="#editor-support">kestrel-lsp</a> in VS Code</sub></td>
</tr>
</table>

Kestrel is a compiled language with deterministic memory management: no garbage collector and no borrow checker. It builds native code with Cranelift (fast debug builds) or LLVM (optimized builds), and its toolchain, package manager and libraries are written almost entirely in Kestrel.

> **See it live:** [wall.kestrel-lang.com](https://wall.kestrel-lang.com) is a community sticky-note wall built in Kestrel with Perch, SQLite and htmx.

## Quick Start

```bash
curl -fsSL https://kestrel-lang.com/install | sh

mkdir hello && cd hello
flock init && flock run
```

Or [build from source](#building-from-source).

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

- **Value semantics without a GC.** Copy-on-assignment, move-only `not Copyable` types, RAII via `deinit`, and `&T` references checked at compile time with no lifetime annotations.
- **Protocols and generics.** Monomorphized generics, associated types, extensions, conditional conformance, `@derive`, and both `some P` (static) and `any P` (boxed) types.
- **Enums and pattern matching.** Associated values, `indirect` recursive enums, exhaustive `match`.
- **Closures that say how they capture.** Plain closures borrow, `mutating` ones write back, `any` ones own their state, and `some (T) -> U` parameters take any callable without boxing.
- **Errors as values.** `throws` / `try` over `Result`, plus optional chaining (`a?.b`), the pipe operator (`x |> f`) and placeholder arguments (`f(_, 1)`).
- **A batteries-included std.** Collections, text, files, streams, networking, processes and time, all auto-imported. See the [reference](https://kestrel-lang.com/reference/stdlib).
- **C interop.** `@extern(.C)` to call native libraries, and `--target wasm64-unknown-emscripten` for the browser.

The [language guide](docs/language/) covers each feature in depth.

## Ecosystem

**Flock** builds, tests, publishes and installs packages; **Jessup** installs and switches toolchains (`jessup install nightly`). Some of the packages in [`lang/`](lang/):

| | |
| --- | --- |
| **Web** | [perch](lang/perch) (server framework), [swoop](lang/swoop) (HTTP client), [html-builder](lang/html-builder) |
| **Data** | [quill](lang/quill) with JSON, TOML, YAML, CSV, MessagePack and CBOR formats; [talon-sqlite](lang/talon-sqlite) |
| **Terminal** | [clutch](lang/clutch) (CLI parsing), [tui](lang/tui), [ansi](lang/ansi) |
| **Graphics** | [wgpu](lang/wgpu), [sdl](lang/sdl), [images](lang/images) with a dozen codecs |
| **Utilities** | [regex](lang/regex), [datetime](lang/datetime), [bignum](lang/bignum), [containers](lang/containers), [deflate](lang/deflate), [zstd](lang/zstd) |
| **Security** | [crypto](lang/crypto), [jwt](lang/jwt) and [jwks](lang/jwks), [x509](lang/x509), [otp](lang/otp) |

See [all packages](docs/packages.md).

## Examples

Full programs live in [`examples/`](examples/): web apps ([weather](examples/weather), [Pokédex](examples/pokedex), [notes](examples/notes-frontend)), games ([Kestrelcraft](examples/aerie), [Game of Life](examples/life), [Breakout](examples/breakout), [Snake](examples/snake)), GPU samples (`examples/wgpu_*`), [232 Rosetta Code tasks](examples/rosetta), and the [Benchmarks Game](examples/benchmarks-game).

## Editor Support

`kestrel-lsp` provides diagnostics, completions, go-to-definition and rename. Install the [VS Code extension](https://github.com/kestrellang/vscode-kestrel) to use it.

## Status

Kestrel is in preview, so expect breaking changes. The latest release is 0.17, and the `nightly` branch is 0.20 (see the [roadmap](ROADMAP.md)). macOS is the primary platform, Linux is supported, and Windows is not yet.

## Building from Source

You need Rust (pinned in `rust-toolchain.toml`) and LLVM 18 with its development files (`brew install llvm@18`, or on Debian and Ubuntu `llvm-18-dev` plus the libraries it links: `libzstd-dev`, `libxml2-dev`, `libffi-dev` and `zlib1g-dev`). If the build can't find LLVM, set `LLVM_SYS_181_PREFIX`, for example to `/usr/lib/llvm-18`.

```bash
git clone https://github.com/kestrellang/kestrel && cd kestrel
cargo build --release --bin kestrel
lang/flock/bootstrap.sh          # flock is written in Kestrel
```

Development happens on `nightly`; see [CONTRIBUTING.md](CONTRIBUTING.md) and the [docs](docs/README.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
