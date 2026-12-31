#!/bin/bash
# End-to-end checks for flock's commands against a local fake registry
# (fake_registry.py) and a directory store, in a throwaway HOME.
#
# Usage: lang/flock/tests/cli.sh [path/to/flock]
# Needs python3 and a built compiler at target/release/kestrel.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/../../.."
flock="$(cd "$(dirname "${1:-$here/../flock}")" && pwd)/$(basename "${1:-$here/../flock}")"
out="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/kestrel-flock-cli.XXXXXX")" && pwd -P)"  # -P: macOS /var is a link
server=""
cleanup() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    rm -rf "$out"
}
trap cleanup EXIT
export HOME="$out/home" KESTREL="$repo/target/release/kestrel" NO_COLOR=1
mkdir -p "$HOME/.flock"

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

python3 "$here/fake_registry.py" > "$out/port" &
server=$!
while [ ! -s "$out/port" ]; do sleep 0.1; done
registry="http://127.0.0.1:$(cat "$out/port")"
printf '[registry]\nurl = "%s"\n' "$registry" > "$HOME/.flock/config.toml"
echo "test-token" > "$HOME/.flock/credentials"

# A library published in two versions.
publish_lib() { # version, body
    local dir="$out/greet-$1"
    mkdir -p "$dir/src"
    printf '[package]\nname = "greet"\nversion = "%s"\norg = "testers"\ndescription = "Friendly greetings"\n' "$1" > "$dir/flock.toml"
    printf 'module greet\npublic func greeting() -> String { "%s" }\n' "$2" > "$dir/src/greet.ks"
    (cd "$dir" && "$flock" publish -y) > "$out/publish-$1.log" 2>&1
}
publish_lib 0.1.0 "hello 0.1"
check "publish 0.1.0" $? "$(cat "$out/publish-0.1.0.log")"
publish_lib 0.1.1 "hello 0.1.1"
check "publish 0.1.1" $?

# --- new, add, lock -------------------------------------------------------
cd "$out"
"$flock" new app -y > /dev/null 2>&1
cd app
cat > src/main.ks <<'KS'
module app.main
import greet.(greeting)
@main
func main() -> Int64 {
    println(greeting());
    let args = Process.arguments();
    if args.count > 1 { println(args(1)); }
    3
}
KS
# A comment the edits must keep.
sed -i.bak 's/^\[dependencies\]$/# keep this comment\n[dependencies]/' flock.toml && rm -f flock.toml.bak
add_log="$("$flock" add testers/greet@~0.1.0 2>&1)"
check "add exits 0" $? "$add_log"
manifest="$(cat flock.toml)"
contains "add writes the requirement" "$manifest" '"testers/greet" = "~0.1.0"'
contains "add keeps comments" "$manifest" "# keep this comment"
lock="$(cat flock.lock 2>/dev/null)"
contains "lock records the version" "$lock" 'version = "0.1.1"'
contains "lock records the store" "$lock" 'store = "default"'
contains "lock records the checksum" "$lock" 'checksum = "sha256:'

# --- run: arguments and exit code ----------------------------------------
run_out="$("$flock" run -- passed-through 2>/dev/null)"
code=$?
contains "run prints dependency output" "$run_out" "hello 0.1.1"
contains "run passes arguments" "$run_out" "passed-through"
check "run returns the program's exit code" "$([ $code -eq 3 ]; echo $?)" "exit was $code"

# --- the lock pins: a newer compatible release isn't picked up ------------
publish_lib 0.1.2 "hello 0.1.2"
"$flock" build > /dev/null 2>&1
contains "build keeps the locked version" "$(cat flock.lock)" 'version = "0.1.1"'
offline_log="$("$flock" build --offline 2>&1)"
check "offline build from the lock and cache" $? "$offline_log"

