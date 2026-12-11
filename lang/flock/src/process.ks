// Running other programs: the compiler, cc, kestrel-doc and the binaries
// flock builds.
//
// Programs run from an argument list with std's `Command`, never through a
// shell, so a path with spaces, quotes or `$` reaches the program as one
// argument. Only `c-flags-cmd` and `link-cmd` from a manifest are shell
// scripts by design, and they go through `shellOutput`.

module flock.process

import flock.error.(FlockError)

/// Runs `program` with `args`, sharing flock's stdio, and returns its exit
/// code. A program killed by a signal reports 128 + the signal, as shells do.
public func runProgram(program: String, args: Array[String]) -> Int32 throws FlockError {
    var command = Command(program);
    command.arguments(args);
    let status = match command.run() {
        .Ok(s) => s,
        .Err(e) => throw FlockError.IoError("cannot run \(program): \(e)")
    };
    .Ok(exitCodeOf(status))
}

/// Runs `program` with `args` and returns its trimmed standard output, or an
/// error carrying its standard error when it fails.
public func programOutput(program: String, args: Array[String]) -> String throws FlockError {
    var command = Command(program);
    command.arguments(args);
    let output = match command.output() {
        .Ok(o) => o,
        .Err(e) => throw FlockError.IoError("cannot run \(program): \(e)")
    };
    if not output.status.isSuccess {
        let stderr = output.standardErrorText() ?? "";
        throw FlockError.IoError("\(program) failed: \(stderr.trimmed())")
    }
    var text = output.standardOutputText() ?? "";
    text.trimEnd();
    .Ok(text)
}

/// Runs a manifest's `c-flags-cmd` or `link-cmd` script with `/bin/sh` from
/// the package root and returns its trimmed standard output.
public func shellOutput(script: String, directory: String) -> String throws FlockError {
    var command = Command.shell(script);
    command.directory(Path(directory));
    let output = match command.output() {
        .Ok(o) => o,
        .Err(e) => throw FlockError.IoError("cannot run `\(script)`: \(e)")
    };
    if not output.status.isSuccess {
        throw FlockError.IoError("`\(script)` failed: \((output.standardErrorText() ?? "").trimmed())")
    }
    var text = output.standardOutputText() ?? "";
    text.trimEnd();
    .Ok(text)
}

/// The exit code a parent shell would see for `status`.
public func exitCodeOf(status: ExitStatus) -> Int32 {
    match status.code {
        some code => Int32(from: code.value),
        null => 1
    }
}

/// True if `program` can be found on PATH (or is a path that exists).
public func programExists(program: String) -> Bool {
    if program.contains("/") { return Path(program).exists() }
    Command.find(program).isSome
}

/// Opens `target` (a file path or URL) with the desktop's default handler:
/// `open` on macOS, `xdg-open` elsewhere.
public func openInBrowser(target: String) -> () throws FlockError {
    let opener = if Platform.current.operatingSystem == .Darwin { "open" } else { "xdg-open" };
    if not programExists(opener) {
        throw FlockError.IoError("no `\(opener)` to open \(target); open it yourself")
    }
    let code = try runProgram(opener, [target]);
    if code != 0 { throw FlockError.IoError("\(opener) exited with code \(Int64(from: code))") }
    .Ok(())
}
