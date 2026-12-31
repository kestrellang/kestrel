# Kestrel Toolchain Reference

> Verified against `./kestrel --help`, `flock --help` and the flock and jessup READMEs on nightly, 2026-12-28.
> Only flags that exist in the compiler are documented here.

The toolchain has three layers:

| Tool | Role |
|---|---|
| [`kestrel`](#the-kestrel-cli) | The compiler. Compiles `.ks` files into an executable, and dumps compiler-internal representations for debugging. |
| [`flock`](#flock--package-manager) | Package manager and build tool. `new`/`build`/`run`/`check`/`test`/`add`/`install`/`publish` for whole packages; invokes `kestrel` under the hood. |
| [`jessup`](#jessup--toolchain-installer) | Toolchain installer and version manager. Installs `kestrel`, `flock`, `kestrel-lsp`, and the stdlib. |

Day-to-day project work goes through `flock`; `kestrel` is what you reach for
when compiling individual files or inspecting the compiler pipeline.

---

## The `kestrel` CLI

```
kestrel <COMMAND> [OPTIONS]

Commands:
  build  Build an executable from source files
  check  Report errors and warnings without building
  fmt    Format source files in place
```

`kestrel dump`, for working on the compiler itself, is
[documented below](#kestrel-dump--inspecting-compiler-stages) but hidden from
`--help`. There is no `kestrel run`; that is a `flock` command (see
[flock](#flock--package-manager)).

### Global options

Available on every subcommand:

| Flag | Meaning |
|---|---|
| `--target <TRIPLE>` | Target triple for cross-compilation (e.g. `x86_64-unknown-linux-gnu`). Also selects `@platform` conditionals (darwin/linux/emscripten). `wasm64-unknown-emscripten` builds for the browser with the LLVM backend: the compiler emits LLVM bitcode and links with `emcc` (Memory64), and the output is named for what `emcc` should produce, e.g. `-o index.html`. |
| `-v`, `--verbose` | Verbose output (stdlib path, files read, output path). |
| `--std <PATH>` | Path to the standard library (overrides the default lookup below). |
| `--no-std` | Compile without the standard library. |

### Standard library lookup

Unless `--no-std` is given, the stdlib is located in this priority order:

1. `--std <PATH>` flag
2. `KESTREL_STD` environment variable
3. `<exe>/../lib/std` relative to the (symlink-resolved) `kestrel` binary —
   the layout of a jessup-installed toolchain
4. `lang/std/` in the repository (in-repo development builds)

If none exists, the build fails and prints every path it tried, with a hint
to set `KESTREL_STD` or pass `--std <path>`.

### `kestrel build`

```
kestrel build [OPTIONS] <FILES>...
```

Compiles one or more `.ks` files into an executable. An executable build
requires exactly one `@main` function (see diagnostics E615–E618 in
[error-codes.md](error-codes.md)). If any error is reported, no binary is
written and the exit code is nonzero.

| Flag | Meaning |
|---|---|
| `-o`, `--output <OUTPUT>` | Output executable path. Defaults to the basename of the first input file (`.exe` appended on Windows). |
| `-O`, `--opt-level <LEVEL>` | Optimization level: `0` = none (default), `1` = speed, `2` = speed + size. The level also picks the backend: `-O0` builds with Cranelift (fast compiles), `-O1`/`-O2` with LLVM 18 (optimized code). |
| `--overflow-checks <on\|off>` | Trap on integer overflow (`on`) or wrap (`off`). Defaults to `on` at `-O0` and `off` at `-O1`/`-O2`. |
| `-l`, `--link <LIBRARY>` | Link with a library (repeatable; use `:libname.a` for static). |
| `-L`, `--library-path <PATH>` | Add a library search path (repeatable). |
| `--link-arg <ARG>` | Pass one argument verbatim to the linker driver (repeatable), e.g. `--link-arg=-sUSE_SDL=2`. |
| `--framework <NAME>` | Link a macOS framework (repeatable). |

#### Environment variable overrides

Two environment variables override build settings. They exist so tools that
shell out to `kestrel build` (e.g. `flock`) can select behavior without
passing flags:

| Variable | Overrides | Values |
|---|---|---|
| `KESTREL_OPT` | `-O` / `--opt-level` | `0`, `1`, or `2` |
| `KESTREL_STD` | default stdlib lookup (but not `--std`) | path to a stdlib directory |

```sh
# Optimized (LLVM) build regardless of flags:
KESTREL_OPT=2 kestrel build main.ks -o app
```

### `kestrel check` — check without building

```
kestrel check <FILES>...
```

Reports errors and warnings on stderr without writing a binary, and exits
nonzero if there are any errors. It runs everything `kestrel build` does up to
monomorphization, including the ownership and escape checks (E494, E503). It
doesn't need an `@main`, so it works on a library. Only errors from
monomorphization, the backend or the linker are left for `kestrel build`.

### `kestrel fmt`

```
kestrel fmt [--check] <PATHS>...
```

Formats files in place. A directory stands for every `.ks` file below it
(hidden directories are skipped), and `-` formats stdin to stdout.

The formatter sets the indentation, the spaces between tokens and the blank
lines. It keeps your line breaks, and never changes anything but whitespace.
A file with a syntax error is reported and left as it is. The editor's
"Format Document" gives the same result.

| Flag | Meaning |
|---|---|
| `--check` | Change nothing; list the files that aren't formatted and exit nonzero if there are any. For CI. |

### `kestrel dump` — inspecting compiler stages

```
kestrel dump <KIND> [OPTIONS] [FILES]...
```

Prints a compiler-internal representation to **stdout**; diagnostics always
go to **stderr**, so `kestrel dump mir f.ks > out.txt` captures the dump
while errors still show in the terminal.

It's for working on the compiler: `kestrel --help` doesn't list it, and its
output can change at any time. To see a program's errors, use
[`kestrel check`](#kestrel-check--check-without-building).

The available dump kinds (these are the exact names — there are no separate
AST/HIR/type dumps in the current CLI):

| Kind | What it prints |
|---|---|
| `tokens` | Token stream from the lexer (per file; no stdlib, no inference). |
| `cst` | Concrete syntax tree from the parser (per file; no stdlib, no inference). |
| `mir` | The MIR (OSSA) module, at a selectable pipeline stage. |
| `cranelift` | Cranelift IR produced from the monomorphized MIR. |
| `llvm` | Optimized LLVM IR for the whole module (honours `-O`, default `-O2`). |

| Flag | Meaning |
|---|---|
| `-f`, `--function <SUBSTRING>` | Filter output to functions whose name contains this substring. |
| `-s`, `--stage <STAGE>` | For `mir` only: which pipeline stage to print. Defaults to `verify`. |
| `--list-stages` | List the MIR pipeline stages and exit. |
| `-O <LEVEL>` | For `llvm` only: optimization level of the printed IR (`0`–`2`, default `2`). |

#### MIR pipeline stages (`-s`/`--stage`)

In pipeline order: `raw`, `drop-fix`, `thunk`, `drop-shim`, `clone-shim`,
`layout`, `verify` (default), then the post-monomorphization stages `mono`,
`copy-prop`, `expand`. The meta-stage `all` prints every stage under
`=== <stage> ===` headers.

The default `verify` stage aborts on a verification error; every other stage
is best-effort — it prints whatever the stage produced and reports verify
problems as warnings on stderr.

```sh
kestrel dump mir main.ks                 # MIR after verify (default)
kestrel dump mir -s mono main.ks         # after monomorphization
kestrel dump mir -s all -f myFunc main.ks  # every stage, one function
kestrel dump cranelift main.ks           # backend IR
kestrel dump llvm main.ks               # optimized LLVM IR (-O0/-O1/-O2, default -O2)
```

---

## `flock` — package manager

Full documentation: [`lang/flock/README.md`](../lang/flock/README.md).

`flock` manages packages: a `flock.toml` manifest, dependency resolution with
lock files, source discovery under `src/`, and compiler invocation. A package
has at most one **library** (the importable sources under `src/`) and any
number of **binaries** (`src/main.ks`, `src/bin/*.ks`, and `[[bin]]`
overrides). Dependencies always use a package's library; `flock install` uses
its binaries.

Common commands (the [flock README](../lang/flock/README.md#commands) has the
full table with every flag):

| Command | Meaning |
|---|---|
| `flock new <name>` / `flock init` | Make a package (`--lib` for a library). |
| `flock build` / `flock run` | Build the package's binaries / build and run one (`--release`, `--bin <name>`). |
| `flock check` | Report errors and warnings without building (runs [`kestrel check`](#kestrel-check--check-without-building)). |
| `flock test [filter]` | Build and run each `tests/*.ks` that has an `@main`. |
| `flock add` / `flock remove` | Edit `[dependencies]` (`org/pkg`, `org/pkg@^1.2`, `org/images/jpeg`, a bare name looked up in the stores, or a directory). |
| `flock update` / `flock tree` / `flock outdated` | Move locked versions forward / show the dependency tree / show newer versions. |
| `flock search` / `flock info` / `flock browse` | Find packages in the stores; `browse` (or bare `flock` in a terminal) opens the package browser. |
| `flock install [pkg]` | Build optimized binaries and install them into `~/.flock/bin` (`--debug` to opt out). |
| `flock publish` | Publish to a store (`--dry-run`, `-y`, `--store`). |
| `flock store`, `flock cache`, `flock doc`, `flock completions` | Manage stores, the package cache, generated docs, and shell completions. |

`~/.flock` layout: installed binaries land in `~/.flock/bin` (add it to your
`PATH`), downloaded packages are cached in `~/.flock/packages`, stores are
configured in `~/.flock/config.toml`, and registry credentials live in
`~/.flock/credentials`. `flock.lock` records each dependency's exact version,
store and sha256 checksum.

## `jessup` — toolchain installer

Full documentation: [`lang/jessup/README.md`](../lang/jessup/README.md).

`jessup` installs and switches between Kestrel toolchain versions. A
toolchain includes `kestrel`, `flock`, `kestrel-lsp`, `kestrel-doc`, and the
standard library. Toolchains are downloaded from GitHub releases (and their
digests checked) into `~/.jessup/toolchains/`. The tools in `~/.jessup/bin/`
are links to jessup itself, which picks a toolchain per project and runs its
binary: `flock +nightly build`, the `KESTREL_TOOLCHAIN` variable, the nearest
`.kestrel-toolchain` file or `toolchain = "…"` in `flock.toml`, then the
default (see [per-project toolchains](../lang/jessup/README.md#per-project-toolchains)).
The `kestrel` binary finds its stdlib relative to the resolved toolchain — see
[stdlib lookup](#standard-library-lookup).

| Command | Meaning |
|---|---|
| `jessup install [channel]` | Install the newest `stable`, `preview` (the default), `beta` or `nightly`, or a version like `0.16.2`. |
| `jessup default [toolchain]` | Set the default toolchain. |
| `jessup list` / `jessup show` | Installed toolchains / the toolchain used in this directory and what selected it. |
| `jessup which [tool]` | The path of `kestrel` (or another tool) used in this directory. |
| `jessup update` | Update every installed channel. |
| `jessup remove [toolchain]` | Remove an installed toolchain. |
| `jessup run <toolchain> -- <cmd>…` | Run a command with that toolchain. |
| `jessup doctor` | Check `PATH`, links, toolchains, network, and the project's minimum `kestrel` version. |
| `jessup self update` | Update jessup itself. |

A package can also declare the minimum Kestrel version it needs; see the
[flock README](../lang/flock/README.md#minimum-kestrel-version).
