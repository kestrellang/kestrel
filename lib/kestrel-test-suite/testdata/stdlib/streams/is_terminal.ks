// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: false false false\n

// isTerminal wraps isatty(3). Under the test runner stdout is a pipe, so it
// reports false, and so does a descriptor that isn't open.
module Test

import std.streams.(StandardOutput, FileDescriptor)

@main
func main() -> lang.i64 {
    println("\(StandardOutput().isTerminal) \(FileDescriptor(1).isTerminal) \(FileDescriptor(999).isTerminal)");
    0
}
