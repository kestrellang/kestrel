#!/bin/sh
# Build and run the brotli checks against the in-repo compiler. Prints
# pass/fail counts per group; the script fails if any check fails.
#
# With python3 and its `brotli` module, also decodes streams from the
# reference encoder at every quality. With BROTLI_TESTDATA set to the
# tests/testdata directory of a github.com/google/brotli checkout, also
# decodes its reference vectors (*.compressed*).
# Usage: lang/brotli/tests/run.sh [path/to/kestrel] [-O level, default 2]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-2}"
# A fresh private directory: the script runs the binaries it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-brotli-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources=$(find "$pkg/src" -name '*.ks')

failed=0
"$kestrel" build -O "$opt" "$here/checks.ks" "$here/fixtures.ks" $sources -o "$out/checks"
"$out/checks" > "$out/checks.log" || true
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c 'FAIL' "$out/checks.log" || true)
echo "checks: $pass passed, $fail failed"
grep 'FAIL' "$out/checks.log" || true
if [ "$fail" -ne 0 ] || ! grep -q '^DONE' "$out/checks.log"; then failed=1; fi

"$kestrel" build -O "$opt" "$here/brtool.ks" $sources -o "$out/brtool"

# decode <label> <stream> <expected>: one-shot and in 1000-byte reads.
pass=0
fail=0
decode() {
    for step in "" 1000; do
        if "$out/brtool" "$2" "$out/decoded" $step 2> "$out/error" && cmp -s "$out/decoded" "$3"; then
            pass=$((pass + 1))
        else
            fail=$((fail + 1))
            echo "FAIL $1 ${step:+(reads of $step)}: $(head -1 "$out/error")"
        fi
    done
}

if python3 -c 'import brotli' 2> /dev/null; then
    mkdir "$out/interop"
    python3 "$here/interop.py" "$out/interop" > /dev/null
    for stream in "$out"/interop/*.br; do
        decode "$(basename "$stream")" "$stream" "${stream%.br}"
    done
    echo "reference encoder: $pass passed, $fail failed"
    [ "$fail" -eq 0 ] || failed=1
else
    echo "reference encoder: skipped (no python3 brotli module)"
fi

if [ -n "$BROTLI_TESTDATA" ]; then
    pass=0
    fail=0
    for stream in "$BROTLI_TESTDATA"/*.compressed*; do
        decode "$(basename "$stream")" "$stream" "${stream%%.compressed*}"
    done
    echo "reference vectors: $pass passed, $fail failed"
    [ "$fail" -eq 0 ] || failed=1
else
    echo "reference vectors: skipped (BROTLI_TESTDATA not set)"
fi

exit $failed
