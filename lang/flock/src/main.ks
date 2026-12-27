// flock, the Kestrel package manager: the command line.
//
// Each command lives in a cmd_* module; this file defines the arguments,
// dispatches, and turns errors into an `error:` line and an exit code.

module flock.main

import clutch.os.(getArgv)
import clutch.command.(Command)
import clutch.argument.(Argument)
import clutch.matches.(ArgumentMatches)
import clutch.error.(ParseError)
import clutch.output.(error, help, isInteractive)
import flock.error.(FlockError)
import flock.context.(locate, currentDir)
import flock.cmd_build.(BuildOptions, buildCommand, runCommand, checkCommand, testCommand, installCommand)
import flock.cmd_deps.(AddOptions, addCommand, removeCommand, updateCommand, treeCommand, outdatedCommand)
import flock.cmd_registry.(searchCommand, infoCommand, storeListCommand, storeAddCommand, storeRemoveCommand, cacheInfoCommand, cacheCleanCommand)
import flock.cmd_project.(InitOptions, initCommand, newCommand, docCommand)
import flock.publish.(PublishOptions, publish)
import flock.cmd_build.(singleProject)
import flock.browse.(browseCommand)

import flock.analytics.(flockVersion)

@main
func main() -> Int64 {
    let cli = commandLine();
    let matches = match cli.parse(from: getArgv()) {
        .Ok(m) => m,
        .Err(e) => {
            // --help and --version arrive as a Message: printed, and a success.
            match e {
                .Message(text) => { println(text); return 0 },
                _ => {
                    // ParseError descriptions carry their own "error: ".
                    let text = e.description();
                    eprintln(if text.starts(with: "error") { text } else { "error: \(text)" });
                    return 2
                }
            }
        }
    };
    guard let some sub = matches.subcommand else {
        // Bare `flock` in a terminal, inside a package: the package browser.
        if isInteractive() and locate(currentDir()).isOk {
            return finish(browseCommand())
        }
        println(cli.helpText());
        return 0
    };
    let m = if matches.submatches.isEmpty { ArgumentMatches() } else { matches.submatches(0).clone() };
    dispatch(sub, m, cli)
}

/// Runs subcommand `sub` with its matches `m`; returns the exit code.
func dispatch(sub: String, m: ArgumentMatches, cli: Command) -> Int64 {
    if sub == "build" { return finish(buildCommand(buildOptions(m))) }
    if sub == "run" {
        return match runCommand(buildOptions(m), m.allPositionals(of: "args")) {
            .Ok(code) => Int64(from: code),
            .Err(e) => report(e)
        }
    }
    if sub == "check" { return finish(checkCommand(buildOptions(m))) }
    if sub == "test" {
        return match testCommand(buildOptions(m), filter: m.value(of: "filter")) {
            .Ok(failed) => if failed == 0 { 0 } else { 1 },
            .Err(e) => report(e)
        }
    }
    if sub == "install" {
        var o = buildOptions(m);
        o.release = not m.hasFlag("debug");
        return finish(installCommand(m.value(of: "package"), o, force: m.hasFlag("force")))
    }
    if sub == "init" { return finish(initCommand(initOptions(m))) }
    if sub == "new" { return finish(newCommand(m.value(of: "name") ?? "", initOptions(m))) }
    if sub == "add" {
        var o = AddOptions();
        o.dev = m.hasFlag("dev");
        o.store = m.value(of: "store");
        o.offline = m.hasFlag("offline");
        return finish(addCommand(m.allPositionals(of: "packages"), options: o))
    }
    if sub == "remove" { return finish(removeCommand(m.allPositionals(of: "packages"), dev: m.hasFlag("dev"), offline: m.hasFlag("offline"))) }
    if sub == "update" { return finish(updateCommand(m.allPositionals(of: "packages"))) }
    if sub == "tree" { return finish(treeCommand(m.hasFlag("dev"))) }
    if sub == "outdated" { return finish(outdatedCommand()) }
    if sub == "publish" {
        var o = PublishOptions();
        o.store = m.value(of: "store");
        o.dryRun = m.hasFlag("dry-run");
        o.yes = m.hasFlag("yes");
        let project = match singleProject() { .Ok(p) => p, .Err(e) => return report(e) };
        return match publish(project, options: o) {
            .Ok(true) => 0,
            .Ok(false) => { error("publish cancelled"); 1 },
            .Err(e) => report(e)
        }
    }
    if sub == "search" { return finish(searchCommand(m.value(of: "query") ?? "", store: m.value(of: "store"))) }
    if sub == "info" { return finish(infoCommand(m.value(of: "package") ?? "", store: m.value(of: "store"))) }
    if sub == "store" { return storeDispatch(m) }
    if sub == "cache" {
        if m.subcommand == .Some("clean") { return finish(cacheCleanCommand()) }
        return finish(cacheInfoCommand())
    }
    if sub == "doc" { return finish(docCommand(m.hasFlag("open"))) }
    if sub == "browse" { return finish(browseCommand()) }
    if sub == "completions" {
        let shell = m.value(of: "shell") ?? "";
        match cli.completionScript(for: shell) {
            some script => { print(script); return 0 },
            null => { error("unknown shell '\(shell)' (bash, zsh or fish)"); return 2 }
        }
    }
    error("unknown command '\(sub)'");
    2
}

