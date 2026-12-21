#!/bin/sh
# Build and run the encoding check programs against the in-repo compiler.
# Each prints one PASS/FAIL line per check; the script fails if any FAILs.
# When cargo and python3 are available, also runs the differential test
# against encoding_rs (Firefox's WHATWG decoder) on random input.
# Usage: lang/encoding/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-encoding-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

failed=0
report() {
    pass=$(grep -c '^PASS' "$2" || true)
    fail=$(grep -c 'FAIL' "$2" || true)
    echo "$1: $pass passed, $fail failed"
    if [ "$fail" -ne 0 ]; then
        grep -A2 'FAIL' "$2"
        failed=1
    fi
}

src=$(find "$pkg/src" -name '*.ks')

"$kestrel" build -O "$opt" "$here/binary.ks" "$here/support.ks" $src -o "$out/binary"
"$out/binary" > "$out/binary.log"
report binary "$out/binary.log"

"$kestrel" build -O "$opt" "$here/charsets.ks" "$here/support.ks" "$here/fixtures.ks" $src -o "$out/charsets"
"$out/charsets" > "$out/charsets.log"
report charsets "$out/charsets.log"

if command -v cargo >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    "$kestrel" build -O "$opt" "$here/differential.ks" $src -o "$out/differential"
    CARGO_TARGET_DIR="$out/reference" cargo build --release --quiet --manifest-path "$here/reference/Cargo.toml"
    python3 "$here/differential.py" "$out/differential" "$out/reference/release/encoding-reference" > "$out/differential.log"
    report "differential vs encoding_rs" "$out/differential.log"
fi
exit $failed
