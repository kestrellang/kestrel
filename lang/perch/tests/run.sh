#!/bin/sh
# Build and run the perch check programs against the in-repo compiler.
# Each prints one PASS/FAIL line per check; the script fails if any FAILs.
# Usage: lang/perch/tests/run.sh [path/to/kestrel] [test names...]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
[ $# -gt 0 ] && shift
tests="${*:-checks compression}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-perch-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

sources=$(find "$pkg/src" "$pkg/../http/src" "$pkg/../deflate/src" "$pkg/../brotli/src" "$pkg/../quill/src" "$pkg/../quill-json/src" -name '*.ks')
failed=0
for test in $tests; do
    "$kestrel" build "$here/$test.ks" $sources -o "$out/$test"
    "$out/$test" > "$out/$test.log"
    pass=$(grep -c '^PASS' "$out/$test.log" || true)
    fail=$(grep -c 'FAIL' "$out/$test.log" || true)
    echo "$test: $pass passed, $fail failed"
    if [ "$fail" -ne 0 ]; then
        grep 'FAIL' "$out/$test.log"
        failed=1
    fi
done

# Round trip through a real client: serve the compressed app and fetch it
# with curl --compressed, which must see gzip on the wire and get back the
# same page as an uncompressed fetch.
if command -v curl >/dev/null 2>&1 && [ -x "$out/compression" ]; then
    port=$((20000 + $$ % 20000))
    "$out/compression" "$port" > /dev/null &
    server=$!
    trap 'kill $server 2>/dev/null; rm -rf "$out"' EXIT
    tries=0
    until curl -s -o /dev/null "http://127.0.0.1:$port/page" || [ $tries -ge 50 ]; do
        sleep 0.1; tries=$((tries + 1))
    done
    curl -s -H 'Accept-Encoding: identity' "http://127.0.0.1:$port/page" > "$out/identity.html"
    curl -s --compressed -D "$out/headers" "http://127.0.0.1:$port/page" > "$out/compressed.html"
    if grep -qi '^Content-Encoding: gzip' "$out/headers" && cmp -s "$out/identity.html" "$out/compressed.html" && [ -s "$out/identity.html" ]; then
        echo "curl --compressed: 1 passed, 0 failed"
    else
        echo "curl --compressed: 0 passed, 1 failed"
        failed=1
    fi
fi
exit $failed
