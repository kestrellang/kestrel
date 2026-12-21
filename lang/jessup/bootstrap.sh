#!/bin/bash
# Builds jessup from source with kestrel directly, without flock, so it
# can be built before any flock exists.
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LANG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$LANG_DIR/.." && pwd)"

KESTREL="${KESTREL:-$PROJECT_ROOT/target/release/kestrel}"

if [ ! -f "$KESTREL" ]; then
    echo "Error: kestrel compiler not found at $KESTREL"
    echo "Build the compiler first: cargo build --release"
    exit 1
fi

echo "Bootstrapping jessup..."

OPENSSL_LIB_FLAG=""
EXTRA_LINK_FLAGS=""
case "$(uname -s)" in
    Darwin)
        OPENSSL_PREFIX="$(brew --prefix openssl@3 2>/dev/null || true)"
        if [ -z "$OPENSSL_PREFIX" ]; then
            echo "Error: OpenSSL 3 not found. Install with: brew install openssl@3"
            exit 1
        fi
        OPENSSL_LIB_FLAG="-L $OPENSSL_PREFIX/lib"
        ;;
    Linux)
        if pkg-config --exists openssl 2>/dev/null; then
            OPENSSL_LIB_FLAG="$(pkg-config --libs-only-L openssl)"
        fi
        EXTRA_LINK_FLAGS="-l m"
        ;;
    *) echo "Unsupported platform: $(uname -s)"; exit 1 ;;
esac

# Dependency packages, in dependency order. Keep in sync with flock.toml.
# Every `.ks` under each package's `src/` is compiled (crypto has
# subdirectories).
DEP_PACKAGES="semver quill quill-toml quill-json ansi tui clutch crypto datetime deflate brotli tar http swoop"

SOURCES=()
for pkg in $DEP_PACKAGES; do
    while IFS= read -r f; do SOURCES+=("$f"); done < <(find "$LANG_DIR/$pkg/src" -name '*.ks' | sort)
done
for f in "$SCRIPT_DIR/src"/*.ks; do
    SOURCES+=("$f")
done

# The C shims of tui (terminal raw mode) and datetime (clock, time zones).
OBJ_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jessup-bootstrap.XXXXXX")"
trap 'rm -rf "$OBJ_DIR"' EXIT
cc -c -O2 "$LANG_DIR/tui/tui_term.c" -o "$OBJ_DIR/tui_term.o"
cc -c -O2 "$LANG_DIR/datetime/datetime_shims.c" -o "$OBJ_DIR/datetime_shims.o"

"$KESTREL" build \
    --std "$LANG_DIR/std" \
    "${SOURCES[@]}" \
    -o "$SCRIPT_DIR/jessup" \
    -l ":$OBJ_DIR/tui_term.o" -l ":$OBJ_DIR/datetime_shims.o" \
    -l ssl -l crypto \
    $OPENSSL_LIB_FLAG $EXTRA_LINK_FLAGS

echo "Done! Built jessup at $SCRIPT_DIR/jessup"
