// jessup, the Kestrel toolchain manager: the command line.
//
// Started as `kestrel`, `flock`, `kestrel-lsp` or `kestrel-doc` (the links
// in ~/.jessup/bin), jessup is a proxy for that tool; see proxy.ks.
// Otherwise it parses its own commands, dispatches, and turns errors into
// an `error:` line and an exit code: 0 success, 1 failure, 2 usage.

module jessup.main

import clutch.os.(getArgv)
import clutch.command.(Command)
import clutch.argument.(Argument)
import clutch.matches.(ArgumentMatches)
import clutch.output.(error, help, isInteractive)
import tui.(Select, Line)
import jessup.error.(JessupError)
import jessup.version.(jessupVersion)
import jessup.github.(namedChannels)
import jessup.proxy.(runAsProxy)
import jessup.picker.(PickerAction, runPicker)
import jessup.commands.(installCommand, defaultCommand, listCommand, showCommand, whichCommand, updateCommand, removeCommand, runCommand, doctorCommand, selfUpdateCommand)

@main
func main() -> Int64 {
    if let some code = runAsProxy(Process.arguments()) { return code }

    let cli = commandLine();
    let matches = match cli.parse(from: getArgv()) {
        .Ok(m) => m,
        .Err(e) => {
            // --help and --version arrive as a Message: printed, and a success.
            match e {
                .Message(text) => { println(text); return 0 },
                _ => {
                    let text = e.description();
                    eprintln(if text.starts(with: "error") { text } else { "error: \(text)" });
                    return 2
                }
            }
        }
    };
    guard let some sub = matches.subcommand else {
        if isInteractive() { return pickerLoop() }
        println(cli.helpText());
        return 0
    };
    let m = if matches.submatches.isEmpty { ArgumentMatches() } else { matches.submatches(0).clone() };
    dispatch(sub, m, cli)
}

/// Runs subcommand `sub` with its matches `m`; returns the exit code.
func dispatch(sub: String, m: ArgumentMatches, cli: Command) -> Int64 {
    if sub == "install" { return finish(installCommand(m.value(of: "channel") ?? "preview")) }
    if sub == "default" { return finish(defaultCommand(m.value(of: "toolchain"))) }
    if sub == "list" { return finish(listCommand()) }
    if sub == "show" { return finish(showCommand()) }
    if sub == "which" { return finish(whichCommand(m.value(of: "tool") ?? "kestrel")) }
    if sub == "update" { return counted(updateCommand(m.hasFlag("keep"))) }
    if sub == "remove" { return finish(removeCommand(m.value(of: "toolchain"), yes: m.hasFlag("yes"))) }
    if sub == "run" {
        return match runCommand(m.value(of: "toolchain") ?? "", m.allPositionals(of: "command")) {
            .Ok(code) => code,
            .Err(e) => report(e)
        }
    }
    if sub == "doctor" { return counted(doctorCommand()) }
    if sub == "self" {
        if m.subcommand == .Some("update") { return finish(selfUpdateCommand()) }
        error("usage: jessup self update");
        return 2
    }
    if sub == "completions" {
        let shell = m.value(of: "shell") ?? "";
        match cli.completionScript(for: shell) {
            some script => { print(script); return 0 },
            null => { error("unknown shell '\(shell)' (bash, zsh or fish)"); return 2 }
        }
    }
    println(cli.helpText());
    2
}

/// Bare `jessup` in a terminal: the picker, then the action it chose.
func pickerLoop() -> Int64 {
    let action = match runPicker() {
        .Ok(a) => a,
        .Err(e) => return report(e)
    };
    match action {
        .SetDefault(name) => finish(defaultCommand(.Some(name))),
        .Remove(name) => finish(removeCommand(.Some(name), yes: false)),
        .Update => counted(updateCommand(false)),
        .Install => {
            var options = Array[Line]();
            for c in namedChannels { options.append(Line(text: c.clone())); }
            match Select("Install which channel?", options: options).startingAt(1).ask() {
                .Ok(some i) => finish(installCommand(namedChannels(i))),
                _ => 0
            }
        },
        .Quit => 0
    }
}

/// 0 on success; otherwise reports the error and returns 1.
func finish(result: () throws JessupError) -> Int64 {
    match result {
        .Ok(_) => 0,
        .Err(e) => report(e)
    }
}

/// For commands that return a failure count: 0 when none failed.
func counted(result: Int64 throws JessupError) -> Int64 {
    match result {
        .Ok(0) => 0,
        .Ok(_) => 1,
        .Err(e) => report(e)
    }
}

/// Prints an error with a hint where one helps, and returns 1.
func report(e: JessupError) -> Int64 {
    if let .Cancelled = e { return 1 }
    error(e.description());
    match e {
        .NotInstalled(name: n, source: _) => help("`jessup install \(n)` installs it; `jessup list` shows what is installed"),
        .DigestMismatch(_) => help("the download does not match what GitHub published; try again, and report it if it persists"),
        .NetworkError(_) => help("set GITHUB_TOKEN if GitHub is rate limiting you"),
        _ => {}
    };
    1
}

// ============================================================================
// COMMAND LINE
// ============================================================================

func commandLine() -> Command {
    let toolchainArg = Argument(positional: "toolchain", about: "A toolchain name (nightly-2026-03-02), channel (nightly) or version (0.16.2)");
    var cmd = Command("jessup", about: "Kestrel toolchain manager", version: jessupVersion);
    cmd = cmd.subcommand(Command("install", about: "Install the newest toolchain of a channel, or a version")
        .argument(Argument(positional: "channel", about: "stable, preview, beta, nightly, or a version like 0.16.2 (default: preview)").optional()));
    cmd = cmd.subcommand(Command("default", about: "Set the default toolchain; asks which when none is named")
        .argument(toolchainArg.clone().optional()));
    cmd = cmd.subcommand(Command("list", about: "Show installed toolchains"));
    cmd = cmd.subcommand(Command("show", about: "Show the toolchain used in this directory, and why"));
    cmd = cmd.subcommand(Command("which", about: "Print the path of a tool from the toolchain used here")
        .argument(Argument(positional: "tool", about: "kestrel, flock, kestrel-lsp or kestrel-doc (default: kestrel)").optional()));
    cmd = cmd.subcommand(Command("update", about: "Update every installed channel to its newest release")
        .argument(Argument(flag: "keep", about: "Keep the toolchains being replaced")));
    cmd = cmd.subcommand(Command("remove", about: "Remove an installed toolchain")
        .argument(toolchainArg.clone().optional())
        .argument(Argument(flag: "yes", short: "y", about: "Remove the default without asking")));
    cmd = cmd.subcommand(Command("run", about: "Run a command with a toolchain: jessup run nightly -- flock build")
        .argument(toolchainArg.clone().required())
        .argument(Argument(positional: "command", about: "The command and its arguments").optional().multiple()));
    cmd = cmd.subcommand(Command("doctor", about: "Check the installation for problems"));
    cmd = cmd.subcommand(Command("self", about: "Manage jessup itself")
        .subcommand(Command("update", about: "Install the latest jessup into ~/.jessup/bin")));
    cmd = cmd.subcommand(Command("completions", about: "Print a shell completion script")
        .argument(Argument(positional: "shell", about: "bash, zsh or fish").required()));
    cmd
}