func storeDispatch(m: ArgumentMatches) -> Int64 {
    guard let some sub = m.subcommand else { return finish(storeListCommand()) }
    let s = if m.submatches.isEmpty { ArgumentMatches() } else { m.submatches(0).clone() };
    if sub == "list" { return finish(storeListCommand()) }
    if sub == "add" { return finish(storeAddCommand(s.value(of: "name") ?? "", s.value(of: "location") ?? "", tokenEnv: s.value(of: "token-env"))) }
    if sub == "remove" { return finish(storeRemoveCommand(s.value(of: "name") ?? "")) }
    error("unknown store command '\(sub)'");
    2
}

func buildOptions(m: ArgumentMatches) -> BuildOptions {
    var o = BuildOptions();
    o.release = m.hasFlag("release");
    o.bin = m.value(of: "bin");
    o.offline = m.hasFlag("offline");
    o.workspace = m.hasFlag("workspace");
    o
}

func initOptions(m: ArgumentMatches) -> InitOptions {
    var o = InitOptions();
    o.lib = m.hasFlag("lib");
    o.yes = m.hasFlag("yes");
    o
}

/// 0 on success; otherwise reports the error and returns 1.
func finish(result: () throws FlockError) -> Int64 {
    match result {
        .Ok(_) => 0,
        .Err(e) => report(e)
    }
}

/// Prints an error with a hint where one helps, and returns 1.
func report(e: FlockError) -> Int64 {
    error(e.description());
    match e {
        .ManifestNotFound(_) => help("run `flock init` to make one, or `flock new <name>` for a new directory"),
        .DependencyNotFound(_) => help("`flock search <name>` lists what the stores have"),
        .IncompatibleCompiler(_) => help("`jessup update` gets the newest compiler; `jessup install <version>` a specific one"),
        .ChecksumMismatch(_) => help("the package changed after it was locked; if you trust the new copy, `flock update <name>` re-locks it"),
        .CompilerFailed(_) => {},
        _ => {}
    };
    1
}

// ============================================================================
// COMMAND LINE
// ============================================================================

