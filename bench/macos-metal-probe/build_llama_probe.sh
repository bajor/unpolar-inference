#!/bin/sh
set -eu

# Build macOS ARM64 static llama.cpp b12110 probe library (default or no-residency).
# Output stays strictly outside the repository under --out-dir (apple-dev build storage).

LLAMA_TAG="b12110"
LLAMA_TARBALL_SHA256="442a8ec2c5e8b8895175abfcede851964572370f0a56b33166c94905260da008"
LLAMA_URL="https://github.com/ggml-org/llama.cpp/archive/refs/tags/${LLAMA_TAG}.tar.gz"

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
VARIANT="default"
TARBALL_PATH=""
OUT_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --variant)
      VARIANT="$2"
      shift 2
      ;;
    --llama-tarball)
      TARBALL_PATH="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$OUT_DIR" ]; then
  echo "Usage: $0 --variant <default|no-residency> --out-dir <external-dir> [--llama-tarball <tar.gz>]" >&2
  exit 2
fi

if [ "$VARIANT" != "default" ] && [ "$VARIANT" != "no-residency" ]; then
  echo "Unsupported variant: $VARIANT (expected default or no-residency)" >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
if [ -z "$TARBALL_PATH" ]; then
  TARBALL_PATH="$OUT_DIR/llama-${LLAMA_TAG}-src.tar.gz"
  if [ ! -f "$TARBALL_PATH" ]; then
    curl -fsSL "$LLAMA_URL" -o "${TARBALL_PATH}.tmp"
    mv "${TARBALL_PATH}.tmp" "$TARBALL_PATH"
  fi
fi

ACTUAL_SHA="$(shasum -a 256 "$TARBALL_PATH" | awk '{print $1}')"
if [ "$ACTUAL_SHA" != "$LLAMA_TARBALL_SHA256" ]; then
  echo "SHA-256 mismatch for llama.cpp tarball: expected $LLAMA_TARBALL_SHA256, got $ACTUAL_SHA" >&2
  exit 1
fi

SRC_STAGE="$OUT_DIR/src-${VARIANT}"
BUILD_DIR="$OUT_DIR/build-${VARIANT}"
rm -rf "$SRC_STAGE" "$BUILD_DIR"
mkdir -p "$SRC_STAGE"
tar -xzf "$TARBALL_PATH" -C "$SRC_STAGE"
LLAMA_ROOT="$SRC_STAGE/llama.cpp-${LLAMA_TAG}"

python3 "$SCRIPT_DIR/patch_llama_probe.py" --llama-root "$LLAMA_ROOT"

EXTRA_OBJC_FLAGS=""
if [ "$VARIANT" = "no-residency" ]; then
  EXTRA_OBJC_FLAGS="-DUNPOLAR_PROBE_DISABLE_METAL_RESIDENCY_SETS=1"
fi

cmake -S "$LLAMA_ROOT" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_BLAS=ON \
  -DGGML_BLAS_VENDOR=Apple \
  -DGGML_CPU_REPACK=OFF \
  -DGGML_OPENMP=OFF \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_SERVER=OFF \
  -DLLAMA_BUILD_TOOLS=OFF \
  -DLLAMA_BUILD_COMMON=OFF \
  -DCMAKE_C_FLAGS="$EXTRA_OBJC_FLAGS"

cmake --build "$BUILD_DIR" --target llama -j "$(sysctl -n hw.ncpu)"

LIB_DIR="$OUT_DIR/lib-${VARIANT}"
INC_DIR="$OUT_DIR/include"
mkdir -p "$LIB_DIR" "$INC_DIR"

libtool -static -o "$LIB_DIR/libllama_probe.a" \
  "$BUILD_DIR/src/libllama.a" \
  "$BUILD_DIR/ggml/src/libggml.a" \
  "$BUILD_DIR/ggml/src/libggml-base.a" \
  "$BUILD_DIR/ggml/src/libggml-cpu.a" \
  "$BUILD_DIR/ggml/src/ggml-blas/libggml-blas.a" \
  "$BUILD_DIR/ggml/src/ggml-metal/libggml-metal.a"

cp "$LLAMA_ROOT/include/"*.h "$INC_DIR/"
cp "$LLAMA_ROOT/ggml/include/"*.h "$INC_DIR/"

LIB_SHA="$(shasum -a 256 "$LIB_DIR/libllama_probe.a" | awk '{print $1}')"
if [ "$VARIANT" = "no-residency" ]; then
  if ! strings "$LIB_DIR/libllama_probe.a" | grep -q "residency sets disabled by 069p probe opt-out"; then
    echo "ERROR: no-residency variant did not compile out GGML_METAL_HAS_RESIDENCY_SETS" >&2
    exit 1
  fi
else
  if ! strings "$LIB_DIR/libllama_probe.a" | grep -q "creating a residency set collection"; then
    echo "ERROR: default variant missing residency set collection log marker" >&2
    exit 1
  fi
fi
echo "build_llama_probe: PASS variant=$VARIANT lib=$LIB_DIR/libllama_probe.a sha256=$LIB_SHA"
