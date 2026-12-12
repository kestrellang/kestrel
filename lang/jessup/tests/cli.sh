#!/bin/bash
# End-to-end checks for jessup against a local fake GitHub (fake_github.py)
# serving fake toolchains, in a throwaway HOME.
#
# Usage: lang/jessup/tests/cli.sh [path/to/jessup]
# Needs python3. Toolchains here are shell scripts that print their version.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
jessup="$(cd "$(dirname "${1:-$here/../jessup}")" && pwd)/$(basename "${1:-$here/../jessup}")"
out="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/jessup-cli.XXXXXX")" && pwd -P)"  # -P: macOS /var is a link
server=""
cleanup() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    rm -rf "$out"
}
trap cleanup EXIT
export HOME="$out/home" NO_COLOR=1
unset JESSUP_HOME KESTREL_TOOLCHAIN GITHUB_TOKEN
mkdir -p "$HOME"
export PATH="$HOME/.jessup/bin:$PATH"

passed=0
failed=0
check() { # name, condition result (0 = pass), detail
    if [ "$2" -eq 0 ]; then passed=$((passed + 1)); echo "PASS $1"; else failed=$((failed + 1)); echo "FAIL $1"; [ -n "${3:-}" ] && echo "$3" | sed 's/^/    /'; fi
}
contains() { # name, haystack, needle
    case "$2" in *"$3"*) check "$1" 0 ;; *) check "$1" 1 "expected to contain: $3
got: $2" ;; esac
}
lacks() {
    case "$2" in *"$3"*) check "$1" 1 "expected not to contain: $3
got: $2" ;; *) check "$1" 0 ;; esac
}
code_is() { # name, expected, actual, [output]
    [ "$2" = "$3" ]; check "$1" $? "expected exit $2, got $3
${4:-}"
}

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target=aarch64-apple-darwin ;;
    Darwin-x86_64) target=x86_64-apple-darwin ;;
    Linux-aarch64) target=aarch64-unknown-linux ;;
    *) target=x86_64-unknown-linux ;;
esac

# release <tag> <published> <version label>: a release with a fake toolchain.
releases="$out/releases"
release() {
    local dir="$releases/$1" stage="$out/stage/kestrel-$target"
    rm -rf "$dir" "$out/stage"; mkdir -p "$dir" "$stage/bin" "$stage/lib/std"
    echo "$2" > "$dir/published"
    for tool in kestrel flock; do
        printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "%s %s"; exit 0; fi\necho "%s %s args=$* tc=$KESTREL_TOOLCHAIN"\n' "$tool" "$3" "$tool" "$3" > "$stage/bin/$tool"
        chmod 755 "$stage/bin/$tool"
    done
    echo "module core" > "$stage/lib/std/core.ks"
    tar czf "$dir/kestrel-$target.tar.gz" -C "$out/stage" "kestrel-$target"
}
release v0.15.0 2026-11-01T00:00:00Z 0.15.0
release v0.16.0 2026-12-01T00:00:00Z 0.16.0
release nightly 2026-12-09T05:00:00Z nightly-1209
# The jessup binary itself, for self update.
mkdir -p "$out/stage/jessup-$target" && cp "$jessup" "$out/stage/jessup-$target/jessup"
tar czf "$releases/v0.16.0/jessup-$target.tar.gz" -C "$out/stage" "jessup-$target"

python3 "$here/fake_github.py" "$releases" > "$out/port" &
server=$!
while [ ! -s "$out/port" ]; do sleep 0.1; done
export JESSUP_GITHUB_API="http://127.0.0.1:$(cat "$out/port")/releases"
tc="$HOME/.jessup/toolchains"

# --- basics -----------------------------------------------------------------
o=$("$jessup" --version 2>&1); contains "--version" "$o" "0.3.0"
o=$("$jessup" list 2>&1); contains "list when empty" "$o" "no toolchains installed"
o=$("$jessup" frobnicate 2>&1); code_is "unknown command exits 2" 2 $? "$o"
o=$("$jessup" completions bash 2>&1); contains "bash completions" "$o" "jessup"

# --- install ----------------------------------------------------------------
o=$("$jessup" install 2>&1); code_is "install (preview)" 0 $? "$o"
contains "install downloads" "$o" "Downloading preview-0.16.0"
contains "install verifies the digest" "$o" "verified"
contains "first install becomes the default" "$o" "Default preview-0.16.0"
contains "first install prints integrations" "$o" "optional integrations"
[ -x "$tc/preview-0.16.0/bin/kestrel" ] && [ -d "$tc/preview-0.16.0/lib/std" ]; check "unpacked without the top-level directory" $?
grep -q 'digest = "sha256:' "$tc/preview-0.16.0/.jessup.toml"; check "install records the digest" $?
o=$("$jessup" install preview 2>&1); contains "reinstall is a no-op" "$o" "already installed"
o=$("$jessup" install nightly 2>&1); contains "nightly is named by its date" "$o" "nightly-2026-12-09"
lacks "a second install keeps the default" "$o" "Default"
o=$("$jessup" install 0.15.0 2>&1); code_is "install a version" 0 $? "$o"
[ -d "$tc/0.15.0" ]; check "a version installs under its number" $?
o=$("$jessup" install 9.9.9 2>&1); code_is "install a missing version fails" 1 $? "$o"
contains "missing version says so" "$o" "not found"

