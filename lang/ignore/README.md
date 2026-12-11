# ignore

gitignore-style ignore rules and a file finder that honors them. flock uses
it to discover a package's sources. Glob patterns themselves (`Glob`,
`GlobSet`) and the plain recursive walk (`Directory.walk`) are in `std.files`;
this package adds the policy on top.

## Installation

```toml
[dependencies]
ignore = { path = "../../lang/ignore" }
```

No dependencies beyond the std.

## Usage

```kestrel
import ignore.(Ignore, Finder)

// Every .ks file under pkg/, skipping hidden paths, target/ and whatever
// each directory's .gitignore lists.
let sources = try Finder(in: "pkg")
    .matching("**/*.ks")
    .ignoring(rules: "target/")
    .readingIgnoreFiles(named: ".gitignore")
    .files();

// Rules on their own.
var rules = Ignore();
rules.add(rules: "target/\n*.log\n!keep.log");
rules.isIgnored("target/debug/app", isDirectory: false)   // true
rules.isIgnored("logs/keep.log", isDirectory: false)      // false
```

## API

### `Ignore`

A list of gitignore rules. The last matching rule wins.

- `init()`: no rules.
- `mutating add(rules: text, in: base = "")`: adds one rule per line, as if
  read from an ignore file in the directory `base`. Invalid lines are skipped,
  as git does.
- `mutating add(file: Path, in: base = "") -> Result[(), IoError]`: the same
  for a file. A missing file is fine.
- `check(path, isDirectory:) -> Verdict`: `.Ignored`, `.Included` (by a `!`
  rule) or `.Unmatched`, for the path alone.
- `isIgnored(path, isDirectory:) -> Bool`: also true when a parent directory is
  ignored, which a `!` rule can't undo.

Rule syntax follows `.gitignore`. Use `#` for comments, `!` to negate, a
trailing `/` for directories only, and a leading or middle `/` to anchor the
pattern to the rule's directory. Unanchored patterns match at any depth.
`*`, `?`, `[...]` and `**` work as in `std.files.Glob`, and `{` and `}` are
literal.

### `Finder`

Walks a tree depth first, in name order. It skips ignored and hidden
directories without reading them and returns the matching files.

- `Finder(in: root)`
- `.matching(pattern)`: keeps files whose path below the root matches any of
  these globs. With none, it keeps every file.
- `.ignoring(rules:)`: gitignore rules relative to the root.
- `.readingIgnoreFiles(named:)`: reads this file (say `.gitignore`) in every
  directory walked.
- `.includingHidden()`, `.followingLinks()`, `.maximumDepth(n)`.
- `.files() -> Array[Path] throws FindError`, where `FindError` is
  `.Pattern(GlobError)` or `.Io(IoError)`.

## Tests

```sh
lang/ignore/tests/run.sh [path/to/kestrel]
```