func commandLine() -> Command {
    let release = Argument(flag: "release", about: "Build optimized (-O 2)");
    let bin = Argument("bin", about: "Only the named binary target", placeholder: "NAME");
    let offline = Argument(flag: "offline", about: "Use only locked, cached packages; never touch the network");
    let workspace = Argument(flag: "workspace", about: "Every package in the workspace");

    var store = Command("store", about: "List, add and remove package stores");
    store = store.subcommand(Command("list", about: "Show the configured stores"));
    store = store.subcommand(Command("add", about: "Add a store: a registry URL or a directory")
        .argument(Argument(positional: "name", about: "Store name").required())
        .argument(Argument(positional: "location", about: "https://… registry URL, or a directory").required())
        .argument(Argument("token-env", about: "Environment variable holding the publish token", placeholder: "VAR")));
    store = store.subcommand(Command("remove", about: "Remove a store")
        .argument(Argument(positional: "name", about: "Store name").required()));

    var cmd = Command("flock", about: "Package manager for Kestrel", version: flockVersion);
    cmd = cmd.subcommand(Command("build", about: "Build the package's binaries")
        .argument(release).argument(bin).argument(offline).argument(workspace));
    cmd = cmd.subcommand(Command("run", about: "Build and run a binary; arguments after -- go to it")
        .argument(release).argument(bin).argument(offline)
        .argument(Argument(positional: "args", about: "Arguments for the program").optional().multiple()));
    cmd = cmd.subcommand(Command("check", about: "Type-check without building")
        .argument(offline).argument(workspace));
    cmd = cmd.subcommand(Command("test", about: "Build and run the tests in tests/")
        .argument(Argument(positional: "filter", about: "Only tests whose name contains this").optional())
        .argument(release).argument(offline).argument(workspace));
    cmd = cmd.subcommand(Command("add", about: "Add dependencies to flock.toml")
        .argument(Argument(positional: "packages", about: "org/pkg, org/pkg@^1.2, pkg, or a directory").optional().multiple())
        .argument(Argument(flag: "dev", about: "Add to [dev-dependencies]"))
        .argument(Argument("store", about: "Take the package from this store", placeholder: "NAME"))
        .argument(offline));
    cmd = cmd.subcommand(Command("remove", about: "Remove dependencies from flock.toml")
        .argument(Argument(positional: "packages", about: "Dependency names").optional().multiple())
        .argument(Argument(flag: "dev", about: "Only from [dev-dependencies]"))
        .argument(offline));
    cmd = cmd.subcommand(Command("update", about: "Move locked packages to the newest versions allowed")
        .argument(Argument(positional: "packages", about: "Only these packages").optional().multiple()));
    cmd = cmd.subcommand(Command("tree", about: "Show the dependency tree")
        .argument(Argument(flag: "dev", about: "Include [dev-dependencies]")));
    cmd = cmd.subcommand(Command("outdated", about: "Show dependencies with newer versions"));
    cmd = cmd.subcommand(Command("search", about: "Search the stores for packages")
        .argument(Argument(positional: "query", about: "Text in a package's name or description").required())
        .argument(Argument("store", about: "Only this store", placeholder: "NAME")));
    cmd = cmd.subcommand(Command("info", about: "Show a package's details")
        .argument(Argument(positional: "package", about: "org/pkg").required())
        .argument(Argument("store", about: "Only this store", placeholder: "NAME")));
    cmd = cmd.subcommand(Command("browse", about: "Browse, search and add packages in a terminal UI"));
    cmd = cmd.subcommand(Command("install", about: "Build binaries and install them into ~/.flock/bin")
        .argument(Argument(positional: "package", about: "org/pkg[@version] or a directory; omit for this package").optional())
        .argument(bin)
        .argument(Argument(flag: "force", about: "Overwrite an installed binary"))
        .argument(Argument(flag: "debug", about: "Build unoptimized"))
        .argument(offline));
    cmd = cmd.subcommand(Command("init", about: "Make a package in the current directory")
        .argument(Argument(flag: "lib", about: "A library (src/lib.ks) instead of a binary"))
        .argument(Argument(flag: "yes", short: "y", about: "Use the defaults without asking")));
    cmd = cmd.subcommand(Command("new", about: "Make a package in a new directory")
        .argument(Argument(positional: "name", about: "Directory and package name").required())
        .argument(Argument(flag: "lib", about: "A library (src/lib.ks) instead of a binary"))
        .argument(Argument(flag: "yes", short: "y", about: "Use the defaults without asking")));
    cmd = cmd.subcommand(Command("publish", about: "Publish the package to a store")
        .argument(Argument("store", about: "Store to publish to (default: default)", placeholder: "NAME"))
        .argument(Argument(flag: "dry-run", about: "List what would be published, upload nothing"))
        .argument(Argument(flag: "yes", short: "y", about: "Don't ask for confirmation")));
    cmd = cmd.subcommand(store);
    cmd = cmd.subcommand(Command("cache", about: "Show the package cache")
        .subcommand(Command("clean", about: "Delete every cached package")));
    cmd = cmd.subcommand(Command("doc", about: "Generate documentation with kestrel-doc")
        .argument(Argument(flag: "open", about: "Open it afterwards")));
    cmd = cmd.subcommand(Command("completions", about: "Print a shell completion script")
        .argument(Argument(positional: "shell", about: "bash, zsh or fish").required()));
    cmd
}
