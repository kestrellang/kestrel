// Ending the process.

module std.system

import std.numeric.(Int32)

extend Process {
    /// Ends the process with `code`, the same type `@main` returns.
    ///
    /// Runs `atexit` handlers, which flush C stdio buffers and std.streams'
    /// standard output buffer. Kestrel values still in scope are **not**
    /// deinitialized, so flush any other buffered writers first.
    ///
    /// # Examples
    ///
    /// ```
    /// if not configFound {
    ///     eprintln("no config file");
    ///     Process.exit(2)
    /// }
    /// ```
    public static func exit(code: ExitCode) -> ! {
        unsafe native_exit(Int32(from: code.value));
        loop {}
    }

    /// Ends the process immediately with `SIGABRT`, without running `atexit`
    /// handlers or flushing anything. For states where continuing, or even
    /// cleaning up, could do harm. Use `Process.exit` for ordinary failures.
    public static func abort() -> ! {
        unsafe native_abort();
        loop {}
    }
}
