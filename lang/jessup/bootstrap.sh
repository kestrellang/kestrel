#!/bin/bash
# Bootstrap script for building jessup from source.
# Uses kestrel directly instead of flock to avoid registry dependency.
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

# Detect platform for OpenSSL flags
PLATFORM=""
EXTRA_LINK_FLAGS=""
case "$(uname -s)" in
    Darwin) PLATFORM="darwin" ;;
    Linux)  PLATFORM="linux" ;;
    *)      echo "Unsupported platform: $(uname -s)"; exit 1 ;;
esac

OPENSSL_LIB_FLAG=""

if [ "$PLATFORM" = "darwin" ]; then
    OPENSSL_PREFIX="$(brew --prefix openssl@3 2>/dev/null || true)"
    if [ -z "$OPENSSL_PREFIX" ]; then
        echo "Error: OpenSSL 3 not found. Install with: brew install openssl@3"
        exit 1
    fi
    OPENSSL_LIB_FLAG="-L $OPENSSL_PREFIX/lib"
elif [ "$PLATFORM" = "linux" ]; then
    if pkg-config --exists openssl 2>/dev/null; then
        OPENSSL_LIB_FLAG="$(pkg-config --libs-only-L openssl)"
    fi
    EXTRA_LINK_FLAGS="-l m"
fi

# Dependency packages, in dependency order. Keep in sync with flock.toml.
# Every `.ks` under each package's `src/` is compiled, so renamed or added
# sources are picked up (the old hand-written list drifted: swoop's body.ks
# was renamed content.ks and this script stopped building).
DEP_PACKAGES="quill quill-toml quill-json clutch deflate brotli http swoop"

SOURCES=()
for pkg in $DEP_PACKAGES; do
    for f in "$LANG_DIR/$pkg/src"/*.ks; do
        SOURCES+=("$f")
    done
done
for f in "$SCRIPT_DIR/src"/*.ks; do
    SOURCES+=("$f")
done

"$KESTREL" build \
    --std "$LANG_DIR/std" \
    "${SOURCES[@]}" \
    -o "$SCRIPT_DIR/jessup" \
    -l ssl -l crypto \
    $OPENSSL_LIB_FLAG $EXTRA_LINK_FLAGS

echo "Done! Built jessup at $SCRIPT_DIR/jessup"