# Digests: a wrong one is refused and leaves nothing behind; none is a warning.
release v0.14.0 2026-10-01T00:00:00Z 0.14.0
touch "$releases/v0.14.0/kestrel-$target.tar.gz.bad-digest"
o=$("$jessup" install 0.14.0 2>&1); code_is "bad digest fails" 1 $? "$o"
contains "bad digest is reported" "$o" "digest mismatch"
[ ! -e "$tc/0.14.0" ] && [ -z "$(ls -A "$tc" | grep '^\.')" ]; check "bad digest leaves nothing behind" $? "$(ls -A "$tc")"
mv "$releases/v0.14.0/kestrel-$target.tar.gz.bad-digest" "$releases/v0.14.0/kestrel-$target.tar.gz.no-digest"
o=$("$jessup" install 0.14.0 2>&1); contains "no digest warns" "$o" "could not be verified"
"$jessup" remove 0.14.0 > /dev/null 2>&1

# --- list and show ----------------------------------------------------------
o=$("$jessup" list 2>&1)
contains "list has headings" "$o" "TOOLCHAIN"
contains "list marks the default" "$o" "*  preview-0.16.0"
first=$(echo "$o" | sed -n 2p); contains "list puts preview first" "$first" "preview-0.16.0"
last=$(echo "$o" | tail -1); contains "list puts versions last" "$last" "0.15.0"
contains "list shows the install date" "$o" "$(date +%Y-)"
o=$("$jessup" show 2>&1); contains "show names the toolchain" "$o" "preview-0.16.0"
contains "show says why" "$o" "the default"
contains "show runs the compiler" "$o" "kestrel 0.16.0"

# --- links, self update and proxies ------------------------------------------
[ "$(readlink "$HOME/.jessup/bin/kestrel")" = "$tc/preview-0.16.0/bin/kestrel" ]; check "without jessup in bin, links are direct" $? "$(readlink "$HOME/.jessup/bin/kestrel")"
o=$("$jessup" self update 2>&1); code_is "self update" 0 $? "$o"
[ -x "$HOME/.jessup/bin/jessup" ]; check "self update installs jessup into bin" $?
[ "$(readlink "$HOME/.jessup/bin/kestrel")" = "jessup" ]; check "self update turns links into proxies" $? "$(readlink "$HOME/.jessup/bin/kestrel")"
o=$("$jessup" self update 2>&1); contains "self update twice is a no-op" "$o" "up to date"
o=$(kestrel --version 2>&1); contains "proxy runs the default" "$o" "kestrel 0.16.0"
o=$(kestrel build x 2>&1); contains "proxy passes arguments and KESTREL_TOOLCHAIN" "$o" "args=build x tc=preview-0.16.0"
o=$(flock --version 2>&1); contains "flock is proxied too" "$o" "flock 0.16.0"
o=$(kestrel +nightly --version 2>&1); contains "+toolchain overrides" "$o" "kestrel nightly-1209"

mkdir -p "$out/pinned/deep/er" "$out/manifest" "$out/missing"
echo "nightly" > "$out/pinned/.kestrel-toolchain"
o=$(cd "$out/pinned/deep/er" && kestrel --version 2>&1); contains "a pin file applies below it" "$o" "kestrel nightly-1209"
o=$(cd "$out/pinned/deep/er" && "$jessup" show 2>&1); contains "show names the pin file" "$o" "$out/pinned/.kestrel-toolchain"
printf '[package]\nname = "x"\nversion = "0.1.0"\ntoolchain = "0.15.0"\n' > "$out/manifest/flock.toml"
o=$(cd "$out/manifest" && kestrel --version 2>&1); contains "flock.toml toolchain pins" "$o" "kestrel 0.15.0"
o=$(cd "$out/pinned" && KESTREL_TOOLCHAIN=0.15.0 kestrel --version 2>&1); contains "KESTREL_TOOLCHAIN beats a pin" "$o" "kestrel 0.15.0"
echo "beta" > "$out/missing/.kestrel-toolchain"
o=$(cd "$out/missing" && kestrel --version 2>&1); code_is "an uninstalled pin fails" 1 $? "$o"
contains "an uninstalled pin says how to fix it" "$o" "jessup install beta"
o=$("$jessup" which flock 2>&1); contains "which" "$o" "$tc/preview-0.16.0/bin/flock"

