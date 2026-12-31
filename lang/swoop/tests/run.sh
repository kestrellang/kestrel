#!/bin/sh
# Build swoop's checks and run them against local Python servers
# (tests/gzip_server.py, tests/tls_server.py). Needs python3 and openssl. Prints one PASS/FAIL line per
# check; the script fails if any FAILs.
# Usage: lang/swoop/tests/run.sh [path/to/kestrel]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-swoop-tests.XXXXXX")"
server=""
cleanup() {
    for pid in $server; do kill "$pid" 2>/dev/null; done
    rm -rf "$out"
}
trap cleanup EXIT

sources=$(find "$pkg/src" "$pkg/../http/src" "$pkg/../deflate/src" "$pkg/../brotli/src" "$pkg/../quill/src" "$pkg/../quill-json/src" -name '*.ks')
"$kestrel" build "$here/encoding.ks" $sources -l ssl -l crypto -o "$out/encoding"

python3 "$here/gzip_server.py" > "$out/port" &
server=$!
while [ ! -s "$out/port" ]; do sleep 0.1; done

# The Brotli pages need python's brotli module.
br=""
if python3 -c 'import brotli' 2> /dev/null; then br=br; else echo "brotli pages skipped (no python3 brotli module)"; fi
"$out/encoding" "$(cat "$out/port")" $br > "$out/encoding.log"
pass=$(grep -c '^PASS' "$out/encoding.log" || true)
fail=$(grep -c 'FAIL' "$out/encoding.log" || true)
echo "encoding: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    grep 'FAIL' "$out/encoding.log"
    exit 1
fi

"$kestrel" build "$here/tls.ks" $sources -l ssl -l crypto -o "$out/tls"
certificate() {
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" -addext "subjectAltName=$2" \
        -keyout "$out/$1.key" -out "$out/$1.pem" 2> /dev/null
}
certificate here "DNS:localhost,IP:127.0.0.1"
certificate elsewhere "DNS:elsewhere.example"
cat "$out/here.pem" "$out/elsewhere.pem" > "$out/authorities.pem"
python3 "$here/tls_server.py" "$out/here.pem" "$out/here.key" "$out/elsewhere.pem" "$out/elsewhere.key" > "$out/ports" &
server="$server $!"
while [ ! -s "$out/ports" ]; do sleep 0.1; done
SSL_CERT_FILE="$out/authorities.pem" "$out/tls" $(cat "$out/ports") > "$out/tls.log"
pass=$(grep -c '^PASS' "$out/tls.log" || true)
fail=$(grep -c 'FAIL' "$out/tls.log" || true)
echo "tls: $pass passed, $fail failed"
if [ "$fail" -ne 0 ] || [ "$pass" -ne 4 ]; then
    cat "$out/tls.log"
    exit 1
fi
