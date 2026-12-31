// init, new and doc.

module flock.cmd_project

import tui.(Input, Select, Line)
import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.context.(currentDir)
import flock.cmd_build.(singleProject)
import flock.edit.(tomlString)
import flock.process.(runProgram, programExists, openInBrowser)
import flock.registry.(shortName)
import clutch.output.(status, detail, warning, isInteractive)

/// What `flock init` asks for.
public struct InitOptions: Cloneable {
    public var lib: Bool
    /// Accept every default without asking.
    public var yes: Bool
    public var name: String?

    public init() {
        self.lib = false;
        self.yes = false;
        self.name = null;
    }

    public func clone() -> InitOptions {
        var o = InitOptions();
        o.lib = self.lib;
        o.yes = self.yes;
        o.name = self.name.clone();
        o
    }
}

/// `flock new <name>`: makes the directory, then `init` in it.
public func newCommand(name: String, options: InitOptions) -> () throws FlockError {
    let dir = joinPath(base: currentDir(), rel: name);
    if Path(dir).exists() { throw FlockError.IoError("\(name) already exists") }
    if let .Err(e) = Directory.createAll(Path(dir.clone())) {
        throw FlockError.IoError("cannot create \(dir): \(e)")
    }
    var o = options.clone();
    o.name = .Some(lastComponent(name));
    try initIn(dir, o)
}

/// `flock init`: a flock.toml and a starter source in the current directory.
/// Asks for the details when run in a terminal, unless `-y` is given.
public func initCommand(options: InitOptions) -> () throws FlockError {
    initIn(currentDir(), options)
}

func initIn(dir: String, options: InitOptions) -> () throws FlockError {
    let manifestPath = joinPath(base: dir, rel: "flock.toml");
    if Path(manifestPath).exists() { throw FlockError.IoError("flock.toml already exists in \(dir)") }

    var name = options.name ?? lastComponent(dir);
    var org = Environment.variable("FLOCK_ORG") ?? "";
    var license = "MIT";
    var lib = options.lib;
    if isInteractive() and not options.yes {
        name = ask("Package name", name);
        org = ask("Org (for publishing)", org);
        license = ask("License", license);
        let kinds = [Line(text: "binary  (src/main.ks)"), Line(text: "library (src/lib.ks)")];
        match Select("Kind", options: kinds).startingAt(if lib { 1 } else { 0 }).ask() {
            .Ok(some i) => lib = i == 1,
            .Ok(null) => return .Err(FlockError.IoError("cancelled")),
            .Err(_) => {}
        };
    }

    var manifest = "[package]\nname = \(tomlString(name))\nversion = \"0.1.0\"\n";
    if not org.isEmpty { manifest.append("org = \(tomlString(org))\n"); }
    manifest.append("description = \"\"\nlicense = \(tomlString(license))\n\n[dependencies]\n");
    if let .Err(e) = File.writeText(Path(manifestPath), manifest) {
        throw FlockError.IoError("cannot write \(manifestPath): \(e)")
    }

    let src = joinPath(base: dir, rel: "src");
    if let .Err(e) = Directory.createAll(Path(src.clone())) {
        throw FlockError.IoError("cannot create \(src): \(e)")
    }
    let moduleBase = moduleName(name);
    let (file, body) = if lib {
        ("lib.ks", "module \(moduleBase)\n\n/// Returns a friendly greeting.\npublic func greeting() -> String {\n    \"Hello from \(name)\"\n}\n")
    } else {
        ("main.ks", "module \(moduleBase).main\n\n@main\nfunc main() -> Int64 {\n    println(\"Hello from \(name)!\");\n    0\n}\n")
    };
    let entry = joinPath(base: src, rel: file);
    if not Path(entry).exists() {
        if let .Err(e) = File.writeText(Path(entry), body) {
            throw FlockError.IoError("cannot write \(entry): \(e)")
        }
    }
    let gitignore = joinPath(base: dir, rel: ".gitignore");
    if not Path(gitignore).exists() {
        let ignored = if lib { "/target\n" } else { "/target\n/\(shortName(name))\n" };
        let _ = File.writeText(Path(gitignore), ignored);
    }
    status("Created", "\(if lib { "library" } else { "binary" }) package \(name) (flock.toml, src/\(file))");
    .Ok(())
}

/// Asks one question, falling back to `fallback` on an empty answer or error.
func ask(question: String, fallback: String) -> String {
    match Input(question).defaulting(to: fallback.clone()).ask() {
        .Ok(some answer) => if answer.isEmpty { fallback.clone() } else { answer },
        _ => fallback.clone()
    }
}

/// `name` as a module name: `/` becomes `.` (`images/jpeg` is `images.jpeg`),
/// and anything else but letters, digits and `_` becomes `_`.
public func moduleName(name: String) -> String {
    var out = String();
    for c in name.chars {
        let ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        out.append(char: if ok { c } else if c == '/' { '.' } else { '_' });
    }
    if out.isEmpty { "pkg" } else { out }
}

func lastComponent(path: String) -> String {
    Path(path).name ?? path.clone()
}

/// `flock doc [--open]`: documentation for the package with kestrel-doc,
/// as markdown and JSON under target/flock/doc.
public func docCommand(open: Bool) -> () throws FlockError {
    let project = try singleProject();
    if not programExists("kestrel-doc") {
        throw FlockError.IoError("kestrel-doc isn't installed (it ships with the toolchain; run `jessup install`)")
    }
    let out = joinPath(base: project.targetDir, rel: "doc");
    let src = joinPath(base: project.rootDir, rel: project.manifest.package.source);
    status("Documenting", "\(project.package.name) v\(project.package.version)");
    let code = try runProgram("kestrel-doc", ["--src", src, "--out", joinPath(base: out, rel: "json"), "--md-out", joinPath(base: out, rel: "markdown"), "--format", "both"]);
    if code != 0 { throw FlockError.CompilerFailed(code) }
    let markdown = joinPath(base: out, rel: "markdown");
    status("Finished", "docs in \(out)");
    if open {
        // The package's own module page, else the folder.
        let page = joinPath(base: markdown, rel: "\(moduleName(project.package.name)).md");
        try openInBrowser(if Path(page).exists() { page } else { markdown });
    }
    .Ok(())
}