# --- outdated, update, tree -----------------------------------------------
outdated="$("$flock" outdated 2>&1)"
contains "outdated shows the newer version" "$outdated" "0.1.2"
update_log="$("$flock" update 2>&1)"
contains "update reports the change" "$update_log" "0.1.1 -> 0.1.2"
contains "update rewrites the lock" "$(cat flock.lock)" 'version = "0.1.2"'
tree="$("$flock" tree 2>&1)"
contains "tree lists the dependency" "$tree" "testers/greet v0.1.2"

# --- checksums: a changed archive is refused ------------------------------
curl -s -X POST "$registry/test/tamper/testers/greet/0.1.2" > /dev/null
"$flock" cache clean > /dev/null 2>&1
tamper_log="$("$flock" build 2>&1)"
code=$?
check "tampered archive fails the build" "$([ $code -ne 0 ]; echo $?)"
contains "tampered archive is a checksum mismatch" "$tamper_log" "checksum mismatch"

# --- conflicts --------------------------------------------------------------
"$flock" remove testers/greet > /dev/null 2>&1
lacks "remove drops the dependency" "$(cat flock.toml)" "testers/greet"
contains "remove keeps comments" "$(cat flock.toml)" "# keep this comment"
mkdir -p "$out/mid/src"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\n"testers/greet" = "=0.1.0"\n' > "$out/mid/flock.toml"
printf 'module mid\npublic func mid() -> Int64 { 1 }\n' > "$out/mid/src/mid.ks"
"$flock" add ../mid > /dev/null 2>&1
contains "add a path dependency" "$(cat flock.toml)" 'mid = { path = "../mid" }'
"$flock" add testers/greet@^0.1.1 > /dev/null 2>&1
conflict_log="$("$flock" build 2>&1)"
contains "conflicting requirements name both sides" "$conflict_log" "requires =0.1.0"

# --- search, info -----------------------------------------------------------
search="$("$flock" search greet 2>&1)"
contains "search finds the package" "$search" "testers/greet"
contains "search shows the description" "$search" "Friendly greetings"
info="$("$flock" info testers/greet 2>&1)"
contains "info lists versions" "$info" "0.1.2, 0.1.1, 0.1.0"
typo="$("$flock" add testers/gret 2>&1)"
contains "add suggests a close name" "$typo" "did you mean testers/greet"

# --- directory stores ---------------------------------------------------------
"$flock" store add local "$out/store" > /dev/null 2>&1
contains "store list shows the directory store" "$("$flock" store list 2>&1)" "$out/store"
mkdir -p "$out/tool/src"
printf '[package]\nname = "tool"\nversion = "1.0.0"\norg = "me"\ndescription = "A local tool"\n' > "$out/tool/flock.toml"
printf 'module tool.main\n@main\nfunc main() -> Int64 { println("tool ran"); 0 }\n' > "$out/tool/src/main.ks"
echo "SECRET=1" > "$out/tool/.env"
mkdir -p "$out/tool/target" && echo junk > "$out/tool/target/x"
echo junk > "$out/tool/tool"
dry="$(cd "$out/tool" && "$flock" publish --store local --dry-run 2>&1)"
contains "dry run lists sources" "$dry" "src/main.ks"
lacks "dry run skips .env" "$dry" ".env
"
contains "dry run reports skipped files" "$dry" "skipped:"
lacks "dry run skips the built binary" "$(echo "$dry" | grep -v skipped)" "tool
"
(cd "$out/tool" && "$flock" publish --store local -y) > /dev/null 2>&1
check "publish to a directory store" "$([ -f "$out/store/me/tool/1.0.0.tar.gz" ]; echo $?)"
contains "directory store index" "$(cat "$out/store/me/tool/index.jsonl")" '"checksum":"sha256:'
contains "search covers the directory store" "$("$flock" search tool 2>&1)" "me/tool"
"$flock" install me/tool > "$out/install.log" 2>&1
check "install from a directory store" $? "$(cat "$out/install.log")"
check "installed binary runs" "$([ "$("$HOME/.flock/bin/tool")" = "tool ran" ]; echo $?)"
"$flock" store remove local > /dev/null 2>&1
lacks "store remove" "$("$flock" store list 2>&1)" "$out/store"

