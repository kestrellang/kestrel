#!/bin/sh
# Build and run the x509 checks against the in-repo compiler.
# Usage: lang/x509/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
lang="$here/../.."
kestrel="${1:-$lang/../target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory (mode 0700): the script runs the binary it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-x509-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

cc -c "$lang/datetime/datetime_shims.c" -o "$out/shims.o"
ar rcs "$out/libdatetime_shims.a" "$out/shims.o"
"$kestrel" build -O "$opt" "$here"/*.ks \
    $(find "$lang/x509/src" "$lang/crypto/src" "$lang/datetime/src" -name '*.ks') \
    -L "$out" -l datetime_shims -o "$out/checks"

status=0
"$out/checks" > "$out/checks.log" || status=$?
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c '^FAIL' "$out/checks.log" || true)
echo "x509: $pass passed, $fail failed, exit status $status"
grep -A2 '^FAIL' "$out/checks.log" || true
[ "$fail" -eq 0 ] && [ "$status" -eq 0 ] && [ "$pass" -gt 0 ]
