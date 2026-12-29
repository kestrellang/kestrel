# kestrel-lsp Roadmap

What is known to be missing. What exists is in `architecture.md`.

- **Parameter recovery.** `func foo(x` without its `:` takes the next
  declaration with it, so features go quiet below it while a signature is
  being typed. The parser should end the parameter list at a declaration
  keyword.
- **Generic signatures in signature help** show the declared parameter types,
  not the ones inferred at this call.
- **Formatter line breaking.** `kestrel-fmt` keeps the author's line breaks and
  does not wrap long lines.
- **Workspace pull diagnostics.** Pulled diagnostics cover open documents; the
  rest of the workspace is pushed.
