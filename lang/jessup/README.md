# Jessup

Toolchain manager for Kestrel. Installs toolchains from GitHub releases,
switches between them, and picks the right one per project.

A toolchain holds `kestrel`, `flock`, `kestrel-lsp`, `kestrel-doc` and the
standard library.

## Installation

Download the latest jessup binary from GitHub releases, or build from source:

```
cd lang/jessup && ./bootstrap.sh
```

Then install a toolchain, put jessup into `~/.jessup/bin`, and add that
directory to your `PATH`:

```
./jessup install
./jessup self update
export PATH="$HOME/.jessup/bin:$PATH"
jessup doctor
```

## Commands

Run `jessup` with no arguments in a terminal for a fullscreen list of the
installed toolchains: Enter makes one the default, `d` removes it, `u`
updates everything and `i` installs a channel.

| Command | What it does |
|---|---|
| `jessup install [channel]` | Install the newest `stable`, `preview` (the default), `beta` or `nightly`, or a version like `0.16.2` |
| `jessup default [toolchain]` | Set the default; asks which when none is named |
| `jessup list` | Installed toolchains, with channel, tag, install date and size; `*` marks the default |
| `jessup show` | The toolchain used in this directory, what selected it, and its compiler version |
| `jessup which [tool]` | The path of `kestrel` (or another tool) used in this directory |
| `jessup update [--keep]` | Update every installed channel; unchanged ones are skipped |
| `jessup remove [toolchain] [-y]` | Remove a toolchain; removing the default asks first |
| `jessup run <toolchain> -- <cmd>…` | Run a command with that toolchain |
| `jessup doctor` | Check `PATH`, links, toolchains, network, and that the toolchain used here meets the project's `kestrel` requirement |
| `jessup self update` | Install the latest jessup into `~/.jessup/bin` |
| `jessup completions <shell>` | Print a bash, zsh or fish completion script |

A toolchain can be named exactly (`nightly-2026-12-10`), by channel
(`nightly`, its newest install) or by version (`0.16.2`).

jessup exits 0 on success, 1 on failure and 2 on a usage error. `jessup
run` and the proxies exit with the program's own code.

## Per-project toolchains

The `kestrel`, `flock`, `kestrel-lsp` and `kestrel-doc` in `~/.jessup/bin`
are links to jessup itself. When it runs under one of those names, it picks
a toolchain and runs that toolchain's binary. The first of these wins:

1. `+name` as the first argument: `flock +nightly build`
2. the `KESTREL_TOOLCHAIN` environment variable
3. the nearest `.kestrel-toolchain` file (one line, the toolchain name) or
   `flock.toml` with `toolchain = "…"` under `[package]`, in the current
   directory or a parent
4. the default

The binary runs with `KESTREL_TOOLCHAIN` set, so the compiler that `flock`
starts comes from the same toolchain. When the selected toolchain isn't
installed, the proxy says which file asked for it and how to install it.

Until jessup itself is in `~/.jessup/bin` (`jessup self update` puts it
there), the links point straight at the default toolchain and pins are
ignored. `jessup doctor` reports which mode you are in.

## How installs work

Toolchains live in `~/.jessup/toolchains/<name>/` (`JESSUP_HOME` moves
`~/.jessup`). jessup downloads the release asset with swoop, checks its
sha256 against the digest GitHub publishes, and unpacks it in-process with
the `tar` and `deflate` packages, so it needs no `curl`, `tar` or `uname`.
The archive is unpacked beside the toolchains and moved into place only
once it is complete, so a failed download or unpack changes nothing.

`stable` and `preview` installs are named by version (`preview-0.16.2`);
`beta` and `nightly`, whose tags never change, by publication date
(`nightly-2026-12-10`). Each toolchain records its channel, tag, digest and
install time in `.jessup.toml`. `jessup update` compares digests, so an
unchanged channel isn't downloaded again; a changed one is installed and
made the default before the old one is removed.

`GITHUB_TOKEN` is sent to the GitHub API when set, which raises the rate
limit. `JESSUP_GITHUB_API` replaces the releases endpoint; the tests use it.

## Tests

`tests/cli.sh` runs jessup end to end against a local fake GitHub
(`tests/fake_github.py`) that serves toolchains made of shell scripts:
installs, digests, pins and proxies, `run`, `update`, `remove` and `doctor`.
