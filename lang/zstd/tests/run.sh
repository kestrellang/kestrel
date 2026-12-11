#!/bin/sh
# Build and run the zstd checks against the in-repo compiler and the system
# libzstd. Prints pass/fail counts per group; fails if any check fails.
#
# With the zstd command-line tool, also round-trips through it both ways.
# With ZSTD_TESTDATA set to the tests directory of a github.com/facebook/zstd
# checkout, also checks the golden files agree with the zstd tool (both use
# the system libzstd, so they should agree exactly).
# Usage: lang/zstd/tests/run.sh [path/to/kestrel] [-O level, default 2]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
lang="$pkg/.."
kestrel="${1:-$lang/../target/release/kestrel}"
opt="${2:-2}"
# A fresh private directory: the script runs the binaries it builds.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-zstd-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sources=$(find "$pkg/src" "$lang/http/src" "$lang/deflate/src" "$lang/brotli/src" -name '*.ks')

failed=0
"$kestrel" build -O "$opt" "$here/checks.ks" $sources -l zstd -o "$out/checks"
"$out/checks" > "$out/checks.log" || true
pass=$(grep -c '^PASS' "$out/checks.log" || true)
fail=$(grep -c 'FAIL' "$out/checks.log" || true)
echo "checks: $pass passed, $fail failed"
grep 'FAIL' "$out/checks.log" || true
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ] || failed=1

"$kestrel" build -O "$opt" "$here/zstdtool.ks" $sources -l zstd -o "$out/zstdtool"
tool="$out/zstdtool"

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

if command -v zstd > /dev/null; then
    # Inputs: text, binary, incompressible, long-range repeats, empty.
    mkdir "$out/in"
    python3 - "$out/in" << 'PY'
import os, random, sys
d = sys.argv[1]
rng = random.Random(3)
words = [b"alpha ", b"beta ", b"<td>", b"</td>\n", b"\xe2\x82\xac", b"gamma "]
open(d + "/text", "wb").write(b"".join(rng.choice(words) for _ in range(200000)))
open(d + "/binary", "wb").write(bytes(rng.choice([0, 1, 255, rng.randrange(256)]) for _ in range(300000)))
open(d + "/random", "wb").write(os.urandom(200000))
block = os.urandom(1 << 20)
open(d + "/long", "wb").write(block + os.urandom(9 << 20) + block)
open(d + "/empty", "wb").write(b"")
PY
    for input in "$out"/in/*; do
        name=$(basename "$input")
        # The tool compresses; we decode, one-shot and in reads of 1000.
        for flags in "-1" "-3" "-19" "--fast=5" "--long=27 -9" "--no-check -3" "-T2 -3"; do
            zstd -q -f $flags "$input" -o "$out/ref.zst" 2> /dev/null
            for step in "" 1000; do
                if "$tool" d "$out/ref.zst" "$out/ours" $step 2> "$out/error" && cmp -s "$out/ours" "$input"; then ok; else bad "$name zstd $flags, decode ${step:-one-shot}: $(head -1 "$out/error")"; fi
            done
        done
        # Several frames in one stream, one of them from stdin (no content size).
        zstd -q -c -3 "$input" > "$out/multi.zst"
        zstd -q -c -1 < "$input" >> "$out/multi.zst"
        cat "$input" "$input" > "$out/multi"
        if "$tool" d "$out/multi.zst" "$out/ours" 777 2> "$out/error" && cmp -s "$out/ours" "$out/multi"; then ok; else bad "$name two frames: $(head -1 "$out/error")"; fi
        # We compress; the tool decodes.
        for level in 1 3 19; do
            for step in "" 4096; do
                if "$tool" c "$input" "$out/ours.zst" $level $step 2> "$out/error" && zstd -q -d -f "$out/ours.zst" -o "$out/back" && cmp -s "$out/back" "$input"; then ok; else bad "$name level $level ${step:+writes of $step} through zstd -d: $(head -1 "$out/error")"; fi
            done
        done
    done
    # Content-Encoding refuses windows over 8 MiB (RFC 9659); the decoder
    # alone accepts them.
    zstd -q -f --long=27 -9 "$out/in/long" -o "$out/long.zst"
    if "$tool" h "$out/long.zst" "$out/ours" 2> "$out/error"; then bad "content-encoding accepted a 128 MiB window"; else ok; fi
    zstd -q -f -3 "$out/in/text" -o "$out/text.zst"
    if "$tool" h "$out/text.zst" "$out/ours" && cmp -s "$out/ours" "$out/in/text"; then ok; else bad "content-encoding text"; fi
    echo "zstd tool round trips: $pass passed, $fail failed"
    [ "$fail" -eq 0 ] || failed=1
else
    echo "zstd tool round trips: skipped (no zstd command)"
fi

if [ -n "$ZSTD_TESTDATA" ] && command -v zstd > /dev/null; then
    pass=0
    fail=0
    for stream in "$ZSTD_TESTDATA"/golden-decompression/*.zst "$ZSTD_TESTDATA"/golden-decompression-errors/*.zst; do
        name=$(basename "$stream")
        if zstd -q -d -f "$stream" -o "$out/ref" 2> /dev/null; then
            if "$tool" d "$stream" "$out/ours" 2> "$out/error" && cmp -s "$out/ours" "$out/ref"; then ok; else bad "$name: zstd decodes it, we don't: $(head -1 "$out/error")"; fi
        else
            if "$tool" d "$stream" "$out/ours" 2> /dev/null; then bad "$name: zstd refuses it, we don't"; else ok; fi
        fi
    done
    for input in "$ZSTD_TESTDATA"/golden-compression/*; do
        name=$(basename "$input")
        for level in 1 3 19; do
            if "$tool" c "$input" "$out/ours.zst" $level && zstd -q -d -f "$out/ours.zst" -o "$out/back" && cmp -s "$out/back" "$input"; then ok; else bad "$name level $level"; fi
        done
    done
    echo "golden files: $pass passed, $fail failed"
    [ "$fail" -eq 0 ] || failed=1
else
    echo "golden files: skipped (ZSTD_TESTDATA not set, or no zstd command)"
fi

exit $failed
