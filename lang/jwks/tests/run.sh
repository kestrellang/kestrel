#!/bin/sh
# Build the jwks checks and run them, also against a local identity provider
# (tests/server.py). Needs python3 and openssl.
# Usage: lang/jwks/tests/run.sh [path/to/kestrel]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
lang="$here/../.."
kestrel="${1:-$lang/../target/release/kestrel}"
# A fresh private directory (mode 0700): the script runs the binary it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-jwks-tests.XXXXXX")"
server=""
cleanup() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    rm -rf "$out"
}
trap cleanup EXIT

sources=""
for package in jwks jwt crypto swoop http deflate brotli quill quill-json; do
    sources="$sources $(find "$lang/$package/src" -name '*.ks')"
done
"$kestrel" build -O 1 "$here/checks.ks" $sources -l ssl -l crypto -o "$out/checks"

python3 "$here/server.py" "$(command -v openssl)" > "$out/server" &
server=$!
while [ ! -s "$out/server" ]; do sleep 0.1; done

"$out/checks" $(cat "$out/server") > "$out/checks.log"
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c '^FAIL' "$out/checks.log" || true)
echo "jwks: $pass passed, $fail failed"
if [ "$fail" -ne 0 ] || [ "$pass" -eq 0 ]; then
    grep -A2 '^FAIL' "$out/checks.log"
    exit 1
fi
