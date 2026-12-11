#!/bin/sh
# Build and run the http check programs against the in-repo compiler.
# Each prints one PASS/FAIL line per check; the script fails if any FAILs.
# Usage: lang/http/tests/run.sh [path/to/kestrel]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-http-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

sources=$(find "$pkg/src" "$pkg/../deflate/src" "$pkg/../brotli/src" -name '*.ks')
failed=0
for test in encoding; do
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
exit $failed