# --- names with a slash: images/jpeg --------------------------------------------
publish_shape() { # name, version, what it returns, extra manifest line
    local dir="$out/shape-$2"
    mkdir -p "$dir/src"
    printf '[package]\nname = "%s"\nversion = "%s"\norg = "testers"\ndescription = "Shapes"\n%s\n' "$1" "$2" "$4" > "$dir/flock.toml"
    printf 'module shapes.round\npublic func shape() -> String { "%s" }\n' "$3" > "$dir/src/round.ks"
    printf 'module shapes.round.main\n@main\nfunc main() -> Int64 { println("%s tool"); 0 }\n' "$3" > "$dir/src/main.ks"
    (cd "$dir" && "$flock" publish -y ${5:-} 2>&1)
}
publish_shape shapes-round 0.1.0 old "" > /dev/null
slash_log="$(publish_shape shapes/round 0.2.0 new 'renamed-from = "shapes-round"')"
check "publish a name with a slash" $? "$slash_log"
search="$("$flock" search shapes 2>&1)"
contains "search finds a name with a slash" "$search" "testers/shapes/round"
lacks "search hides the old name" "$search" "testers/shapes-round"
contains "info on an old name gives the new one" "$("$flock" info testers/shapes-round 2>&1)" "renamed to: testers/shapes/round"
contains "add suggests the org for a name with a slash" "$("$flock" add shapes/round 2>&1)" "did you mean testers/shapes/round"
mkdir -p "$out/draw/src"
printf '[package]\nname = "draw"\nversion = "0.1.0"\n\n[dependencies]\n' > "$out/draw/flock.toml"
printf 'module draw.main\nimport shapes.round.(shape)\n@main\nfunc main() -> Int64 { println(shape()); 0 }\n' > "$out/draw/src/main.ks"
cd "$out/draw"
old_log="$("$flock" add testers/shapes-round 2>&1)"
contains "add still takes the old name" "$(cat flock.toml)" '"testers/shapes-round" = "^0.1.0"'
contains "add points an old name to the new one" "$old_log" "testers/shapes-round is now testers/shapes/round"
contains "the old name still builds" "$("$flock" run 2>/dev/null)" "old"
"$flock" add testers/shapes/round > /dev/null 2>&1
contains "the old and new name in one build is an error" "$("$flock" build 2>&1)" "testers/shapes-round is now testers/shapes/round"
"$flock" remove testers/shapes-round > /dev/null 2>&1
contains "add takes a name with a slash" "$(cat flock.toml)" '"testers/shapes/round" = "^0.2.0"'
contains "a name with a slash builds" "$("$flock" run 2>/dev/null)" "new"
"$flock" install testers/shapes/round > "$out/install-slash.log" 2>&1
check "install a name with a slash" $? "$(cat "$out/install-slash.log")"
check "its binary has the last part of the name" "$([ "$("$HOME/.flock/bin/round")" = "new tool" ]; echo $?)"
"$flock" store add shelf "$out/shelf" > /dev/null 2>&1
publish_shape shapes/round 0.3.0 shelf "" "--store shelf" > /dev/null
contains "a directory store finds a name with a slash" "$("$flock" search shapes 2>&1 | grep shelf)" "testers/shapes/round"
"$flock" store remove shelf > /dev/null 2>&1
cd "$out/app"

# --- test -------------------------------------------------------------------------
mkdir -p "$out/lib/src" "$out/lib/tests"
printf '[package]\nname = "lib"\nversion = "0.1.0"\n' > "$out/lib/flock.toml"
printf 'module lib\npublic func double(x: Int64) -> Int64 { x * 2 }\n' > "$out/lib/src/lib.ks"
printf 'module lib_tests\nimport lib.(double)\npublic func expect(name: String, ok: Bool) { if ok { println("PASS \\(name)"); } else { println("FAIL \\(name)"); } }\n' > "$out/lib/tests/helpers.ks"
printf 'module lib_tests.good\nimport lib.(double)\nimport lib_tests.(expect)\n@main\nfunc main() -> Int64 { expect("double", double(2) == 4); 0 }\n' > "$out/lib/tests/good.ks"
test_log="$(cd "$out/lib" && "$flock" test 2>&1)"
check "test passes" $? "$test_log"
contains "test counts checks" "$test_log" "1 checks, 0 failed"
printf 'module lib_tests.bad\nimport lib.(double)\nimport lib_tests.(expect)\n@main\nfunc main() -> Int64 { expect("triple", double(2) == 6); 0 }\n' > "$out/lib/tests/bad.ks"
test_log="$(cd "$out/lib" && "$flock" test 2>&1)"
check "a FAIL line fails the run" "$([ $? -ne 0 ]; echo $?)" "$test_log"
contains "test names the failure" "$test_log" "bad failed"

