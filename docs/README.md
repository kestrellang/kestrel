# Kestrel Documentation

## Living Documentation

Kept current with the compiler. Start here.

### For Language Users

- **[Language Guide](language/)** — syntax, features, and how to write Kestrel code
  - Recent feature pages: [References (`&T`)](language/references.md), [Error Handling](language/error-handling.md), [Entry Points (`@main`)](language/entry-points.md), [Opaque Types (`some P`)](language/opaque-types.md), [String Interpolation](language/string-interpolation.md)
- **[Stability index (0.20)](stability.md)** — a 1–10 stability score for each Preview 2 feature
- **[Memory Model](memory-model/)** — value semantics, copy/move, access modes, drops, ABI
- **[Standard Library Reference](stdlib/)** — generated API docs for the stdlib
- **[Tooling](tooling.md)** — the `kestrel` CLI, backends, and optimization levels
- **[Error Codes](error-codes.md)** — diagnostic code reference
- **[Packages](packages.md)** — every package in `lang/`, by area
- **[Flock](../lang/flock/README.md)** — package manager (build, run, install, publish)
- **[Jessup](../lang/jessup/README.md)** — toolchain version manager

### For Compiler Developers

- **[Contributing](contributing/)** — architecture, workflows, patterns, quick reference
- **[Naming Conventions](NAMING_CONVENTIONS.md)** — naming rules across the codebase

## Historical & Design Material

Point-in-time documents: design explorations, implementation plans, audits and
notes that informed the compiler as it was built. They are **not**
current-behavior references and may contradict what the compiler does today.

- **[Proposals](proposals/)** — numbered design proposals with a kept-current status (start with [0001: Basic tests](proposals/0001-basic-tests.md))
- **[Design](design/)** — design documents the code cites (bidirectional typing, API sketches)
- **[Plans](plans/)** — per-feature implementation plans (see the [index](plans/index.md) for shipped/unshipped status)
- **[Fragility audit](fragility/audit.md)** — the fragility findings tracker, with per-finding folders under [fragility/](fragility/)
- **[Refactor](refactor/)** — MIR rewrite report
- **[References Prototype](references-prototype/)** — pre-implementation exploration of `&T` (the shipped design lives in [language/references.md](language/references.md))
- **[Archive](archive/)** — blog drafts, future-idea notes, bug-hunt and fuzzing reports
