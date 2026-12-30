# semver

[Semantic Versioning 2.0.0](https://semver.org) for Kestrel: parse, compare and
format versions, and match them against version requirements such as `^1.2` or
`>=1.0.0, <2.0.0`. flock uses it for package versions and dependency
requirements.

## Installation

```toml
[dependencies]
semver = { path = "../../lang/semver" }
```

No dependencies beyond the std.

## Usage

```kestrel
import semver.(Version, VersionReq)

let v = try Version.parse("1.4.0-rc.1+build.7");
v.major            // 1
v.isPreRelease     // true
"\(v)"             // "1.4.0-rc.1+build.7"
v < Version(major: 1, minor: 4, patch: 0)   // true: a pre-release sorts first

let req = try VersionReq.parse(">=1.2, <2");
req.matches(try Version.parse("1.9.3"))     // true
req.matches(try Version.parse("2.0.0"))     // false
```

## API

### `Version`

Conforms to `Equatable`, `Hashable`, `Comparable`, `Cloneable`, `Formattable`.

- `var major / minor / patch: UInt64`
- `var preRelease: Array[Identifier]`, `var build: Array[String]`
- `init(major:minor:patch:)`, `init(major:minor:patch:preRelease:build:)`
- `static func parse(text: &StringSlice) -> Version throws SemverError` - strict SemVer
  2.0.0: no leading zeros, no `v` prefix, no surrounding whitespace
- `var isPreRelease: Bool`
- `func nextMajor() / nextMinor() / nextPatch() -> Version`
- `func comparePrecedence(to:) -> Ordering` - the spec's precedence, which ignores
  build metadata
- `compare` / `<` / `==` - precedence, then build metadata as a tie-break, so the
  order is total and agrees with `==` and hashing

### `Identifier`

One pre-release identifier: `.Numeric(UInt64)` or `.Alphanumeric(String)`.
Numeric identifiers compare numerically and sort before alphanumeric ones.

### `VersionReq`

A comma-separated list of comparators; a version must satisfy all of them.

| Requirement | Matches |
| --- | --- |
| `*` | any release |
| `1.2.3`, `=1.2.3` | exactly `1.2.3` (build metadata ignored) |
| `1.2`, `1.2.*`, `1.2.x` | `>=1.2.0, <1.3.0` |
| `>1.2.3`, `>=1.2`, `<2`, `<=1.2.3` | as written; missing parts compare as "any" |
| `~1.2.3` | `>=1.2.3, <1.3.0` (`~1` is `>=1.0.0, <2.0.0`) |
| `^1.2.3` | `>=1.2.3, <2.0.0` |
| `^0.2.3` | `>=0.2.3, <0.3.0` |
| `^0.0.3` | `=0.0.3` |

A bare version is an exact match, as in npm and flock (Cargo reads it as `^`).
Pre-releases are opt-in: `1.3.0-beta.1` only matches if some comparator names
`1.3.0` with a pre-release, so `^1.2` never selects an unstable release.

- `static func parse(text: &StringSlice) -> VersionReq throws SemverError`
- `static var any: VersionReq`, `static func exactly(version:) -> VersionReq`
- `func matches(version:) -> Bool`
- Formats back to its comparators, e.g. `>=1.2.0, <2`

### `SemverError`

`.InvalidVersion(input:reason:)` or `.InvalidRequirement(input:reason:)`, each
holding the whole input and a short reason. Formats as
`invalid version "01.2.3": leading zero in major version`.

## Tests

```sh
lang/semver/tests/run.sh            # uses target/release/kestrel, -O 1
lang/semver/tests/run.sh "" 2       # at -O 2
```
