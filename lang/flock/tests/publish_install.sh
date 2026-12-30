#!/bin/sh
# Publishes a package to a local fake registry (tests/fake_registry.py) and
# builds a project that depends on it, with no tar or gzip binary on PATH:
# flock must pack and unpack .tar.gz archives itself. The package depends on
# a sibling by path, which must go out as a registry dependency.
#
# Usage: lang/flock/tests/publish_install.sh [path/to/flock]
# Needs python3, curl and a built compiler at target/release/kestrel.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/../../.."
flock="${1:-$here/../flock}"
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-flock-tests.XXXXXX")"
server=""
cleanup() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    rm -rf "$out"
}
trap cleanup EXIT

# A PATH with every tool except tar, bsdtar and gzip.
mkdir "$out/bin"
for dir in /usr/local/bin /usr/bin /bin; do
    for tool in "$dir"/*; do
        name=$(basename "$tool")
        case "$name" in tar|bsdtar|gzip|gunzip|zcat) continue ;; esac
        [ -e "$out/bin/$name" ] || [ -L "$out/bin/$name" ] || ln -s "$tool" "$out/bin/$name"
    done
done
ln -s "$repo/target/release/kestrel" "$out/bin/kestrel"
export PATH="$out/bin"
export HOME="$out/home"
mkdir -p "$HOME/.flock"
if command -v tar > /dev/null 2>&1; then echo "FAIL tar still on PATH"; exit 1; fi

python3 "$here/fake_registry.py" > "$out/port" &
server=$!
while [ ! -s "$out/port" ]; do sleep 0.1; done
registry="http://127.0.0.1:$(cat "$out/port")"
printf '[registry]\nurl = "%s"\n' "$registry" > "$HOME/.flock/config.toml"
echo "test-token" > "$HOME/.flock/credentials"

# A sibling the library depends on by path, as packages in lang/ do.
base="$out/base"
mkdir -p "$base/src"
cat > "$base/flock.toml" <<TOML
[package]
name = "base"
version = "0.2.0"
org = "testers"
TOML
cat > "$base/src/base.ks" <<KS
module base
public func registry() -> String { "the registry" }
KS

# The published library, with a nested source file and a long path.
lib="$out/greet"
mkdir -p "$lib/src/nested/a-rather-long-directory-name-to-push-past-one-hundred-bytes-of-path"
cat > "$lib/flock.toml" <<TOML
[package]
name = "greet"
version = "0.1.0"
org = "testers"

[dependencies]
base = { path = "../base" }
TOML
cat > "$lib/src/greet.ks" <<KS
module greet
import base.(registry)
public func greeting() -> String { "hello from \\(registry())" }
KS
cat > "$lib/src/nested/a-rather-long-directory-name-to-push-past-one-hundred-bytes-of-path/extra.ks" <<KS
module greet
public func extra() -> Int64 { 42 }
KS
# Publishing before the sibling is in the registry is refused.
if (cd "$lib" && "$flock" publish -y) > "$out/early.log" 2>&1; then
    cat "$out/early.log"; echo "FAIL published before its path dependency"; exit 1
fi
grep -q "testers/base ^0.2.0 isn't in store" "$out/early.log" || { cat "$out/early.log"; echo "FAIL wrong error publishing early"; exit 1; }
(cd "$base" && "$flock" publish -y) > "$out/publish-base.log" 2>&1 || { cat "$out/publish-base.log"; echo "FAIL publish base"; exit 1; }
(cd "$lib" && "$flock" publish -y) > "$out/publish.log" 2>&1 || { cat "$out/publish.log"; echo "FAIL publish"; exit 1; }
grep -q 'path = "../base"' "$lib/flock.toml" || { echo "FAIL publishing changed the flock.toml on disk"; exit 1; }

# A project that depends on it through the registry.
app="$out/app"
mkdir -p "$app/src"
cat > "$app/flock.toml" <<TOML
[package]
name = "app"
version = "0.1.0"

[dependencies]
"testers/greet" = "0.1.0"
TOML
cat > "$app/src/main.ks" <<KS
module app
import greet.(greeting, extra)
@main
func main() -> Int64 {
    println(greeting());
    println(extra());
    0
}
KS
(cd "$app" && "$flock" build) > "$out/build.log" 2>&1 || { cat "$out/build.log"; echo "FAIL build against registry"; exit 1; }
# The package must have come through the registry: archive unpacked in the cache.
cached=$(find "$HOME" -path '*greet*' -name extra.ks | head -1)
if [ -z "$cached" ]; then echo "FAIL package not unpacked into the cache"; exit 1; fi
# Its manifest names the sibling in the registry, not by path.
manifest=$(find "$HOME" -path '*greet*' -name flock.toml | head -1)
grep -q '"testers/base" = "^0.2.0"' "$manifest" || { cat "$manifest"; echo "FAIL path dependency not rewritten"; exit 1; }
if grep -q 'path =' "$manifest"; then cat "$manifest"; echo "FAIL path dependency published"; exit 1; fi
result="$("$app/app")"
expected="hello from the registry
42"
if [ "$result" = "$expected" ]; then
    echo "publish/install without tar: 1 passed, 0 failed"
else
    echo "FAIL app printed: $result"
    exit 1
fi
