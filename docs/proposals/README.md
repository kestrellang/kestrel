# Proposals

Numbered design proposals for language and tooling changes. Unlike
[plans](../plans/), each proposal carries a **Status** that is kept current, so
it is always clear whether a proposal describes the language as it ships.

| # | Proposal | Status |
| --- | --- | --- |
| 0001 | [Basic Tests](0001-basic-tests.md) | Draft (0.21) |
| 0002 | [Assert](0002-assert.md) | Draft (0.21) |

## Template

Copy this into `NNNN-short-name.md`, using the next free number. Numbers never
change, even when titles do.

```markdown
# NNNN: Feature name

- **Status:** Draft | In review | Accepted | Implemented (0.xx) | Rejected | Superseded by NNNN
- **Target release:**
- **Author:**
- **Tracking issue / PR:**

## Summary
One paragraph a user can read and know what changes.

## Motivation
The problem, with real code that is awkward or impossible today.

## Design
### For users
Examples first, like a guide page.
### Detailed rules
Semantics and interactions with generics, protocols and access modes.
### Errors
Each new diagnostic with its full message.

## Implementation notes
Pipeline impact (lexer to codegen) and incremental-compilation impact. Optional.

## Compatibility
What breaks, what migrates, what is reserved for later.

## Alternatives considered
Each option and why it lost.

## Prior art
How other languages do it, and what we take or avoid.

## Open questions
Unresolved points, each with a recommended answer.

## Future directions
What this leaves room for, without committing to it.
```
