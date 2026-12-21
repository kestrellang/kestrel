#!/bin/sh
# Build and run the bignum checks against the in-repo compiler: the API
# examples, then the known-answer vectors from gen_vectors.py.
# Usage: lang/bignum/tests/run.sh [path/to/kestrel] [-O level, default 1]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
opt="${2:-1}"
# A fresh private directory: the script runs the binaries it builds, so it
# must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-bignum-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT

"$kestrel" build -O "$opt" "$here/examples.ks" "$pkg"/src/*.ks -o "$out/examples"
"$out/examples"
"$kestrel" build -O "$opt" "$here/vectors.ks" "$pkg"/src/*.ks -o "$out/vectors"
"$out/vectors" "$here/vectors.txt"