# --- run --------------------------------------------------------------------
o=$("$jessup" run nightly -- kestrel --version 2>&1); contains "run uses the toolchain" "$o" "kestrel nightly-1209"
o=$("$jessup" run nightly -- sh -c 'kestrel --version' 2>&1); contains "run puts the toolchain on PATH" "$o" "kestrel nightly-1209"
"$jessup" run nightly -- sh -c 'exit 7' > /dev/null 2>&1; code_is "run passes the exit code through" 7 $?
o=$("$jessup" run beta -- kestrel 2>&1); code_is "run with a missing toolchain fails" 1 $? "$o"

# --- update -----------------------------------------------------------------
release nightly 2026-12-10T05:00:00Z nightly-1210
o=$("$jessup" update 2>&1); code_is "update" 0 $? "$o"
contains "update installs the new nightly" "$o" "Updated nightly 2026-12-09 -> 2026-12-10"
contains "update skips an unchanged channel" "$o" "Unchanged preview"
[ ! -e "$tc/nightly-2026-12-09" ] && [ -d "$tc/nightly-2026-12-10" ]; check "update replaces the old nightly" $? "$(ls "$tc")"
o=$("$jessup" update 2>&1); contains "a second update changes nothing" "$o" "Unchanged nightly"
# Republished on the same day: same name, new bytes.
release nightly 2026-12-10T05:00:00Z nightly-1210b
o=$("$jessup" update 2>&1); contains "a same-day republish updates" "$o" "Updated nightly"
o=$(kestrel +nightly --version 2>&1); contains "the republished nightly is in place" "$o" "kestrel nightly-1210b"
"$jessup" default nightly > /dev/null 2>&1
release nightly 2026-12-11T05:00:00Z nightly-1211
o=$("$jessup" update --keep 2>&1)
[ -d "$tc/nightly-2026-12-10" ] && [ -d "$tc/nightly-2026-12-11" ]; check "update --keep keeps the old one" $? "$(ls "$tc")"
grep -q 'nightly-2026-12-11' "$HOME/.jessup/config.toml"; check "update moves the default along" $?
"$jessup" remove nightly-2026-12-10 > /dev/null 2>&1

# --- default and remove -----------------------------------------------------
o=$("$jessup" default 2>&1 < /dev/null); code_is "default with no name needs a terminal" 1 $? "$o"
o=$("$jessup" default preview 2>&1); contains "default by channel" "$o" "Default preview-0.16.0"
o=$("$jessup" default nope 2>&1); code_is "default of a missing toolchain fails" 1 $? "$o"
o=$("$jessup" remove preview 2>&1 < /dev/null); code_is "removing the default needs -y" 1 $? "$o"
contains "removing the default says so" "$o" "pass -y"
o=$("$jessup" remove preview -y 2>&1); code_is "remove -y" 0 $? "$o"
[ ! -e "$tc/preview-0.16.0" ]; check "remove deletes the toolchain" $?
contains "removing the default warns" "$o" "no default toolchain"
o=$(kestrel --version 2>&1); code_is "with no default, the proxy fails" 1 $? "$o"
"$jessup" default nightly > /dev/null 2>&1

# --- doctor -----------------------------------------------------------------
o=$(cd "$out" && "$jessup" doctor 2>&1); code_is "doctor passes" 0 $? "$o"
contains "doctor checks PATH" "$o" "is on PATH"
contains "doctor checks the compiler here" "$o" "here: nightly-2026-12-11"
o=$(cd "$out" && PATH=/usr/bin:/bin "$jessup" doctor 2>&1); code_is "doctor fails without PATH" 1 $? "$o"
contains "doctor says how to fix PATH" "$o" "export PATH"

# A project's `kestrel` requirement against the toolchain it pins.
mkdir -p "$out/req"
printf '[package]\nname = "req"\nversion = "0.1.0"\ntoolchain = "0.15.0"\nkestrel = ">=0.16"\n' > "$out/req/flock.toml"
o=$(cd "$out/req" && "$jessup" doctor 2>&1); code_is "doctor fails when the pin is too old" 1 $? "$o"
contains "doctor names the requirement" "$o" "needs kestrel >=0.16"
printf '[package]\nname = "req"\nversion = "0.1.0"\ntoolchain = "0.15.0"\nkestrel = ">=0.15"\n' > "$out/req/flock.toml"
o=$(cd "$out/req" && "$jessup" doctor 2>&1); contains "doctor passes a met requirement" "$o" "meets kestrel >=0.15"

echo "jessup cli: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