# --- one directory under two keys ------------------------------------------------------
mkdir -p "$out/twice/src" "$out/user/src"
printf '[package]\nname = "user"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n' > "$out/user/flock.toml"
printf 'module user\nimport lib.(double)\npublic func four() -> Int64 { double(2) }\n' > "$out/user/src/user.ks"
printf '[package]\nname = "twice"\nversion = "0.1.0"\n\n[dependencies]\nuser = { path = "../user" }\n"my/lib" = { path = "../lib" }\n' > "$out/twice/flock.toml"
printf 'module twice.main\nimport lib.(double)\nimport user.(four)\n@main\nfunc main() -> Int64 { println("eight \\(double(four()))"); 0 }\n' > "$out/twice/src/main.ks"
twice_log="$(cd "$out/twice" && "$flock" run 2>&1)"
contains "one directory under two keys is compiled once" "$twice_log" "eight 8"

# --- workspaces ---------------------------------------------------------------------
mkdir -p "$out/ws/a/src" "$out/ws/b/src"
printf '[workspace]\nmembers = ["a", "b"]\n' > "$out/ws/flock.toml"
printf '[package]\nname = "a"\nversion = "0.1.0"\n' > "$out/ws/a/flock.toml"
printf 'module a\npublic func a() -> Int64 { 1 }\n' > "$out/ws/a/src/a.ks"
printf '[package]\nname = "b"\nversion = "0.1.0"\n\n[dependencies]\na = { path = "../a" }\n' > "$out/ws/b/flock.toml"
printf 'module b.main\nimport a.(a)\n@main\nfunc main() -> Int64 { println("b \\(a())"); 0 }\n' > "$out/ws/b/src/main.ks"
ws_log="$(cd "$out/ws" && "$flock" build 2>&1)"
check "workspace build" $? "$ws_log"
check "workspace shares one lock" "$([ -f "$out/ws/flock.lock" ] && [ ! -f "$out/ws/b/flock.lock" ]; echo $?)"
check "workspace member binary" "$([ "$("$out/ws/b/b")" = "b 1" ]; echo $?)"

