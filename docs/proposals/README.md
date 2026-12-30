# Proposals

Numbered design proposals for language and tooling changes. Unlike
[plans](../plans/), each proposal carries a **Status** that is kept current, so
it is always clear whether a proposal describes the language as it ships.

| # | Proposal | Status |
| --- | --- | --- |
| 0001 | [Basic Tests](0001-basic-tests.md) | Draft (0.21) |
| 0002 | [Assert](0002-assert.md) | Draft (0.21) |
| 0003 | [Test Runner Protocol](0003-test-runner-protocol.md) | Sketch |
| 0004 | [Test Traits and Cases](0004-test-traits-and-cases.md) | Sketch |
| 0005 | [Fixtures and Non-fatal Checks](0005-fixtures-and-checks.md) | Sketch |
| 0006 | [Value Generators](0006-value-generators.md) | Sketch |
| 0007 | [Property Tests and Fuzzing](0007-property-tests-and-fuzzing.md) | Sketch |
| 0008 | [Snapshot Tests and Doctests](0008-snapshot-tests-and-doctests.md) | Sketch |
| 0009 | [Test Caching](0009-test-caching.md) | Sketch |
| 0010 | [Expected Traps](0010-expected-traps.md) | Sketch |
| 0011 | [Compile-fail Tests](0011-compile-fail-tests.md) | Sketch |
| 0012 | [Benchmarks](0012-benchmarks.md) | Sketch |
| 0013 | [Code Coverage](0013-code-coverage.md) | Sketch |

A **Sketch** is a short proposal that records an idea and its shape before it
is scheduled: Summary, Motivation, Sketch and Open questions, with **Target
release** set to "Not scheduled". It becomes a full proposal, using the
template below, once it is planned for a release.

## Template

Copy this into `NNNN-short-name.md`, using the next free number. Numbers never
change, even when titles do.

```markdown
# NNNN: Feature name

- **Status:** Sketch | Draft | In review | Accepted | Implemented (0.xx) | Rejected | Superseded by NNNN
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
