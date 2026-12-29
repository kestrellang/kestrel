# kestrel-ide Architecture

What a position in a program means, and how to fix what is wrong there. The
language server and the command line ask the same questions, so the answers
live here, free of any editor protocol.

## Pipeline Position

```
kestrel-lsp   kestrel-compiler-driver (prints `fix:` lines)
        \       /
       kestrel-ide
            |
   name-res, hir-lower, type-infer queries over the World
```

It only reads: every function takes a `World` whose files are built, and asks
the queries the compiler itself uses.

## Core Types

| Type | Module | Description |
|------|--------|-------------|
| `FileNames` | `names.rs` | What each identifier of one file names. `role(token)` gives a `Role`; `target_at(offset)` the `Target` under a cursor |
| `Target` | `semantic.rs` | An entity, or a local of a body |
| `Problem`, `Fix`, `Edit` | `fixes.rs` | A reported problem (code and place), and the edits that would resolve it |
| `Importable` | `imports.rs` | A declaration that an import would bring into scope |

## Key Design Decisions

- **One answer to "what does this name?"** Hover, definition, references,
  rename, highlights, the hierarchies and semantic colouring all go through
  `FileNames`. It decides from the token's place in the syntax tree and the
  query that resolves that place, never from spans or spelling. A name it
  can't resolve is `Role::Unresolved`, and callers show nothing rather than
  guess. `examples/name_audit.rs` lists every identifier of the std it cannot
  place; run it after adding syntax that holds a name.
- **Fixes are computed on request, from the program.** A fix looks up what it
  needs from the problem's code and position. The diagnostic's wording isn't
  read, and analyzers don't know how an edit is spelled. `tests/fixes.rs`
  gets its problems from the real checks, so a label that moves fails there.

## Module Map

| File | Responsibility |
|------|---------------|
| `names.rs` | `FileNames`, `Role`, modules by file and by name |
| `semantic.rs` | Cursor position to entity, expression, pattern or local, through `BodySourceMap` and `CstNode` |
| `calls.rs` | What a call calls |
| `fixes.rs` | Fixes by diagnostic code; add one as an arm of `fixes` with a case in `tests/fixes.rs` |
| `imports.rs` | Which modules offer a name, and the edit that imports it |
| `implementations.rs` | The types that conform to a protocol; the members that satisfy a requirement |

## Dependencies

| Crate | Usage |
|-------|-------|
| `kestrel-compiler` | `Compiler`, file entities (no codegen) |
| `kestrel-name-res`, `kestrel-hir`, `kestrel-hir-lower`, `kestrel-type-infer`, `kestrel-semantics` | Resolution, source maps, types, conformances |
| `kestrel-pattern-matching` | The cases a `match` misses |
| `kestrel-ast-builder`, `kestrel-syntax-tree`, `kestrel-lexer`, `rowan` | Declarations and syntax |
