# kestrel-lsp Architecture

The Kestrel language server. A `kestrel-lsp` binary that speaks LSP over stdio
(the VS Code extension spawns it) and answers editor requests from a
persistent, incrementally updated compiler.

## Pipeline Position

```
editor ⇄ JSON-RPC (stdio) ⇄ Backend (tower-lsp-server, async)
                               │  requests + a snapshot of the sources
                               ▼
                      compiler worker thread ── owns one Compiler (front end only)
                               │
                 Name Res → HIR Lower → Type Infer → Analyze
```

It uses the front end and the analyzers. It never lowers to MIR, and the
binary links no code generator.

## Core Types

| Type | Module | Description |
|------|--------|-------------|
| `Backend` | `lib.rs` | `impl LanguageServer`; routes each request to `handlers/` and schedules checks |
| `ServerState` | `server.rs` | What handlers share: sources, open documents, settings, client features |
| `Sources` | `sources.rs` | The text and `LineIndex` of every file, as a snapshot that is cheap to clone |
| `CompilerHandle` | `compiler_worker.rs` | The thread that owns the `Compiler`, and its queue |
| `DocumentCx` | `request.rs` | What a document request starts with: world, file, snapshot |
| `Settings`, `Loaded` | `workspace.rs` | Client settings; the files read from disk |
| `LineIndex` | `position.rs` | Byte offsets ↔ LSP UTF-16 line/column |

## Key Design Decisions

- **One thread owns the compiler.** The hECS `World` holds `RefCell`s, so it is
  `!Send` and can't sit behind a tokio mutex or cross `spawn_blocking`. A
  dedicated worker thread owns the `Compiler` end to end, which also
  serializes access.
- **Requests go before checks.** The worker answers requests in order and drops
  one the client cancelled. The check that computes diagnostics yields to them
  between bodies, and a newer edit replaces it. What it had finished is in the
  query cache, so starting over is cheap.
- **One snapshot per request.** A request answers from the `Sources` it
  started with, so the compiler and the positions always agree on the text.
- **Incremental, not rebuilt.** The std loads once. When a file changes, only
  that file is despawned and rebuilt; the others keep their entities and
  cached query results. `KESTREL_DEBUG=lsp-verify` builds a fresh compiler
  from the same sources and logs when the two disagree.
- **Open files are checked first.** `CompilerDriver::check_files` covers the
  open files, and their diagnostics are published before the rest of the
  workspace is checked. The std and packages aren't checked unless they are
  open or in the workspace. `examples/edit_latency.rs` measures both steps.
- **Positions go through the source map.** Every "what is at this position?"
  question is answered by `kestrel-ide`, from `BodySourceMap` or the CST
  pointers on entities, never by matching spans. See `../AGENTS.md`.
- **Only the user's names are renamed.** `is_workspace_file` decides, for
  rename as for diagnostics.
- **Whole-program checks don't fire.** E618 (missing `@main`) isn't reported in
  the editor.
- **Protocol-free logic lives elsewhere.** Naming, fixes, imports and
  implementations are in `kestrel-ide`, formatting in `kestrel-fmt`; handlers
  translate to and from LSP.

## Hover

`handlers/hover.rs`, by what is under the cursor:

| Cursor on | Shows |
|---|---|
| A name of a declaration, wherever it is written | Attributes and signature as written (up to the body), deprecation, doc comment, links to the types involved |
| A local | `let name: Type` or `var name: Type`, and a link to the type |
| An attribute | What it does, from the compiler's attribute registry |
| Any other expression | Its inferred type |
| Whitespace and comments | Nothing |

The highlighted range is the name or expression under the cursor, never the
whole declaration.

Doc comments are `///`, `//!` and `/** … */` (`////` and `/*** … */` are not).
The parser puts trivia before the next significant token, so a doc comment can
sit inside the `Visibility` or `AttributeList` node, or beside them. The
collector therefore walks the declaration's tokens in order and stops at the
first one that isn't part of its preamble.

## Completion

`handlers/completion/place.rs` decides from the syntax tree what may be
written at the cursor (a `Place`). `mod.rs` lists what fits there: members, names in
scope, enum cases after a bare `.`, argument labels, attributes and their
arguments, modules in an import, and names an import would bring in, which add
the import when chosen. `keywords.rs` has the keywords valid in each place.

## Module Map

| File | Responsibility |
|------|---------------|
| `main.rs` | Stdio entry point |
| `lib.rs` | `Backend`, capabilities, request routing, when to re-check |
| `compiler_worker.rs` | The compiler thread, its scheduling, invalidation, `lsp-verify` |
| `sources.rs`, `documents.rs`, `server.rs` | Source snapshots, open documents, shared state |
| `request.rs` | The common start of a document request |
| `workspace.rs`, `project.rs` | Settings and loading; `flock.toml` discovery and source sets |
| `references.rs` | Every site that names an entity or local (used by references, rename, highlight, call hierarchy) |
| `ty_format.rs` | The types a rendered type names, for links |
| `syntax.rs` | CST navigation helpers |
| `convert.rs`, `position.rs` | Compiler diagnostics and byte offsets → LSP |
| `handlers/` | One file per LSP feature |

What is still missing is in `roadmap.md`.

## Tests

Unit tests sit beside each handler and mostly run without the std.
`tests/integration.rs` drives the real binary over stdio; its `Package` helper
opens a package with the real std.

## Dependencies

| Crate | Usage |
|-------|-------|
| `kestrel-compiler`, `kestrel-compiler-driver` | The compiler (without codegen) and analysis runs |
| `kestrel-ide`, `kestrel-fmt` | Names, fixes, imports; formatting |
| `kestrel-ast-builder`, `kestrel-name-res`, `kestrel-hir`, `kestrel-hir-lower`, `kestrel-type-infer`, `kestrel-analyze` | Entities, resolution, types, diagnostics |
| `kestrel-syntax-tree`, `kestrel-lexer`, `rowan` | CST navigation, token classes |
| `kestrel-span`, `kestrel-hecs`, `kestrel-reporting`, `kestrel-debug` | Spans, world, diagnostics, `ktrace!` |
| `tower-lsp-server`, `tokio`, `serde`, `serde_json` | LSP protocol and async runtime |
| `toml`, `walkdir` | Project discovery |
