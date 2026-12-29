# kestrel-fmt Architecture

Formats Kestrel source: indentation, the spaces between tokens, and blank
lines. `kestrel fmt` and the language server share it.

## Pipeline Position

```
source ─ lexer ─ parser ─ CST ─ kestrel-fmt ─ edits
```

It works from one file's syntax alone. It never needs the std, name resolution
or types, so it formats a file whose program doesn't compile.

## API

| Item | Description |
|------|-------------|
| `format(source)` | The formatted text |
| `edits(source)` | The same as whitespace edits, for editors |
| `FormatError::Syntax` | The file doesn't lex or parse; it is left alone |
| `FormatError::Changed` | Formatting would have changed a token: a bug here, refused rather than written |

## Key Design Decisions

- **Line breaks belong to the author.** The formatter never joins or splits
  lines; it only limits runs of blank lines. A line's layout follows from the
  syntax tree.
- **Only whitespace changes.** The result is compared with the source token by
  token before it is returned.
- **Continuations keep their alignment.** A line that starts an item is
  indented one level from the line that opened its bracket. A line that
  continues one moves with it. See the top of `indent.rs`.
- **Same answer twice.** `src/tests.rs` formats the whole std and checks that a
  second run changes nothing.

## Module Map

| File | Responsibility |
|------|---------------|
| `lib.rs` | `format`, `edits`, blank lines, the token check |
| `indent.rs` | How far each line is indented |
| `spacing.rs` | Whether two words on a line have a space between them |
| `examples/fmt_diff.rs` | Shows what formatting would change in a set of files |

New syntax usually needs nothing. Check `spacing.rs` if it adds an operator or
a bracket that hugs its neighbours, and `indent.rs` if it adds a bracketed
list.

## Dependencies

| Crate | Usage |
|-------|-------|
| `kestrel-lexer`, `kestrel-parser`, `kestrel-syntax-tree`, `rowan` | Tokens and the CST |
| `kestrel-span` | File ids |
