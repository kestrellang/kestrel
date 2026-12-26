// test: execution
// stdlib: true

// `Glob` syntax: `*` stops at `/`, `**` spans whole components, `?` takes one
// character (a whole UTF-8 scalar), classes and negated classes, nested `{a,b}`,
// escapes, a leading `./`; plus `literalPrefix`, `maximumComponents`, `GlobSet`
// and the errors for malformed patterns. Each check returns its own exit code.

module Test

func matches(pattern: &StringSlice, text: &StringSlice) -> Bool {
    match Glob(pattern) { .Ok(g) => g.matches(text: text), .Err(_) => false }
}

func rejects(pattern: &StringSlice) -> Bool {
    match Glob(pattern) { .Ok(_) => false, .Err(_) => true }
}

@main
func main() -> lang.i64 {
    if not matches("*.ks", "main.ks") { return 1 }
    if matches("*.ks", "a/main.ks") { return 2 }
    if not matches("**/*.ks", "main.ks") { return 3 }
    if not matches("**/*.ks", "a/b/main.ks") { return 4 }
    if not matches("src/**/*.ks", "src/main.ks") { return 5 }
    if not matches("src/**/*.ks", "src/a/b/main.ks") { return 6 }
    if matches("src/**/*.ks", "srcx/main.ks") { return 7 }
    if not matches("src/**", "src/a/b") { return 8 }
    if matches("src/**", "src") { return 9 }
    if not matches("a/**/b", "a/b") { return 10 }
    if not matches("a/**/b", "a/x/y/b") { return 11 }
    // `**` inside a component is a plain `*`.
    if not matches("a**b", "axxb") { return 12 }
    if matches("a**b", "ax/xb") { return 13 }
    if not matches("?.txt", "é.txt") { return 14 }
    if matches("?.txt", "ab.txt") { return 15 }
    if not matches("[a-c]?", "b1") { return 16 }
    if matches("[!abc].x", "b.x") { return 17 }
    if not matches("[]]", "]") { return 18 }
    if not matches("[a-]", "-") { return 19 }
    if matches("a[/]b", "a/b") { return 20 }
    if not matches("*.{ks,c}", "x.c") { return 21 }
    if matches("*.{ks,c}", "x.h") { return 22 }
    if not matches("{src,lib/{a,b}}/*.ks", "lib/b/x.ks") { return 23 }
    if matches("{src,lib/{a,b}}/*.ks", "lib/c/x.ks") { return 24 }
    if not matches("\\*.ks", "*.ks") { return 25 }
    if matches("\\*.ks", "a.ks") { return 26 }
    if not matches("*", ".hidden") { return 27 }
    if not matches("*.ks", "./main.ks") { return 28 }

    if not rejects("a[b") { return 30 }
    if not rejects("a{b") { return 31 }
    if not rejects("a}b") { return 32 }
    if not rejects("[z-a]") { return 33 }
    if not rejects("ab\\") { return 34 }
    match Glob("a[b") {
        .Ok(_) => return 35,
        .Err(e) => if "\(e)" != "invalid glob \"a[b\": unclosed character class" { return 36 }
    }

    let deep = match Glob("src/lib/**/*.ks") { .Ok(g) => g, .Err(_) => return 40 };
    if deep.literalPrefix != Path("src/lib") { return 41 }
    if deep.maximumComponents != .None { return 42 }
    let shallow = match Glob("src/{a,b/c}/*.ks") { .Ok(g) => g, .Err(_) => return 43 };
    if shallow.literalPrefix != Path("src") { return 44 }
    if shallow.maximumComponents != .Some(4) { return 45 }
    let flat = match Glob("*.ks") { .Ok(g) => g, .Err(_) => return 46 };
    if not flat.literalPrefix.isEmpty { return 47 }

    let globs = match GlobSet(["*.ks", "docs/**"]) { .Ok(s) => s, .Err(_) => return 50 };
    if not globs.matches(text: "x.ks") { return 51 }
    if globs.matchingIndices(Path("docs/a.ks")) != [1] { return 52 }
    if globs.matches(text: "src/x.c") { return 53 }
    0
}
