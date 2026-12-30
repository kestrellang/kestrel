#!/bin/sh
# Build and run the vecmath checks against the in-repo compiler.
# Prints one PASS/FAIL line per check; the script fails if any FAILs.
# Usage: lang/vecmath/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-vecmath-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

"$kestrel" build -O "$opt" "$here/checks.ks" $(find "$pkg/src" -name '*.ks') -o "$out/checks"
"$out/checks" > "$out/checks.log"
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c 'FAIL' "$out/checks.log" || true)
echo "checks: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep -A2 'FAIL' "$out/checks.log"
    exit 1
fi

# An out-of-range Mat4.at(row:column:) must trap, not clamp.
"$kestrel" build -O "$opt" "$here/trap.ks" $(find "$pkg/src" -name '*.ks') -o "$out/trap"
if "$out/trap" > "$out/trap.log" 2>&1; then
    echo "FAIL at(row:column:) out of range did not trap"
    cat "$out/trap.log"
    exit 1
fi
if ! grep -q 'out of range' "$out/trap.log"; then
    echo "FAIL at(row:column:) trapped without its message"
    cat "$out/trap.log"
    exit 1
fi
echo "trap: at(row:column:) out of range traps"
