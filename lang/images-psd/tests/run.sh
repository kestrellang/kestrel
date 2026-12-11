#!/bin/sh
# Builds and runs the PSD checks against the in-repo compiler.
# Usage: lang/images-psd/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-psd-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources="$(find "$pkg/src" "$pkg/../images/src" "$pkg/../deflate/src" -name '*.ks')"

"$kestrel" build -O "$opt" "$here/fixtures.ks" "$here/expected.ks" $sources -o "$out/fixtures"
PSD_FIXTURES="$here/fixtures" "$out/fixtures" > "$out/fixtures.log"
pass=$(grep -c '^PASS' "$out/fixtures.log" || true)
fail=$(grep -c 'FAIL' "$out/fixtures.log" || true)
echo "fixtures: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep 'FAIL' "$out/fixtures.log"
    exit 1
fi
