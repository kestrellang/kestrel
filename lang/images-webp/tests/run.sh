#!/bin/sh
# Builds and runs the WebP fixture checks against the in-repo compiler.
# Prints one PASS/FAIL line per check; fails if any FAIL.
# Usage: lang/images-webp/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-webp-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources="$(find "$pkg/src" "$pkg/../images/src" "$pkg/../deflate/src" -name '*.ks')"

"$kestrel" build -O "$opt" "$here/fixtures.ks" "$here/expected.ks" $sources -o "$out/fixtures"
WEBP_FIXTURES="$here/fixtures" "$out/fixtures" > "$out/fixtures.log"
pass=$(grep -c '^PASS' "$out/fixtures.log" || true)
fail=$(grep -c 'FAIL' "$out/fixtures.log" || true)
echo "fixtures: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep -B1 'FAIL' "$out/fixtures.log" | grep -v '^PASS\|^--'
    exit 1
fi

# Encoding: re-encode the fixtures and synthetic images losslessly, then
# decode them with our decoder and, when Pillow is available, with Pillow.
written="$out/written"
mkdir "$written"
"$kestrel" build -O "$opt" "$here/encode.ks" "$here/expected.ks" $sources -o "$out/encode"
WEBP_FIXTURES="$here/fixtures" WEBP_OUT="$written" "$out/encode" > "$out/encode.log"
pass=$(grep -c '^PASS' "$out/encode.log" || true)
fail=$(grep -c 'FAIL' "$out/encode.log" || true)
echo "encode: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep 'FAIL' "$out/encode.log"
    exit 1
fi
if command -v python3 >/dev/null 2>&1 && python3 -c 'import PIL' 2>/dev/null; then
    python3 -I "$here/check_encoded_with_python.py" "$written" > "$out/python.log" || true
    pass=$(grep -c '^PASS' "$out/python.log" || true)
    fail=$(grep -c 'FAIL' "$out/python.log" || true)
    echo "pillow interop: $pass passed, $fail failed"
    if [ "$fail" -ne 0 ]; then
        grep 'FAIL' "$out/python.log"
        exit 1
    fi
fi
