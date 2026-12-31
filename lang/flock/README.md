# Flock

Package manager for Kestrel. Manages dependencies, builds packages, and publishes to the package registry.

## Installation

Flock is included with the Kestrel toolchain. Install via jessup:

```
jessup install stable
```

Or build from source using the bootstrap script:

```
cd lang/flock && ./bootstrap.sh
```

## Commands

Run `flock` with no arguments inside a package, in a terminal, to open the
package browser (below). Every command takes `--help`.

| Command | What it does |
|---|---|
| `flock new <name>` / `flock init` | Make a package; asks for the details unless `-y` (`--lib` for a library) |
| `flock build` | Build the package's binaries (`--release`, `--bin <name>`, `--workspace`) |
| `flock run [-- args]` | Build and run a binary; its exit code becomes flock's |
| `flock check` | Report errors and warnings without building |
| `flock test [filter]` | Build and run each `tests/*.ks` with an `@main`; `[dev-dependencies]` are available |
| `flock add <pkg>…` | Add dependencies: `org/pkg`, `org/pkg@^1.2`, `org/images/jpeg`, a bare `pkg` (looked up in the stores), or a directory. `--dev`, `--store <name>` |
| `flock remove <pkg>…` | Remove dependencies |
| `flock update [pkg…]` | Move locked versions to the newest the requirements allow |
| `flock tree` / `flock outdated` | Show the dependency tree / dependencies with newer versions |
| `flock search <query>` / `flock info <pkg>` | Search the stores / show a package's versions and details |
| `flock browse` | The package browser |
| `flock store list\|add\|remove` | Manage package stores |
| `flock publish` | Publish to a store; shows what is packed and asks first (`--dry-run`, `-y`, `--store`) |
| `flock install [pkg]` | Build binaries and install them into `~/.flock/bin` |
| `flock doc [--open]` | Generate documentation with kestrel-doc into `target/flock/doc` |
| `flock cache [clean]` | Show or empty the package cache in `~/.flock/packages` |
| `flock completions <shell>` | Print a bash, zsh or fish completion script |

flock exits 0 on success, 1 on failure and 2 on a usage error. Progress
goes to standard error as `   Compiling …` lines, so standard output holds
only a program's own output.

## Package browser

`flock` (or `flock browse`) opens a fullscreen browser with three tabs:

- **Search**: type to search every store. Enter adds the highlighted package
  (or every package marked with Ctrl+S); Ctrl+V picks a version first.
- **Dependencies**: what flock.toml asks for; `d` removes one.
- **Stores**: the configured stores; `x` removes one.

Edits go into flock.toml as they are made, keeping its comments and layout,
and flock.lock is brought up to date when the browser closes.

## Stores

A store is somewhere packages come from: the registry, another registry, or
a directory (for a team share or offline use). `default` is the registry in
`[registry] url` of `~/.flock/config.toml` (https://registry.kestrel-lang.com
when unset). Others are added with:

```
flock store add work https://packages.example.com --token-env WORK_TOKEN
flock store add local ~/kestrel-packages
```

Stores are searched in order. A dependency can name one:
`swoop = { version = "^1.2", store = "work" }`.

## Lock file and checksums

flock.lock records the exact version, store and sha256 checksum of every
registry package. A build uses the locked versions while they still satisfy
flock.toml, and only writes the file when something changed. A downloaded
archive whose checksum doesn't match the lock is refused. Packages are
cached under `~/.flock/packages/<org>/<pkg>/<version>`; `--offline` uses
only the cache.

## Workspaces

A flock.toml with `[workspace] members = ["a", "b"]` (with or without its
own `[package]`) shares one flock.lock and `target/` between its members.
`--workspace` builds, checks or tests every member; otherwise the member
containing the current directory is used.

## Targets: libraries and binaries

Like Cargo, a package has at most one **library** and any number of **binaries**:

