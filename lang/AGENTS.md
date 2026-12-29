# lang/ — Kestrel packages and the standard library

Guidance for the Kestrel sources, READMEs and `///` doc comments under `lang/`.

## Code examples in docs

- **Parenthesize a `try` before chaining on its result.** `try` covers the
  whole postfix chain after it and unwraps only the chain's final value, so
  `try File.open(p).buffered()` calls `buffered()` on a `Result` and fails
  (E102). Write `(try File.open(p)).buffered()`. The same goes for indexing
  (`(try ImageInfo.probe(...))(0)`) and any call after a failable step. See
  [error handling](../docs/language/error-handling.md).
- **Show the imports a snippet needs**, with real module paths
  (`import clutch.command.(Command)`, not `import clutch.(Command)`). Std
  types are auto-imported and need none: `Duration` is `std.time`'s.
- **Compile README snippets against nightly before committing.** Put the
  block in a scratch package that depends on the package by path and run
  `flock check`; only placeholder names (`data`, `User`) should fail.