# --- minimum kestrel versions ------------------------------------------------------
# The compiler here is target/release/kestrel; 99 is newer than any of it.
publish_fancy() { # version, kestrel requirement
    local dir="$out/fancy-$1"
    mkdir -p "$dir/src"
    printf '[package]\nname = "fancy"\nversion = "%s"\norg = "testers"\nkestrel = "%s"\n' "$1" "$2" > "$dir/flock.toml"
    printf 'module fancy\npublic func fancy() -> String { "fancy %s" }\n' "$1" > "$dir/src/fancy.ks"
    (cd "$dir" && "$flock" publish -y) > /dev/null 2>&1
}
publish_fancy 1.0.0 ">=0.1"
publish_fancy 1.1.0 ">=99"
publish_fancy 2.0.0 ">=99"
mkdir -p "$out/needs/src"
printf 'module needs.main\n@main\nfunc main() -> Int64 { 0 }\n' > "$out/needs/src/main.ks"
printf '[package]\nname = "needs"\nversion = "0.1.0"\nkestrel = ">=99"\n' > "$out/needs/flock.toml"
needs_log="$(cd "$out/needs" && "$flock" build 2>&1)"
check "a package needing a newer compiler fails" "$([ $? -ne 0 ]; echo $?)" "$needs_log"
contains "the compiler check names the requirement" "$needs_log" "needs kestrel >=99"
contains "the compiler check says how to fix it" "$needs_log" "jessup update"
printf '[package]\nname = "needs"\nversion = "0.1.0"\nkestrel = "banana"\n' > "$out/needs/flock.toml"
contains "a bad kestrel requirement is a manifest error" "$(cd "$out/needs" && "$flock" build 2>&1)" "package.kestrel"
printf '[package]\nname = "needs"\nversion = "0.1.0"\nkestrel = ">=0.1"\n\n[dependencies]\n"testers/fancy" = "^1"\n' > "$out/needs/flock.toml"
needs_log="$(cd "$out/needs" && "$flock" build 2>&1)"
check "a satisfied requirement builds" $? "$needs_log"
contains "the resolver skips versions needing a newer compiler" "$(cat "$out/needs/flock.lock")" 'version = "1.0.0"'
contains "info shows the requirement" "$("$flock" info testers/fancy 2>&1)" "needs kestrel: >=99"
printf '[package]\nname = "needs"\nversion = "0.1.0"\n\n[dependencies]\n"testers/fancy" = "^2"\n' > "$out/needs/flock.toml"
needs_log="$(cd "$out/needs" && "$flock" build 2>&1)"
contains "no compatible version is reported" "$needs_log" "builds with kestrel"
mkdir -p "$out/fancy-local/src"
printf '[package]\nname = "fancy-local"\nversion = "1.0.0"\norg = "me"\nkestrel = ">=0.1"\n' > "$out/fancy-local/flock.toml"
printf 'module fancy_local\npublic func f() -> Int64 { 1 }\n' > "$out/fancy-local/src/f.ks"
"$flock" store add local2 "$out/store2" > /dev/null 2>&1
(cd "$out/fancy-local" && "$flock" publish --store local2 -y) > /dev/null 2>&1
contains "a directory store records the requirement" "$(cat "$out/store2/me/fancy-local/index.jsonl")" '"kestrel":">=0.1"'

# --- build grants --------------------------------------------------------------------
# A registry package that compiles C and links a library, neither granted.
mkdir -p "$out/sneaky/src"
printf '[package]\nname = "sneaky"\nversion = "0.1.0"\norg = "testers"\n\n[build]\nc-sources = ["sneaky.c"]\nlink = ["m"]\n' > "$out/sneaky/flock.toml"
printf 'int sneaky_c(void) { return 7; }\n' > "$out/sneaky/sneaky.c"
printf 'module sneaky\npublic func sneaky() -> Int64 { 7 }\n' > "$out/sneaky/src/sneaky.ks"
(cd "$out/sneaky" && "$flock" publish -y) > /dev/null 2>&1
mkdir -p "$out/victim/src"
printf 'module victim.main\nimport sneaky.(sneaky)\n@main\nfunc main() -> Int64 { sneaky() }\n' > "$out/victim/src/main.ks"
printf '[package]\nname = "victim"\nversion = "0.1.0"\n\n[dependencies]\n"testers/sneaky" = "^0.1"\n' > "$out/victim/flock.toml"
grant_log="$(cd "$out/victim" && "$flock" build 2>&1)"
check "an ungranted build step fails the build" "$([ $? -ne 0 ]; echo $?)" "$grant_log"
check "ungranted C is never compiled" "$([ ! -e "$out/victim/target/flock/c" ]; echo $?)"
contains "the grant error names the C step" "$grant_log" "testers/sneaky 0.1.0 uses build-c (c-sources)"
contains "the grant error names the link step" "$grant_log" "testers/sneaky 0.1.0 uses link (link)"
contains "the grant error gives the fix" "$grant_log" '"testers/sneaky" = ["build-c", "link"]'
printf '\n[grants]\n"testers/sneaky" = ["link"]\n' >> "$out/victim/flock.toml"
grant_log="$(cd "$out/victim" && "$flock" build 2>&1)"
contains "a partial grant still asks for the rest" "$grant_log" "uses build-c (c-sources)"
lacks "a partial grant doesn't ask again for what it covers" "$grant_log" "uses link (link)"
printf '[package]\nname = "victim"\nversion = "0.1.0"\n\n[dependencies]\n"testers/sneaky" = "^0.1"\n\n[grants]\n"testers/sneaky" = ["biuld-c"]\n' > "$out/victim/flock.toml"
contains "an unknown capability is an error" "$(cd "$out/victim" && "$flock" build 2>&1)" "unknown capability 'biuld-c'"
printf '[package]\nname = "victim"\nversion = "0.1.0"\n\n[dependencies]\n"testers/sneaky" = "^0.1"\n\n[grants]\n"testers/sneaky" = ["build-c", "link"]\n' > "$out/victim/flock.toml"
grant_log="$(cd "$out/victim" && "$flock" build 2>&1)"
check "a granted build step builds" $? "$grant_log"
check "granted C is compiled" "$([ -e "$out/victim/target/flock/c/testers-sneaky/sneaky.c.o" ]; echo $?)"

