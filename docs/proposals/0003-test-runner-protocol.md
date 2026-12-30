# 0003: Test Runner Protocol

- **Status:** Sketch
- **Target release:** Not scheduled
- **Author:** jkpdino
- **Tracking issue / PR:** [#324](https://github.com/kestrellang/kestrel/pull/324)
- **Depends on:** [0001](0001-basic-tests.md)

## Summary

Make the way `kestrel test` talks to a test binary a documented, stable
interface, so other tools can run Kestrel tests directly: editors, CI
systems that shard tests across machines, and tools that retry flaky tests.

## Motivation

0001 already splits the work in two. The test binary lists and runs tests;
the runner handles processes, timeouts and output. Today that split is an
implementation detail. Writing it down lets anyone build a runner without
copying `kestrel test`'s internals, and lets the two sides change
independently.

## Sketch

- `<binary> --list [--json]` and `<binary> --run <id>` behave exactly as in
  0001, and are versioned with the JSON schema's `v`.
- The report channel (`KESTREL_TEST_REPORT`) is part of the interface: one
  JSON object per record, the same fields as `kestrel test --json`.
- `kestrel test --binary` builds the test binary and prints its path without
  running anything, so another runner can take over.
- A runner may run IDs in any order and on any machine. Tests must not
  depend on order, and the protocol says so.

## Open questions

- Should a runner be able to pass settings, such as a timeout, to the binary,
  or are those purely the runner's job?
- Do we publish a small reference runner in the standard distribution?
