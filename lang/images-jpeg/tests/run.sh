#!/bin/sh
# Builds and runs the JPEG fixture checks against the in-repo compiler.
# Prints one PASS/FAIL line per check; fails if any FAIL.
# Usage: lang/images-jpeg/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-jpeg-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources="$(find "$pkg/src" "$pkg/../images/src" "$pkg/../deflate/src" -name '*.ks')"

"$kestrel" build -O "$opt" "$here/fixtures.ks" "$here/expected.ks" $sources -o "$out/fixtures"
JPEG_FIXTURES="$here/fixtures" "$out/fixtures" > "$out/fixtures.log"
pass=$(grep -c '^PASS' "$out/fixtures.log" || true)
fail=$(grep -c 'FAIL' "$out/fixtures.log" || true)
echo "fixtures: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep -B1 'FAIL' "$out/fixtures.log" | grep -v '^PASS\|^--'
    exit 1
fi

"$kestrel" build -O "$opt" "$here/encode.ks" "$here/encode_expected.ks" $sources -o "$out/encode"
JPEG_ENCODE_FIXTURES="$here/encode" "$out/encode" > "$out/encode.log"
pass=$(grep -c '^PASS' "$out/encode.log" || true)
fail=$(grep -c 'FAIL' "$out/encode.log" || true)
echo "encode: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep 'FAIL' "$out/encode.log"
    exit 1
fi
