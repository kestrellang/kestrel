# 0005: Debug Info

- **Status:** Draft
- **Target release:** 0.21 (beta), 0.22 (stable)
- **Author:** jkpdino
- **Tracking issue / PR:** [#325](https://github.com/kestrellang/kestrel/pull/325)
- **Used by:** [0006: Panic Backtraces](0006-panic-backtraces.md)

## Summary

Kestrel programs get DWARF debug info, so a debugger can step through
Kestrel source, stop on a line, show function names and print local
variables. Every build also keeps frame pointers, so tools and the runtime
can walk the stack cheaply. The language and the program's behavior don't
change.

## Motivation

Today a Kestrel binary carries no debug info. Running one under LLDB gets you
this far:

```text
(lldb) bt
* frame #0: 0x0000000100003f2c shop`$s4Cart5total...
  frame #1: 0x0000000100004a10 shop`$s8Checkout6submit...
  frame #2: 0x0000000100004c88 shop`main
```

There are no file names or line numbers and no readable function names, and
`frame variable` has nothing to show. You can't set a breakpoint on a line or
step through a function. The usual workaround is to add `print` calls and
rebuild, which is slow and changes the program being debugged.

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
(lldb) bt
* frame #0: shop`Cart.total(lines:) at Cart.ks:2:31
  frame #1: shop`Checkout.submit(cart:) at Checkout.ks:18:17
  frame #2: shop`main() at main.ks:9:5
```

The amount of debug info is set with `-g`:

```sh
kestrel build main.ks -g full     # lines, functions, locals and types
kestrel build main.ks -g lines    # lines and functions only
kestrel build main.ks -g none     # nothing
```

`-g` on its own means `-g full`. Flock passes the level through from
`flock build -g <level>`.

### Detailed rules

#### Defaults

| Build | Debug info | Frame pointers |
| --- | --- | --- |
| `-O0` (`flock build`) | `full` | On |
| `-O1`, `-O2` (`flock build --release`) | `lines` | On |
| Any build with `-g none` | None | On |

Optimized builds keep line tables by default, so a crash in a release binary
still has a location. Line tables make the file larger but don't change the
machine code.

#### What the debug info describes

- **Functions** carry their Kestrel name with labels, such as
  `Cart.total(lines:)`, as the name a debugger shows. The mangled symbol is
  recorded as the linkage name, so tools that work with symbols keep working.
- **Generic functions** appear once per instantiation, named with their type
  arguments, such as `Array[Int64].append(_:)`.
- **Inlined calls** are recorded as inlined frames, so a backtrace through an
  optimized build still shows the function that was inlined.
- **Lines** map each instruction to the file, line and column of the
  expression it came from. Code the compiler inserts, such as drops at the end
  of a scope, is attributed to the closing brace of that scope.
- **Locals and parameters** (`full` only) have locations a debugger can read,
  including `var` locals that live in registers. In optimized builds some
  locals are reported as optimized out, as in C and Rust.
- **Types** (`full` only) describe structs, enums with their cases, tuples,
  `Optional`, references and pointers, so `frame variable` prints fields.
  Types with a custom layout appear as raw bytes until a debugger formatter
  exists for them (see Future directions).

#### Stack walking

Every build keeps frame pointers, so a profiler, a crash reporter or the
runtime can walk the stack without reading debug info. Builds also emit
unwind tables (`.eh_frame`), so a debugger can walk through frames in C
libraries that were built without frame pointers. Neither adds unwinding to
the language: they describe the stack, and no code runs because of them when
a program panics.

#### Platforms

| Platform | Debug info format | Notes |
| --- | --- | --- |
| Linux | DWARF in the executable | Readable by GDB and LLDB |
| macOS | DWARF in a `.dSYM` bundle next to the executable | `kestrel build` runs `dsymutil` when debug info is on |
| Windows | Not in this proposal | CodeView/PDB is a future direction |

### Errors

| Condition | Message |
| --- | --- |
| Unknown `-g` level | `error: unknown debug info level 'X'; expected 'full', 'lines' or 'none'` |
| `dsymutil` missing on macOS | `warning: dsymutil not found; the executable has no debug info. Install the Xcode command line tools` |

There are no new language diagnostics.

## Implementation notes

- **Source locations through the pipeline.** Every MIR instruction needs a
  source span, and compiler-inserted instructions need a deliberate one (the
  scope's closing brace, or the call they belong to). Inlining and
  monomorphization must keep them.
- **LLVM backend.** Emit compile units, subprograms, locations, local
  variables and type nodes through LLVM's DI builder. Set
  `"frame-pointer"="all"` on every function.
- **Cranelift backend.** Cranelift doesn't write DWARF for an object file.
  Record each instruction's source location, collect the address map after
  compilation, and write `.debug_line`, `.debug_info` and `.debug_abbrev`
  with the `gimli` crate, as `rustc_codegen_cranelift` does. Turn on
  `preserve_frame_pointers` and emit unwind info.
- **Incremental compilation.** Line numbers make a function's machine code
  depend on where it sits in the file, so adding a line near the top would
  invalidate everything below it. Store lines relative to the start of each
  function and fix up the function's base line when the object is written, so
  an edit only invalidates the function it touches.
- **Size.** `full` debug info typically makes a debug executable several
  times larger. `lines` adds much less. Frame pointers cost about one
  register, which measures as a small slowdown on x86-64 and almost none on
  arm64.

## Compatibility

Nothing breaks. Executables get larger. Programs that spend a lot of time in
very hot, register-heavy loops may get slightly slower from frame pointers.

## Alternatives considered

- **No debug info in optimized builds by default.** Rust and C compilers
  default to this. It saves size but leaves a release crash with no location,
  which is exactly when a location matters most.
- **Unwind tables instead of frame pointers.** Walking with `.eh_frame` works
  without frame pointers but needs an unwinder library and is harder to do
  without allocating. Frame pointers make a walk a few lines of code. Unwind
  tables are still emitted for debuggers.
- **Debug info from one backend only.** Emitting DWARF only from LLVM would
  halve the work, but `-O0` builds use Cranelift, and those are the builds
  people debug.

## Prior art

- **Rust** emits full debug info in debug builds and none in release builds
  by default, and writes DWARF from its Cranelift backend with `gimli`. We
  take the Cranelift approach and keep line tables in release builds.
- **Swift** puts DWARF in a `.dSYM` bundle on macOS and ships LLDB
  formatters for its standard library types. We take both.
- **Ubuntu and Fedora** turned frame pointers on for their whole package sets
  so profilers and crash reporters can walk stacks cheaply. That is the
  precedent for keeping them in optimized builds.

## Open questions

1. **`lines` by default in optimized builds?** Recommended: yes, for the
   reason under Alternatives considered. `flock build --release -g none`
   remains for size-sensitive builds.
2. **Frame pointers in every build?** Recommended: yes. The cost is small,
   and [0006](0006-panic-backtraces.md) relies on them for an allocation-free
   stack walk.

## Future directions

- **Debugger formatters** for `String`, `Array`, `Dictionary`, `any P` and
  class references, shipped as LLDB and GDB scripts, so `frame variable`
  prints contents instead of buffers and lengths.
- **CodeView/PDB** for Windows.
- **Split debug info** (`-g full` into a separate file on Linux) to keep
  shipped executables small.
