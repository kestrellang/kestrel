# 0006: Panic Backtraces

- **Status:** Draft
- **Target release:** 0.21 (beta), 0.22 (stable)
- **Author:** jkpdino
- **Tracking issue / PR:** [#325](https://github.com/kestrellang/kestrel/pull/325)
- **Uses:** [0005: Debug Info](0005-debug-info.md)
- **Related:** [0001: Basic Tests](0001-basic-tests.md), [0002: Assert](0002-assert.md)

## Summary

When a Kestrel program panics, it prints a backtrace after the panic message,
so you can see which line led to the failure. Panics still abort: nothing
unwinds, and every frame is still in place for a debugger or a core dump.

## Motivation

Today a panic tells you what went wrong but not where:

```kestrel
func total(lines: [Line]) -> Int64 {
    let first = lines.first.unwrap();
    first.price * first.quantity
}
```

```text
fatal error: called unwrap() on None
Illegal instruction
```

The message names `unwrap()`, but a program calls it in hundreds of places.
Finding the one that failed means rerunning under a debugger, if the failure
reproduces at all. A crash on a user's machine or in CI usually doesn't.

## Design

### For users

A panic prints a backtrace after its message:

```text
fatal error: called unwrap() on None
backtrace:
  0: Cart.total(lines:)       at Sources/Cart.ks:2:31
  1: Checkout.submit(cart:)   at Sources/Checkout.ks:18:17
  2: main()                   at Sources/main.ks:9:5
Illegal instruction
```

Frames inside the panic machinery itself (`fatalError`, `unwrap`'s own body
and the runtime) are left out, so frame 0 is the line that called `unwrap()`.

`KESTREL_BACKTRACE=0` turns the backtrace off, for output that is compared
byte for byte.

### Detailed rules

#### What a panic prints

On a panic, in order:

1. The message is written to stderr, exactly as today.
2. If `KESTREL_BACKTRACE` isn't `0`, the stack is walked from the panic site
   and each frame is printed.
3. The process stops with the same trap as today.

What each frame shows depends on what the binary carries:

| Binary has | Frame shows |
| --- | --- |
| Line tables ([0005](0005-debug-info.md), the default in every build) | Function name, file, line and column |
| Symbols only (`-g none`) | Function name and offset, such as `Cart.total(lines:)+0x2c` |
| Stripped symbols | Address only |

The stack is walked with frame pointers, which [0005](0005-debug-info.md)
keeps in every build. That means backtraces with function names work even
before line tables land in both backends.

#### Which frames are shown

- Frames above the panicking call are hidden: the runtime's panic handler,
  `fatalError`, and the body of a stdlib function that panics on bad input,
  such as `unwrap()` or an array subscript.
- Stdlib frames below the user's code are shown, so the path from, say,
  `Array.sort` into a user comparator that panicked stays visible.
- Frames below the entry point (`main()` and the C startup code) are hidden.

#### Safety of the panic path

Printing a backtrace allocates nothing, so a panic caused by running out of
memory can still print one. A second panic while printing stops the process
at once without a backtrace. Symbols and line tables are read from the
binary's own image, or from the `.dSYM` bundle on macOS. When they can't be
read, the frame falls back to an address.

#### Assert and tests

A failed `assert` ([0002](0002-assert.md)) prints the same backtrace after
its report. In a test ([0001](0001-basic-tests.md)), the backtrace goes to
the test's report channel with the rest of the failure, as a `backtrace`
field holding a list of frames with `function`, `file`, `line` and `col`.

### Errors

None. A backtrace that can't be produced falls back to addresses, or to the
message alone, without an error.

## Implementation notes

- **Runtime.** The panic path gets a frame-pointer walker and a symbolizer
  that reads the binary's own symbol table and line tables. Both live in the
  runtime, not the stdlib, and allocate nothing.
- **Frame hiding.** Stdlib functions that panic on bad input are marked with
  an attribute, so the walker can skip their frames without matching
  function names.
- **No codegen change** beyond what [0005](0005-debug-info.md) already adds.

## Compatibility

Panic output gains lines after the message. Tests that compare stderr
exactly set `KESTREL_BACKTRACE=0`. Nothing else changes.

## Alternatives considered

- **Unwinding on panic.** Unwinding would run `deinit`s on the way out and let
  a caller catch a panic, but a backtrace doesn't need it: the stack is read
  before anything is torn down. Unwinding would add a cleanup path to every
  call, require every stdlib collection to stay safe to observe when
  half-updated, and make linear types much harder. It also destroys the frames
  a debugger wants to see. Kestrel keeps abort.
- **Off by default.** Rust prints a backtrace only when `RUST_BACKTRACE` is
  set. A panic already ends the program, so a few more lines on stderr cost
  nothing, and the one time you need the trace is usually the time you didn't
  set the variable.
- **Addresses only, symbolized later.** The panic prints raw addresses and a
  separate command turns them into lines. That keeps the runtime smaller but
  makes every crash report a two-step job, and the exact binary has to be
  kept to read it. It remains what a stripped binary prints.

## Prior art

- **Rust** prints a backtrace on panic when `RUST_BACKTRACE=1` is set, and
  does so even with `panic = "abort"`, which shows that a backtrace doesn't
  need unwinding. We take the environment variable but turn it on by default.
- **Go** always prints a stack trace for every goroutine when a program
  panics. We take the "on by default" choice.
- **Swift** prints a symbolized backtrace when a program crashes, controlled
  by `SWIFT_BACKTRACE`. Like Kestrel, Swift traps instead of unwinding.
- **Zig** prints a stack trace on panic in debug builds.

## Open questions

1. **Backtrace on by default?** Recommended: yes, with `KESTREL_BACKTRACE=0`
   to turn it off.
2. **Keep the trap, or switch to `abort()`?** Recommended: keep the trap for
   now. `abort()` would give SIGABRT, which some crash reporters handle
   better, but changing the signal is separate from this proposal.
3. **A full mode?** Rust's `RUST_BACKTRACE=full` also shows the hidden frames.
   Recommended: add `KESTREL_BACKTRACE=full` for debugging the runtime itself.

## Future directions

- **Backtraces for every thread** once Kestrel has threads, as Go prints for
  every goroutine.
- **A crash-report file** written next to the backtrace, for tools that
  collect crashes from users.
