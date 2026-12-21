// test: execution
// stdlib: true

// `Directory.walk`: depth-first, a directory before its contents, depths,
// `skipping(where:)` and `skipDirectory()` pruning, symbolic links reported
// and not followed by default, followed once each with `followingLinks()` so a
// loop ends, and an unreadable root yields one error. `Glob.paths(in:)` walks
// only the pattern's literal prefix. `Path.relative(to:)` inverts `joined`.

module Test

func names(walk: DirectoryWalk, root: Path) -> String {
    var out = Array[String]();
    for item in walk {
        match item {
            .Ok(e) => out.append("\(e.depth):\((e.path.relative(to: root) ?? Path("?")).string)"),
            .Err(_) => out.append("error")
        }
    }
    out.joined(by: " ")
}

@main
func main() -> lang.i64 {
    let dir = match Directory.createTemporary(prefix: "kestrel-walk") { .Ok(d) => d, .Err(_) => return 1 };
    if Directory.createAll(dir / Path("a/b")).isErr { return 2 }
    if Directory.createAll(dir / Path(".hidden")).isErr { return 3 }
    if File.writeText(dir / Path("a/x.ks"), "").isErr { return 4 }
    if File.writeText(dir / Path("a/b/y.ks"), "").isErr { return 5 }
    if File.writeText(dir / Path("top.ks"), "").isErr { return 6 }
    if SymbolicLink.create(at: dir / Path("a/b/up"), to: Path("..")).isErr { return 7 }

    let all = names(Directory.walk(dir).inNameOrder(), dir);
    if all != "0: 1:.hidden 1:a 2:a/b 3:a/b/up 3:a/b/y.ks 2:a/x.ks 1:top.ks" { return 10 }

    let shallow = names(Directory.walk(dir).depths(from: 1, to: 2).inNameOrder().skipping(where: { it.name.starts(with: ".") }), dir);
    if shallow != "1:a 2:a/b 2:a/x.ks 1:top.ks" { return 11 }

    // Following links: `up` is a directory, but `a` was entered already.
    var linked = Directory.walk(dir).followingLinks().inNameOrder().minimumDepth(1);
    var seen = Array[String]();
    while let some item = linked.next() {
        let e = match item { .Ok(e) => e, .Err(_) => return 12 };
        if e.name == "up" and (not e.isDirectory or not e.isSymbolicLink) { return 13 }
        if e.name == ".hidden" { linked.skipDirectory() }
        seen.append(e.name)
    }
    if seen.count != 7 { return 14 }

    var errors = 0;
    for item in Directory.walk(dir / Path("missing")) {
        match item { .Ok(_) => return 15, .Err(e) => if e.kind == .NotFound { errors = errors + 1 } }
    }
    if errors != 1 { return 16 }

    let glob = match Glob("a/**/*.ks") { .Ok(g) => g, .Err(_) => return 20 };
    match glob.paths(in: dir) {
        .Ok(paths) => {
            if paths.count != 2 { return 21 }
            if paths(0) != dir / Path("a/b/y.ks") { return 22 }
        },
        .Err(_) => return 23
    }
    let none = match Glob("nope/*.ks") { .Ok(g) => g, .Err(_) => return 24 };
    match none.paths(in: dir) { .Ok(p) => if not p.isEmpty { return 25 }, .Err(_) => return 26 }

    if Path("src/a/b.ks").relative(to: Path("src/")) != .Some(Path("a/b.ks")) { return 30 }
    if Path("srcx/a").relative(to: Path("src")) != .None { return 31 }
    if Path("/a/b").relative(to: Path("/")) != .Some(Path("a/b")) { return 32 }
    if Path("a/b").relative(to: Path("a/b")) != .Some(Path("")) { return 33 }
    if Path("a").relative(to: Path("")) != .Some(Path("a")) { return 34 }

    if Directory.removeAll(dir).isErr { return 40 }
    0
}
