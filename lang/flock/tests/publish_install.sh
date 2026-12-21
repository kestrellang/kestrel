#!/bin/sh
# Publishes a package to a local fake registry (tests/fake_registry.py) and
# builds a project that depends on it, with no tar or gzip binary on PATH:
# flock must pack and unpack .tar.gz archives itself.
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

# The published library, with a nested source file and a long path.
lib="$out/greet"
mkdir -p "$lib/src/nested/a-rather-long-directory-name-to-push-past-one-hundred-bytes-of-path"
cat > "$lib/flock.toml" <<TOML
[package]
name = "greet"
version = "0.1.0"
org = "testers"
TOML
cat > "$lib/src/greet.ks" <<KS
module greet
public func greeting() -> String { "hello from the registry" }
KS
cat > "$lib/src/nested/a-rather-long-directory-name-to-push-past-one-hundred-bytes-of-path/extra.ks" <<KS
module greet
public func extra() -> Int64 { 42 }
KS
(cd "$lib" && "$flock" publish) > "$out/publish.log" 2>&1 || { cat "$out/publish.log"; echo "FAIL publish"; exit 1; }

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
result="$("$app/app")"
expected="hello from the registry
42"
if [ "$result" = "$expected" ]; then
    echo "publish/install without tar: 1 passed, 0 failed"
else
    echo "FAIL app printed: $result"
    exit 1
fi
