#!/bin/sh
# Build and run the tui checks against the in-repo compiler.
# Prints one PASS/FAIL line per check; the script fails if any FAILs.
# Usage: lang/tui/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-tui-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

# The C shim, built the way flock builds c-sources.
cc -c -O2 "$pkg/tui_term.c" -o "$out/tui_term.o"
ar rcs "$out/libtui_term.a" "$out/tui_term.o"
"$kestrel" build -O "$opt" "$here/checks.ks" $(find "$pkg/src" "$pkg/../ansi/src" -name '*.ks') \
    -L "$out" -l tui_term -o "$out/checks"
"$out/checks" > "$out/checks.log"
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c 'FAIL' "$out/checks.log" || true)
echo "checks: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep -A2 'FAIL' "$out/checks.log"
    exit 1
fi
