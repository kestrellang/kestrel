#!/bin/sh
# Builds and runs the TIFF checks against the in-repo compiler, then (when
# python3 with Pillow and ImageMagick are available) checks other readers
# agree with every file the encoder wrote.
# Usage: lang/images-tiff/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binary it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-tiff-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources="$(find "$pkg/src" "$pkg/../images/src" "$pkg/../deflate/src" -name '*.ks')"

failed=0
report() {
    pass=$(grep -c '^PASS' "$2" || true)
    fail=$(grep -c 'FAIL' "$2" || true)
    echo "$1: $pass passed, $fail failed"
    if [ "$fail" -ne 0 ]; then
        grep 'FAIL' "$2"
        failed=1
    fi
}

mkdir "$out/written"
"$kestrel" build -O "$opt" "$here/fixtures.ks" "$here/expected.ks" $sources -o "$out/fixtures"
TIFF_FIXTURES="$here/fixtures" TIFF_OUT="$out/written" "$out/fixtures" > "$out/fixtures.log"
report fixtures "$out/fixtures.log"

if command -v python3 >/dev/null 2>&1 && python3 -c 'import PIL, numpy' 2>/dev/null && command -v convert >/dev/null 2>&1; then
    python3 -I "$here/check_encoded_with_python.py" "$out/written" > "$out/python.log" || true
    report "other readers" "$out/python.log"
fi
exit $failed