- **Binaries** — `src/main.ks` (named after the package), `src/bin/*.ks` (one
  each, named after the file), and `[[bin]] { name, path }` overrides/additions.
- **Library** — everything else under `src/` (the package's importable surface).
  A package that defines *only* binaries has no library.

The two kinds are used in opposite directions, and flock enforces it both ways:

- **Dependencies use the library.** When you depend on a package, flock compiles
  its library sources and never its binaries — so a dependency's `@main` can't
  collide with yours. Depending on a **bin-only** package is an error (it has no
  library to link), just like Cargo's *"no library targets found"*.
- **`flock install` uses the binaries.** Installing a **lib-only** package is an
  error (nothing to install), mirroring Cargo's *"there is nothing to install…
  only libraries"*.

`build`/`run` pick the `src/main.ks` (package-named) binary by default; pass
`--bin <name>` when a package has several. Each binary compiles the whole `src/`
together (the library sources + that one entry).

## Installing tools

```
flock install                       # install the current package's binaries
flock install <org>/<pkg>           # install the latest from the registry
flock install <org>/<pkg>@<version> # install a pinned version
flock install --bin <name>          # install only that target
flock install --force               # overwrite an existing installed binary
flock install --debug               # build unoptimized (default is optimized)
```

Binaries are copied into `~/.flock/bin`. Add it to your `PATH`:

```
export PATH="$HOME/.flock/bin:$PATH"
```

## Manifest (flock.toml)

```toml
[package]
name = "my-package"
version = "0.1.0"
description = "A Kestrel package"
author = "you"
license = "MIT"
toolchain = "nightly"     # optional: jessup runs this toolchain here
kestrel = ">=0.17"        # optional: the compilers this package builds with
renamed-from = "old-name" # optional: what this package was called before

[dependencies]
"kestrel/quill" = "^0.1"
local-helper = { path = "../helper" }

[dev-dependencies]        # only for `flock test`
"kestrel/assert" = "^1"
```

A registry dependency's version is a requirement, parsed by the
[semver](../semver) package. A bare `"1.2.3"` pins that exact version;
`"^1.2"` (same major), `"~1.2.3"` (same minor), `">=1.2, <2"` and `"*"`
work as in Cargo and npm. Pre-releases are only picked when the requirement
names that release with a pre-release, such as `">=2.0.0-rc.1"`.

## Native code: `[build]`

`[build]` says how to compile a package's C and what to link. Every key is
declarative: flock never runs a command a manifest names.

```toml
[build]
c-sources = ["helpers.c"]          # compiled with cc and linked in
c-flags = ["-O2"]                  # passed to cc
pkg-config = ["sdl2"]              # adds pkg-config's -I/-D and -L/-l/-framework flags
link = ["sqlite3"]                 # -l flags; ":path" links that file
link-paths = ["${OPENSSL_DIR:-/usr/local}/lib"]
frameworks = ["Metal"]             # macOS --framework flags

[build.macos]                      # added on macOS ([build.linux] on Linux)
link-paths = ["/opt/homebrew/opt/openssl@3/lib"]
```

`link` and `link-paths` entries can read environment variables as `${NAME}`
or `${NAME:-default}`. An unset variable with no default is an error.
flock runs `pkg-config` itself, giving it each name as its own argument, and
keeps only the flags listed above from its output. `link-cmd` and
`c-flags-cmd`, which ran shell commands, are no longer supported.

### Grants

A registry dependency's `[build]` does nothing unless the root package grants
it:

| Capability | `[build]` keys | What it allows |
| --- | --- | --- |
| `build-c` | `c-sources`, `c-flags` | compiling C with `cc` and linking it in |
| `link` | `pkg-config`, `link`, `link-paths`, `frameworks` | linking system libraries |

```toml
[grants]
"kestrel/sdl" = ["build-c", "link"]
"kestrel/talon-sqlite" = ["link"]
```

A missing grant fails the build before any step runs, and the error lists
every package that needs one with a `[grants]` block to paste. Grants work for
transitive dependencies too: name the package by its `org/pkg` key.

Only the manifest of the package being built is read for grants, so a
dependency can't grant itself or its own dependencies. The root package and
path dependencies aren't checked, because they're source you already have on
disk. An unknown capability name in `[grants]` is an error.

## Minimum Kestrel version

`kestrel = ">=0.17"` under `[package]` says which compilers a package builds
with, like Cargo's `rust-version`. flock reads the compiler's version from
`kestrel --version` (a pre-release such as a nightly counts as its release
number) and:

- fails before building when this package or any dependency needs a
  different compiler, naming the package and the requirement;
- passes over dependency versions that need a newer compiler, when the store
  reports their requirement, and picks the newest one that fits.

The requirement is published with the package; `flock info` shows it.

## Publishing

```
FLOCK_ORG=myorg flock publish
```

Requires an auth token saved to `~/.flock/credentials` or set via
`FLOCK_TOKEN` (or the variable a store's `--token-env` names).

What is published follows `.gitignore` and `.flockignore`; `target/`,
object files and built binaries are always left out. `flock publish
--dry-run` lists the files without uploading.

A path dependency only resolves next to its sibling's source, so the packed
flock.toml names it as a registry dependency instead: `http = { path =
"../http" }` goes out as `"kestrel/http" = "^0.3.0"`, using the version in
the sibling's own flock.toml and its `[package] org` (else the org this
package publishes under). The flock.toml on disk is left alone. Publishing
fails until the sibling is in the store at that version, so publish packages
in dependency order. Path dev-dependencies are dropped from the archive.

Package archives are `.tar.gz`. flock packs and unpacks them itself, using
the `tar` and `deflate` packages, so no `tar` binary is needed, and talks to
stores with `swoop`, so no `curl` either. Unpacking refuses entries that
would land outside the package's cache directory.

### Package names

A name is lowercase letters, digits, `-` and `_`. A package that belongs with
another can put that one's name first, with a slash: `name = "images/jpeg"`
is published as `kestrel/images/jpeg`. The part after the slash starts with a
letter. The org is always the first part, and the slash grants nothing: anyone
in the org can publish either package, and `images/jpeg` doesn't depend on
`images` unless it says so. A binary from `src/main.ks` is named after the
last part.

To rename a package, publish it under the new name with `renamed-from` set to
the old one. The registry then leaves the old name out of searches and points
it to the new one, and its versions still install. A build can't have both
names, so when other packages depend on it, give those a new minor or major
version too.

## Tests

- `tests/cli.sh` runs every command end to end against a local fake
  registry (`tests/fake_registry.py`) and a directory store.
- `tests/publish_install.sh` publishes a package and builds a project
  against it, with no `tar` or `gzip` on `PATH`.

## Download analytics

When Flock downloads an archive from the official Kestrel registry it sends
the Flock and compiler versions (major, minor, patch), the OS and architecture
Flock was built for, whether the dependency is direct or transitive, and
whether common CI environment variables indicate a CI run. The registry
records country from Cloudflare, the package version and the UTC time.

Flock generates a random seed at `~/.flock/analytics-seed` with owner-only
permissions. Flock sends a hash of that seed, and the registry stores a
second hash. This lets the registry link downloads made with the same Flock
home across projects and over time. It does not use account or hardware IDs.
A shared or copied home can count as one installation. A new CI runner may
count as a new installation. The download table stores no IP address,
username, project name or local path.

Set `FLOCK_ANALYTICS=0` or `DO_NOT_TRACK=1` before running Flock to disable
these extra fields, including country. Only the existing package version and
timestamp are then recorded. Delete the seed file to reset the identifier
for future downloads. Cached builds do not contact the registry for an
archive. Flock sends no analytics header to custom stores or redirect targets.
