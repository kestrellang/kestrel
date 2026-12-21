#!/bin/sh
# Build swoop's checks and run them against a local Python HTTP server
# (tests/gzip_server.py). Needs python3. Prints one PASS/FAIL line per
# check; the script fails if any FAILs.
# Usage: lang/swoop/tests/run.sh [path/to/kestrel]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-swoop-tests.XXXXXX")"
server=""
cleanup() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    rm -rf "$out"
}
trap cleanup EXIT

sources=$(find "$pkg/src" "$pkg/../http/src" "$pkg/../deflate/src" "$pkg/../brotli/src" "$pkg/../quill/src" "$pkg/../quill-json/src" -name '*.ks')
"$kestrel" build "$here/encoding.ks" $sources -l ssl -l crypto -o "$out/encoding"

python3 "$here/gzip_server.py" > "$out/port" &
server=$!
while [ ! -s "$out/port" ]; do sleep 0.1; done

# The Brotli pages need python's brotli module.
br=""
if python3 -c 'import brotli' 2> /dev/null; then br=br; else echo "brotli pages skipped (no python3 brotli module)"; fi
"$out/encoding" "$(cat "$out/port")" $br > "$out/encoding.log"
pass=$(grep -c '^PASS' "$out/encoding.log" || true)
fail=$(grep -c 'FAIL' "$out/encoding.log" || true)
echo "encoding: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep 'FAIL' "$out/encoding.log"
    exit 1
fi
