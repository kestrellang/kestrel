// Behavior checks for ignore: gitignore rule semantics (anchoring,
// negation, directory-only, nested files) and the Finder walk.

module ignore_tests

import ignore.(Ignore, Finder, Verdict)

func check(name: String, got: Bool, want: Bool) {
    if got == want { print("PASS \(name)\n") } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n") }
}

@main
func main() -> Int64 {
    var rules = Ignore();
    rules.add(rules: "# comment\ntarget/\n*.log\n!keep.log\n/build\ndocs/*.md\n\\#hash\n{x}\ntrail\\ \n");
    check("dir rule on dir", rules.isIgnored("target", isDirectory: true), true);
    check("dir rule on file", rules.isIgnored("target", isDirectory: false), false);
    check("inside ignored dir", rules.isIgnored("target/debug/app", isDirectory: false), true);
    check("nested target", rules.isIgnored("a/target/x", isDirectory: false), true);
    check("log anywhere", rules.isIgnored("a/b/c.log", isDirectory: false), true);
    check("negation", rules.isIgnored("logs/keep.log", isDirectory: false), false);
    check("anchored top", rules.isIgnored("build", isDirectory: true), true);
    check("anchored not nested", rules.isIgnored("a/build", isDirectory: true), false);
    check("middle slash anchors", rules.isIgnored("docs/a.md", isDirectory: false), true);
    check("middle slash no deeper", rules.isIgnored("docs/x/a.md", isDirectory: false), false);
    check("middle slash not nested", rules.isIgnored("sub/docs/a.md", isDirectory: false), false);
    check("escaped hash", rules.isIgnored("#hash", isDirectory: false), true);
    check("literal braces", rules.isIgnored("{x}", isDirectory: false), true);
    check("escaped trailing space", rules.isIgnored("trail ", isDirectory: false), true);
    check("unmatched", rules.isIgnored("src/main.ks", isDirectory: false), false);
    var nested = Ignore();
    nested.add(rules: "*.tmp");
    nested.add(rules: "!a.tmp\n/only", in: "sub");
    check("nested negation", nested.isIgnored("sub/a.tmp", isDirectory: false), false);
    check("nested scoped", nested.isIgnored("a.tmp", isDirectory: false), true);
    check("nested anchored", nested.isIgnored("sub/only", isDirectory: false), true);
    check("nested anchored elsewhere", nested.isIgnored("only", isDirectory: false), false);
    check("verdict", nested.check("sub/a.tmp", isDirectory: false) == Verdict.Included, true);

    let dir = match Directory.createTemporary(prefix: "kignore") { .Ok(d) => d, .Err(_) => return 1 };
    let _ = Directory.createAll(dir / Path("src/inner"));
    let _ = Directory.createAll(dir / Path("target/debug"));
    let _ = Directory.createAll(dir / Path(".git"));
    let _ = Directory.createAll(dir / Path("gen"));
    let _ = File.writeText(dir / Path("src/main.ks"), "");
    let _ = File.writeText(dir / Path("src/inner/a.ks"), "");
    let _ = File.writeText(dir / Path("src/inner/skip.ks"), "");
    let _ = File.writeText(dir / Path("src/inner/.gitignore"), "skip.ks\n");
    let _ = File.writeText(dir / Path("src/notes.txt"), "");
    let _ = File.writeText(dir / Path("target/debug/x.ks"), "");
    let _ = File.writeText(dir / Path(".git/y.ks"), "");
    let _ = File.writeText(dir / Path("gen/z.ks"), "");
    let _ = File.writeText(dir / Path(".gitignore"), "gen/\n");
    match Finder(in: dir).matching("**/*.ks").ignoring(rules: "target/").readingIgnoreFiles(named: ".gitignore").files() {
        .Ok(files) => {
            var names = Array[String]();
            for f in files { names.append((f.relative(to: dir) ?? f).string) }
            check("finder \(names)", names == ["src/inner/a.ks", "src/main.ks"], true)
        },
        .Err(e) => print("FAIL finder \(e)\n")
    }
    match Finder(in: dir).includingHidden().maximumDepth(2).files() {
        .Ok(files) => check("finder hidden \(files.count)", files.count == 5, true),
        .Err(e) => print("FAIL finder \(e)\n")
    }
    match Finder(in: dir).matching("[").files() {
        .Ok(_) => print("FAIL bad pattern accepted\n"),
        .Err(e) => print("PASS bad pattern: \(e)\n")
    }
    match Glob("src/**/*.ks") {
        .Ok(g) => match g.paths(in: dir) {
            .Ok(ps) => check("glob paths \(ps.count)", ps.count == 3, true),
            .Err(e) => print("FAIL \(e)\n")
        },
        .Err(e) => print("FAIL \(e)\n")
    }
    check("relative", Path("src/a/b.ks").relative(to: Path("src/")) == .Some(Path("a/b.ks")), true);
    check("relative boundary", Path("srcx/a").relative(to: Path("src")) == .None, true);
    check("relative root", Path("/a/b").relative(to: Path("/")) == .Some(Path("a/b")), true);
    check("relative self", Path("a/b").relative(to: Path("a/b")) == .Some(Path("")), true);
    let _ = Directory.removeAll(dir);
    0
}
