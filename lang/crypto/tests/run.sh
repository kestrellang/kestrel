#!/bin/sh
# Build and run the crypto check programs against the in-repo compiler.
# Each prints one PASS/FAIL line per check; the script fails if any FAILs
# or if a program doesn't build or stops early.
# Usage: lang/crypto/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-crypto-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

check() {
    test="$1"
    if ! "$kestrel" build -O "$opt" "$here/$test.ks" $(find "$pkg/src" -name '*.ks') -o "$out/$test" > "$out/$test.build" 2>&1; then
        echo "$test: did not build"
        cat "$out/$test.build"
        return 1
    fi
    status=0
    "$out/$test" > "$out/$test.log" || status=$?
    pass=$(grep -c '^PASS' "$out/$test.log" || true)
    fail=$(grep -c '^FAIL' "$out/$test.log" || true)
    echo "$test: $pass passed, $fail failed, exit status $status"
    grep -A2 '^FAIL' "$out/$test.log" || true
    [ "$fail" -eq 0 ] && [ "$status" -eq 0 ] && [ "$pass" -gt 0 ]
}

# Four at a time.
failed=0
pids=""
for test in kem mldsa convenience core digests passwords publickey aead modular rsa ec keys hpke; do
    check "$test" &
    pids="$pids $!"
    if [ "$(echo $pids | wc -w)" -eq 4 ]; then
        for pid in $pids; do wait "$pid" || failed=1; done
        pids=""
    fi
done
for pid in $pids; do wait "$pid" || failed=1; done
exit $failed
