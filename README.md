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

Kestrel is a compiled programming language with deterministic memory management — no garbage collector, no borrow checker. It compiles to native code via Cranelift (default) or LLVM and ships with a full ecosystem: package manager, web framework, HTTP client, VS Code extension, and more — many written in Kestrel itself.

Currently in its first preview release, Kestrel can be used to write 2D games, CLI tools, and web apps.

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
        }
        "\(self.drink) (\(roast)) — $\(self.price / 100)"
    }
}

@main
func main() {
    let orders = [
        Order(drink: "Cortado", roast: .Dark, shots: 2),
        Order(drink: "Oat Latte", roast: .Light, shots: 3),
    ];

    orders.filter { it.shots > 2 }.forEach { println(it.receipt()) };
}
```

## Features

### Type System

- **Protocols and extensions** — polymorphism with retroactive conformance
- **Monomorphized generics** — zero-cost abstractions with `where` clause constraints
- **Algebraic data types** — enums with associated values and exhaustive pattern matching
- **Type inference** — bidirectional constraint-based inference

### Memory Model

- **Value semantics** — copy-on-assignment, `not Copyable` for move-only types
- **References** — `&T` borrowed views with compile-time escape checking — no lifetime annotations, ever
- **Copy-on-write collections** — Array, Dictionary, Set
- **RAII** — deterministic cleanup via `deinit`
- **No GC, no borrow checker** — ownership is simple and predictable

### Ergonomics

- **Error handling** — `throws` / `try` sugar over `Result[T, E]`
- **Closures** — trailing closure syntax, implicit `it` parameter
- **String interpolation** — `"\(expr)"` via the Formattable protocol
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

Available packages:

| Package | Description |
| --- | --- |
| [kestrel/perch](https://kestrel-lang.com/flock/kestrel/perch) | Web framework — routing, middleware, generic context |
| [kestrel/swoop](https://kestrel-lang.com/flock/kestrel/swoop) | HTTP/HTTPS client |
| [kestrel/clutch](https://kestrel-lang.com/flock/kestrel/clutch) | CLI argument parser |
| [kestrel/quill](https://kestrel-lang.com/flock/kestrel/quill) | Serialization framework |
| [kestrel/quill-json](https://kestrel-lang.com/flock/kestrel/quill-json) | JSON support for Quill |
| [kestrel/quill-toml](https://kestrel-lang.com/flock/kestrel/quill-toml) | TOML support for Quill |
| [kestrel/http](https://kestrel-lang.com/flock/kestrel/http) | Shared HTTP types |
| [kestrel/plume](https://kestrel-lang.com/flock/kestrel/plume) | Template engine |
| [kestrel/talon-sqlite](https://kestrel-lang.com/flock/kestrel/talon-sqlite) | SQLite Wrapper |
| [kestrel/uuid](https://kestrel-lang.com/flock/kestrel/uuid) | UUID Type |
| [kestrel/html-builder](https://kestrel-lang.com/flock/kestrel/html-builder) | HTML DSL |
| [kestrel/sdl](https://kestrel-lang.com/flock/kestrel/sdl) | SDL Bindings |
| [kestrel/crypto](https://kestrel-lang.com/flock/kestrel/crypto) | Crypto primitives |
| [kestrel/datetime](https://kestrel-lang.com/flock/kestrel/datetime) | Datetime library |
| [kestrel/semver](https://kestrel-lang.com/flock/kestrel/semver) | Semantic versions and version requirements |
| [ansi](lang/ansi) | Terminal colors, styles, escape sequences and color detection (not yet published) |
| [tui](lang/tui) | Terminal UIs: widgets, layout, input, prompts, inline and fullscreen (not yet published) |
| [ignore](lang/ignore) | gitignore-style ignore rules and a filtered file finder (not yet published) |
| [jwt](lang/jwt) | Signed JSON Web Tokens and JWK sets (not yet published) |
| [jwks](lang/jwks) | Checks JWTs against the keys an identity provider publishes (not yet published) |
| [x509](lang/x509) | Reads X.509 certificates and checks who issued them, for whom and for what (not yet published) |
| [otp](lang/otp) | One-time passwords for two-factor login: TOTP and HOTP (not yet published) |
| [wgpu](lang/wgpu) | WebGPU bindings over wgpu-native (compute; not yet published) |
| [containers](lang/containers) | SlotMap, LruCache, BitSet, Multiset, MultiMap, BiMap, DisjointSet, Trie, Rope and IntervalMap (not yet published) |

Also included: **Jessup** (toolchain version manager, like rustup).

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
| [wgpu Compute](examples/wgpu_compute) | Headless GPU compute with a WGSL shader via wgpu | Intermediate |

## Editor Support

Kestrel ships with a language server (`kestrel-lsp`) with diagnostics, completions, go-to-definition, rename, and more. Install the [VS Code extension](https://github.com/kestrellang/vscode-kestrel) to get started.

<p align="center">
<img src="docs/images/lsp-editor.png" alt="Kestrel in VS Code" width="600">
</p>

## Standard Library

All public stdlib types are auto-imported — no `import` statements needed. See the full [Standard Library Reference](https://kestrel-lang.com/reference/stdlib).

## Status

Kestrel is in early preview — expect breaking changes between releases.

- **macOS** is the primary platform; **Linux** is supported but less tested
- **Two codegen backends** — Cranelift for unoptimized builds (`-O0`, fast compiles) and LLVM 18 for optimized builds (`-O1`, `-O2`)
- **Optimized builds** — `kestrel build -O 2` for release binaries; `flock install` builds optimized by default
- **Windows** is not currently supported

## Building from Source

Requires Rust 2024 edition (1.85+).

```bash
git clone https://github.com/kestrellang/kestrel
cd kestrel
cargo install --path .
```

## License

Apache-2.0 — see [LICENSE](LICENSE).
