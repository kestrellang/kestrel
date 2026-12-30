# 0005: Debug Info and Panic Backtraces

- **Status:** Draft
- **Target release:** 0.21 (beta), 0.22 (stable)
- **Author:** jkpdino
- **Tracking issue / PR:** [#325](https://github.com/kestrellang/kestrel/pull/325)
- **Related:** [0002: Assert](0002-assert.md)

## Summary

Kestrel programs get DWARF debug info, so a debugger can step through
Kestrel source, show function names and line numbers, and print local
variables. When a program panics, it prints a backtrace with those names and
lines before it stops. Panics still abort: nothing unwinds, and every frame
is still in place for a debugger or a core dump.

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
Running the same binary under LLDB doesn't help much: `bt` shows raw
addresses, because the compiler emits no line tables, no function names in
debug form and no variable locations. You can't set a breakpoint on a line,
step through a function or print a local. The usual workaround is to add
`print` calls and rebuild, which is slow and changes the program being
debugged.

## Design

### For users

Debug builds carry debug info by default. `flock build` and
`kestrel build -O0` both produce it, so this works with no flags:

```sh
flock build
lldb ./target/flock/debug/shop
(lldb) breakpoint set --file Cart.ks --line 2
(lldb) run
(lldb) frame variable lines
```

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

The amount of debug info is set with `-g`:

```sh
kestrel build main.ks -g full     # lines, functions, locals and types
kestrel build main.ks -g lines    # lines and functions only: enough for backtraces
kestrel build main.ks -g none     # nothing
```

`-g` on its own means `-g full`. `KESTREL_BACKTRACE=0` turns the panic
backtrace off at run time, for output that is compared byte for byte.

### Detailed rules

#### Defaults

| Build | Debug info | Frame pointers | Backtrace on panic |
| --- | --- | --- | --- |
| `-O0` (`flock build`) | `full` | On | Names and lines |
| `-O1`, `-O2` (`flock build --release`) | `lines` | On | Names and lines |
| Any build with `-g none` | None | On | Addresses only |

Optimized builds keep line tables by default so a panic in a release binary
still says where it happened. Line tables are cheap: they make the file
larger but don't change the machine code.

#### What the debug info describes

- **Functions** carry their Kestrel name with labels, such as
  `Cart.total(lines:)`, as the name a debugger shows. The mangled symbol is
  recorded as the linkage name, so tools that work with symbols keep working.
- **Generic functions** appear once per instantiation, named with their type
  arguments, such as `Array[Int64].append(_:)`.
- **Lines** map each instruction to the file, line and column of the
  expression it came from. Code the compiler inserts, such as drops at the end
  of a scope, is attributed to the closing brace of that scope.
- **Locals and parameters** (`full` only) have locations a debugger can read,
  including `var` locals that live in registers.
- **Types** (`full` only) describe structs, enums with their cases, tuples,
  `Optional`, references and pointers, so `frame variable` prints fields.
  Types with a custom layout appear as raw bytes until a debugger formatter
  exists for them (see Future directions).

#### Stack walking

Every build keeps frame pointers, so the panic handler can walk the stack
without debug info and without unwind tables. Builds also emit unwind tables
(`.eh_frame`), so a debugger can walk through frames in C libraries that were
built without frame pointers. Neither one adds unwinding to the language:
they describe the stack, they don't run any code when a panic happens.

#### Panic output

On a panic, in order:

1. The message is written to stderr, exactly as today.
2. If `KESTREL_BACKTRACE` isn't `0`, the stack is walked from the panic site
   and each frame is printed with its function name, file, line and column.
   A frame with no debug info prints its symbol name and offset instead, and
   a frame with no symbol prints its address.
3. The process stops with the same trap as today.

Writing the backtrace uses no heap allocation, so a panic caused by running
out of memory can still print one. A second panic while printing stops the
process at once without a backtrace.

A failed `assert` ([0002](0002-assert.md)) prints the same backtrace after
its report. In a test, the backtrace goes to the test's report channel with
the rest of the failure.

#### Platforms

| Platform | Debug info format | Notes |
| --- | --- | --- |
| Linux | DWARF in the executable | Readable by GDB and LLDB |
| macOS | DWARF in a `.dSYM` bundle next to the executable | `kestrel build` runs `dsymutil` when debug info is on. The backtrace reads the bundle at run time |
| Windows | Not in this proposal | CodeView/PDB is a future direction |

### Errors

| Condition | Message |
| --- | --- |
| Unknown `-g` level | `error: unknown debug info level 'X'; expected 'full', 'lines' or 'none'` |
| `dsymutil` missing on macOS | `warning: dsymutil not found; the executable has no debug info. Install the Xcode command line tools` |

There are no new language diagnostics.

## Implementation notes

- **Source locations through the pipeline.** MIR terminators already carry
  spans. Every instruction needs one too, and compiler-inserted instructions
  need a deliberate span (the scope's closing brace, or the call they belong
  to). Inlining and monomorphization must keep them.
- **LLVM backend.** Emit `DICompileUnit`, `DISubprogram`, `DILocation`,
  `DILocalVariable` and type nodes through the DI builder. Set
  `"frame-pointer"="all"` on every function.
- **Cranelift backend.** Cranelift doesn't write DWARF for an object file.
  Record each instruction's source location, collect the address map after
  compilation, and write `.debug_line`, `.debug_info` and `.debug_abbrev`
  with the `gimli` crate, as `rustc_codegen_cranelift` does. Turn on
  `preserve_frame_pointers` and emit unwind info.
- **Runtime.** The panic path gets a frame-pointer walker and a symbolizer
  that reads the binary's own line tables. Both live in the runtime, not the
  stdlib, and allocate nothing.
- **Incremental compilation.** Line numbers make a function's machine code
  depend on where it sits in the file, so adding a line near the top
  invalidates everything below it. Store lines relative to the start of each
  function and fix up the function's base line when the object is written, so
  an edit only invalidates the function it touches.
- **Size.** `full` debug info typically makes a debug executable several
  times larger. `lines` adds much less. Frame pointers cost about one
  register, which measures as a small slowdown on x86-64 and almost none on
  arm64.

## Compatibility

Nothing breaks. Panic output gains lines after the message, which can change
tests that compare stderr exactly; those set `KESTREL_BACKTRACE=0`. Programs
get larger. Programs that spend a lot of time in very hot, register-heavy
loops may get slightly slower from frame pointers.

## Alternatives considered

- **Unwinding on panic.** Unwinding would run `deinit`s on the way out and let
  a caller catch a panic, but it is not needed for a backtrace: a backtrace
  is read from the stack before anything is torn down. Unwinding would add a
  cleanup path to every call, make every stdlib collection safe to observe in
  a half-updated state, and make linear types much harder. It also destroys
  the frames a debugger wants to see. Kestrel keeps abort.
- **Addresses only, symbolized later.** The panic prints raw addresses and a
  separate `kestrel symbolize` command turns them into lines. It keeps the
  runtime smaller but makes every crash report a two-step job, and the
  binary has to be kept around to read it. It stays available as a fallback
  for `-g none` builds.
- **Unwind tables instead of frame pointers.** Walking with `.eh_frame` works
  without frame pointers but needs an unwinder library in every binary and is
  harder to do without allocating. Frame pointers make the walk a few lines
  of code; unwind tables are still emitted for debuggers.
- **No debug info in optimized builds by default.** Rust and C compilers
  default to this. It saves size but leaves a release crash with no location,
  which is exactly when a location matters most.

## Prior art

- **Rust** prints a backtrace on panic when `RUST_BACKTRACE=1` is set, and
  does so even with `panic = "abort"`, which shows that a backtrace doesn't
  need unwinding. We take the environment variable but turn it on by default.
- **Go** always prints a stack trace for every goroutine when a program
  panics. We take the "on by default" choice.
- **Swift** prints a symbolized backtrace when a program crashes, controlled
  by `SWIFT_BACKTRACE`. Like Kestrel, Swift traps instead of unwinding.
- **Zig** prints a stack trace on panic in debug builds and keeps frame
  pointers in them. We keep frame pointers in every build instead.
- **Ubuntu and Fedora** turned frame pointers on for their whole package sets
  so profilers and crash reporters can walk stacks cheaply. That is the
  precedent for keeping them in optimized builds.

## Open questions

1. **Backtrace on by default?** Recommended: yes, with `KESTREL_BACKTRACE=0`
   to turn it off. A panic is already the end of the program, so a few more
   lines of stderr cost nothing.
2. **`lines` by default in optimized builds?** Recommended: yes, for the
   reason under Alternatives considered. `flock build --release -g none`
   remains for size-sensitive builds.
3. **Show frames from the stdlib?** Recommended: show them, but leave out the
   panic machinery above the user's call. Hiding all stdlib frames would hide
   the path from, say, `Array.sort` to a user comparator that panicked.
4. **Keep the trap, or switch to `abort()`?** Recommended: keep the trap for
   now. `abort()` would give SIGABRT, which some crash reporters treat better,
   but changing the signal is separate from this proposal.

## Future directions

- **Debugger formatters** for `String`, `Array`, `Dictionary`, `any P` and
  class references, shipped as LLDB and GDB scripts, so `frame variable`
  prints contents instead of buffers and lengths.
- **CodeView/PDB** for Windows.
- **Backtraces in test reports**, shown by the test runner next to the failed
  assertion ([0001](0001-basic-tests.md)).
- **Split debug info** (`-g full` into a separate file on Linux) to keep
  shipped executables small.