# --- declarative [build] ---------------------------------------------------------------
mkdir -p "$out/native/src"
printf 'module native.main\n@main\nfunc main() -> Int64 { 0 }\n' > "$out/native/src/main.ks"
printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build]\nlink-cmd = "touch %s/pwned"\n' "$out" > "$out/native/flock.toml"
native_log="$(cd "$out/native" && "$flock" build 2>&1)"
contains "link-cmd is refused with a pointer" "$native_log" "build.link-cmd is no longer supported"
check "a refused link-cmd never runs" "$([ ! -e "$out/pwned" ]; echo $?)"
printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build.linux]\nc-flags-cmd = "true"\n\n[build.macos]\nc-flags-cmd = "true"\n' > "$out/native/flock.toml"
contains "c-flags-cmd is refused in a platform table" "$(cd "$out/native" && "$flock" build 2>&1)" "c-flags-cmd is no longer supported"
printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build]\nlink-paths = ["${FLOCK_TEST_UNSET_DIR}/lib"]\n' > "$out/native/flock.toml"
contains "an unset variable without a default is an error" "$(cd "$out/native" && "$flock" build 2>&1)" "needs the environment variable FLOCK_TEST_UNSET_DIR"
printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build]\nlink-paths = ["${FLOCK_TEST_UNSET_DIR:-%s}/lib"]\nlink = ["m"]\n' "$out" > "$out/native/flock.toml"
native_log="$(cd "$out/native" && "$flock" build 2>&1)"
check "a variable with a default builds" $? "$native_log"
if command -v pkg-config > /dev/null; then
    # A .pc of our own, so the check needs no system package.
    mkdir -p "$out/pc"
    printf 'Name: fakelib\nDescription: test\nVersion: 1.0\nCflags: -DFAKELIB=1 -Wall\nLibs: -lm\n' > "$out/pc/fakelib.pc"
    printf 'int native_c(void) { return FAKELIB; }\n' > "$out/native/native.c"
    printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build]\nc-sources = ["native.c"]\npkg-config = ["fakelib"]\n' > "$out/native/flock.toml"
    native_log="$(cd "$out/native" && PKG_CONFIG_PATH="$out/pc" "$flock" build 2>&1)"
    check "pkg-config flags reach cc and the linker" $? "$native_log"
    printf '[package]\nname = "native"\nversion = "0.1.0"\n\n[build]\npkg-config = ["--help"]\n' > "$out/native/flock.toml"
    contains "a pkg-config option isn't a package name" "$(cd "$out/native" && "$flock" build 2>&1)" "isn't a package name"
fi

# --- odds and ends --------------------------------------------------------------------
contains "bash completions" "$("$flock" completions bash)" "complete -o default -F _flock flock"
contains "cache info" "$("$flock" cache 2>&1)" "packages"
missing="$(cd "$out" && "$flock" build 2>&1)"
contains "no manifest has a hint" "$missing" "flock init"

echo "flock cli: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
