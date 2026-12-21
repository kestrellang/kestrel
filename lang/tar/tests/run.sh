#!/bin/sh
# Build and run the tar checks against the in-repo compiler.
#
# - checks.ks: in-memory round trips and malformed archives.
# - Interop: a fixture tree (make_tree.py) is archived by GNU tar (gnu and
#   posix formats) and, when installed, bsdtar (pax and gnutar formats),
#   plus a GNU .tar.gz. tartool extracts each, and the result must match
#   the tree byte for byte, links and modes included. Then tartool packs
#   the tree (plain and .tar.gz) and system tar must extract the same tree.
# - Safety: archives from make_evil.py must all be refused, with nothing
#   written outside the target directory.
#
# Needs python3. Usage: lang/tar/tests/run.sh [path/to/kestrel]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/.."
repo="$pkg/../.."
kestrel="${1:-$repo/target/release/kestrel}"
# A fresh private directory (mode 0700): the script runs the binaries it
# builds, so it must not reuse a predictable path someone else could plant.
out="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-tar-tests.XXXXXX")"
trap 'rm -rf "$out"' EXIT
export LC_ALL=C.UTF-8

failed=0
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $1"; failed=1; }

"$kestrel" build "$here/checks.ks" $(find "$pkg/src" -name '*.ks') -o "$out/checks"
"$out/checks" > "$out/checks.log"
echo "checks: $(grep -c '^PASS' "$out/checks.log" || true) passed, $(grep -c 'FAIL' "$out/checks.log" || true) failed"
if grep -q FAIL "$out/checks.log"; then grep FAIL "$out/checks.log"; failed=1; fi

"$kestrel" build "$here/tartool.ks" $(find "$pkg/src" "$pkg/../deflate/src" -name '*.ks') -o "$out/tartool"
tool="$out/tartool"
python3 "$here/make_tree.py" "$out/tree"

# Lists type, mode and path of everything under $1, for comparing trees.
modes() { (cd "$1" && find . -printf '%y %m %p\n' | sort); }
same_tree() { diff -r --no-dereference "$out/tree" "$1" > /dev/null && [ "$(modes "$out/tree")" = "$(modes "$1")" ]; }

mkdir "$out/archives"
tar --format=gnu -cf "$out/archives/gnu.tar" -C "$out/tree" .
tar --format=posix -cf "$out/archives/gnu-posix.tar" -C "$out/tree" .
tar -czf "$out/archives/gnu.tar.gz" -C "$out/tree" .
if command -v bsdtar > /dev/null 2>&1; then
    bsdtar -cf "$out/archives/bsd.tar" -C "$out/tree" .
    bsdtar --format=gnutar -cf "$out/archives/bsd-gnutar.tar" -C "$out/tree" .
fi
for archive in "$out"/archives/*; do
    name=$(basename "$archive")
    if "$tool" extract "$archive" "$out/read-$name" > /dev/null && same_tree "$out/read-$name"; then ok; else bad "read $name"; fi
done

"$tool" create "$out/tree" "$out/ours.tar" > /dev/null
"$tool" create "$out/tree" "$out/ours.tar.gz" > /dev/null
extract_with() {
    dir="$out/write-$1"
    mkdir "$dir"
    shift
    "$@" -C "$dir" 2> /dev/null && same_tree "$dir"
}
if extract_with gnu tar -xf "$out/ours.tar"; then ok; else bad "GNU tar extracts ours.tar"; fi
if extract_with gnu-gz tar -xzf "$out/ours.tar.gz"; then ok; else bad "GNU tar extracts ours.tar.gz"; fi
if command -v bsdtar > /dev/null 2>&1; then
    if extract_with bsd bsdtar -xf "$out/ours.tar"; then ok; else bad "bsdtar extracts ours.tar"; fi
    if extract_with bsd-gz bsdtar -xf "$out/ours.tar.gz"; then ok; else bad "bsdtar extracts ours.tar.gz"; fi
fi
echo "interop: $pass passed, $fail failed"

pass=0
fail=0
python3 "$here/make_evil.py" "$out/evil"
for archive in "$out"/evil/*.tar; do
    name=$(basename "$archive" .tar)
    if "$tool" extract "$archive" "$out/unsafe-$name/inside" > "$out/unsafe-$name.log"; then
        bad "unsafe $name was extracted"
    elif grep -q 'refusing unsafe path' "$out/unsafe-$name.log"; then ok; else bad "unsafe $name: $(cat "$out/unsafe-$name.log")"; fi
done
if [ -n "$(find "$out" -name 'escaped*' -print -quit)" ]; then bad "a file escaped"; else ok; fi
echo "safety: $pass passed, $fail failed"
exit $failed
