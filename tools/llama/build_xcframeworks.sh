#!/bin/sh
set -eu

# Build the two pinned llama.cpp b12110 static XCFrameworks (4 slices total)
# outside the git repository (`HYG-01`, `PERF-08`, `ADR-0037` decision 2):
#   1. LlamaRuntime.xcframework   (module LlamaRuntime):
#      - ios-arm64                (GGML_METAL=OFF, GGML_BLAS=ON Apple)
#      - ios-arm64-simulator      (GGML_METAL=OFF, GGML_BLAS=ON Apple)
#      - macos-arm64              (GGML_METAL=ON, GGML_METAL_EMBED_LIBRARY=ON,
#                                  UNPOLAR_DISABLE_METAL_RESIDENCY_SETS=1,
#                                  MTLCommandBuffer GPU-time getters)
#   2. LlamaReference.xcframework (module LlamaReference):
#      - macos-arm64              (GGML_METAL=OFF, GGML_BLAS=ON Apple)

LLAMA_TAG="b12110"
LLAMA_TARBALL_SHA256="442a8ec2c5e8b8895175abfcede851964572370f0a56b33166c94905260da008"
LLAMA_URL="https://github.com/ggml-org/llama.cpp/archive/refs/tags/${LLAMA_TAG}.tar.gz"
DEPLOYMENT_TARGET="26.0"

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
OUT_DIR=""
TARBALL_PATH=""
SKIP_ZIPS="0"
REPACKAGE_ONLY="0"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --llama-tarball)
      TARBALL_PATH="$2"
      shift 2
      ;;
    --skip-zips)
      SKIP_ZIPS="1"
      shift 1
      ;;
    --repackage-only)
      REPACKAGE_ONLY="1"
      shift 1
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$OUT_DIR" ]; then
  echo "Usage: $0 --out-dir <external-dir> [--llama-tarball <tar.gz>] [--skip-zips]" >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(CDPATH='' cd -- "$OUT_DIR" && pwd)"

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

SRC_STAGE="$OUT_DIR/src"
LLAMA_ROOT="$SRC_STAGE/llama.cpp-${LLAMA_TAG}"
if [ "$REPACKAGE_ONLY" != "1" ]; then
  rm -rf "$SRC_STAGE"
  mkdir -p "$SRC_STAGE"
  tar -xzf "$TARBALL_PATH" -C "$SRC_STAGE"
  python3 "$SCRIPT_DIR/patch_llama_b12110.py" --llama-root "$LLAMA_ROOT"
fi

NCPU="$(sysctl -n hw.ncpu)"

prepare_common_headers() {
  hdr_dir="$1"
  mod_name="$2"
  umbrella_name="$3"
  include_metal_stats="$4"

  rm -rf "$hdr_dir"
  mkdir -p "$hdr_dir"
  for h in llama.h; do
    cp "$LLAMA_ROOT/include/$h" "$hdr_dir/$h"
  done
  for h in ggml.h ggml-alloc.h ggml-backend.h ggml-blas.h ggml-cpu.h ggml-opt.h gguf.h; do
    cp "$LLAMA_ROOT/ggml/include/$h" "$hdr_dir/$h"
  done

  if [ "$include_metal_stats" = "1" ]; then
    cat > "$hdr_dir/unpolar_metal_stats.h" <<'EOF'
#ifndef UNPOLAR_METAL_STATS_H
#define UNPOLAR_METAL_STATS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void unpolar_metal_reset_gpu_stats(void);
double unpolar_metal_gpu_time_ms(void);
uint64_t unpolar_metal_cmd_buf_count(void);

#ifdef __cplusplus
}
#endif

#endif
EOF
  fi

  {
    echo "#ifndef UNPOLAR_${mod_name}_UMBRELLA_H"
    echo "#define UNPOLAR_${mod_name}_UMBRELLA_H"
    echo '#include "ggml.h"'
    echo '#include "ggml-alloc.h"'
    echo '#include "ggml-backend.h"'
    echo '#include "ggml-blas.h"'
    echo '#include "ggml-cpu.h"'
    echo '#include "ggml-opt.h"'
    echo '#include "gguf.h"'
    echo '#include "llama.h"'
    if [ "$include_metal_stats" = "1" ]; then
      echo '#include "unpolar_metal_stats.h"'
    fi
    echo "#endif"
  } > "$hdr_dir/$umbrella_name"

  cat > "$hdr_dir/module.modulemap" <<EOF
module ${mod_name} {
    header "${umbrella_name}"
    export *
}
EOF
}

combine_static_cpu_blas() {
  bdir="$1"
  out_lib="$2"
  mkdir -p "$(dirname "$out_lib")"
  libtool -static -D -o "$out_lib" \
    "$bdir/src/libllama.a" \
    "$bdir/ggml/src/libggml.a" \
    "$bdir/ggml/src/libggml-base.a" \
    "$bdir/ggml/src/libggml-cpu.a" \
    "$bdir/ggml/src/ggml-blas/libggml-blas.a"
}

build_ios_arm64_slice() {
  bdir="$OUT_DIR/build-ios-arm64"
  rm -rf "$bdir"
  sdk_path="$(xcrun --sdk iphoneos --show-sdk-path)"
  cmake -S "$LLAMA_ROOT" -B "$bdir" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_SYSTEM_PROCESSOR=arm64 \
    -DCMAKE_OSX_SYSROOT="$sdk_path" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_CPU_ARM_ARCH=armv8.2-a+fp16+dotprod \
    -DGGML_METAL=OFF \
    -DGGML_METAL_EMBED_LIBRARY=OFF \
    -DGGML_BLAS=ON \
    -DGGML_BLAS_VENDOR=Apple \
    -DGGML_CPU_REPACK=OFF \
    -DGGML_OPENMP=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=OFF \
    -DLLAMA_BUILD_TOOLS=OFF \
    -DLLAMA_BUILD_COMMON=OFF
  cmake --build "$bdir" --target llama -j "$NCPU"
  combine_static_cpu_blas "$bdir" "$OUT_DIR/slices/runtime-ios-arm64/libLlamaRuntime.a"
  prepare_common_headers "$OUT_DIR/slices/runtime-ios-arm64/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "0"
}

build_ios_sim_slice() {
  bdir="$OUT_DIR/build-ios-arm64-simulator"
  rm -rf "$bdir"
  sdk_path="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  cmake -S "$LLAMA_ROOT" -B "$bdir" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_SYSTEM_PROCESSOR=arm64 \
    -DCMAKE_OSX_SYSROOT="$sdk_path" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_CPU_ARM_ARCH=armv8.2-a+fp16+dotprod \
    -DGGML_METAL=OFF \
    -DGGML_METAL_EMBED_LIBRARY=OFF \
    -DGGML_BLAS=ON \
    -DGGML_BLAS_VENDOR=Apple \
    -DGGML_CPU_REPACK=OFF \
    -DGGML_OPENMP=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=OFF \
    -DLLAMA_BUILD_TOOLS=OFF \
    -DLLAMA_BUILD_COMMON=OFF
  cmake --build "$bdir" --target llama -j "$NCPU"
  combine_static_cpu_blas "$bdir" "$OUT_DIR/slices/runtime-ios-arm64-simulator/libLlamaRuntime.a"
  prepare_common_headers "$OUT_DIR/slices/runtime-ios-arm64-simulator/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "0"
}

build_macos_metal_slice() {
  bdir="$OUT_DIR/build-macos-arm64-metal"
  rm -rf "$bdir"
  sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
  cmake -S "$LLAMA_ROOT" -B "$bdir" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_SYSROOT="$sdk_path" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_CPU_ARM_ARCH=armv8.2-a+fp16+dotprod \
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
    -DCMAKE_C_FLAGS="-DUNPOLAR_DISABLE_METAL_RESIDENCY_SETS=1"
  cmake --build "$bdir" --target llama -j "$NCPU"
  mkdir -p "$OUT_DIR/slices/runtime-macos-arm64"
  libtool -static -D -o "$OUT_DIR/slices/runtime-macos-arm64/libLlamaRuntime.a" \
    "$bdir/src/libllama.a" \
    "$bdir/ggml/src/libggml.a" \
    "$bdir/ggml/src/libggml-base.a" \
    "$bdir/ggml/src/libggml-cpu.a" \
    "$bdir/ggml/src/ggml-blas/libggml-blas.a" \
    "$bdir/ggml/src/ggml-metal/libggml-metal.a"
  prepare_common_headers "$OUT_DIR/slices/runtime-macos-arm64/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "1"
}

build_macos_reference_slice() {
  bdir="$OUT_DIR/build-macos-arm64-reference"
  rm -rf "$bdir"
  sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
  cmake -S "$LLAMA_ROOT" -B "$bdir" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_SYSROOT="$sdk_path" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_CPU_ARM_ARCH=armv8.2-a+fp16+dotprod \
    -DGGML_METAL=OFF \
    -DGGML_METAL_EMBED_LIBRARY=OFF \
    -DGGML_BLAS=ON \
    -DGGML_BLAS_VENDOR=Apple \
    -DGGML_CPU_REPACK=OFF \
    -DGGML_OPENMP=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=OFF \
    -DLLAMA_BUILD_TOOLS=OFF \
    -DLLAMA_BUILD_COMMON=OFF
  cmake --build "$bdir" --target llama -j "$NCPU"
  combine_static_cpu_blas "$bdir" "$OUT_DIR/slices/reference-macos-arm64/libLlamaReference.a"
  prepare_common_headers "$OUT_DIR/slices/reference-macos-arm64/headers" "LlamaReference" "llama_reference_umbrella.h" "0"
}

if [ "$REPACKAGE_ONLY" = "1" ]; then
  prepare_common_headers "$OUT_DIR/slices/runtime-ios-arm64/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "0"
  prepare_common_headers "$OUT_DIR/slices/runtime-ios-arm64-simulator/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "0"
  prepare_common_headers "$OUT_DIR/slices/runtime-macos-arm64/headers" "LlamaRuntime" "llama_runtime_umbrella.h" "1"
  prepare_common_headers "$OUT_DIR/slices/reference-macos-arm64/headers" "LlamaReference" "llama_reference_umbrella.h" "0"
else
  build_ios_arm64_slice
  build_ios_sim_slice
  build_macos_metal_slice
  build_macos_reference_slice
fi

XCF_DIR="$OUT_DIR/xcframeworks"
rm -rf "$XCF_DIR"
mkdir -p "$XCF_DIR"

/usr/bin/xcodebuild -create-xcframework \
  -library "$OUT_DIR/slices/runtime-ios-arm64/libLlamaRuntime.a" \
  -headers "$OUT_DIR/slices/runtime-ios-arm64/headers" \
  -library "$OUT_DIR/slices/runtime-ios-arm64-simulator/libLlamaRuntime.a" \
  -headers "$OUT_DIR/slices/runtime-ios-arm64-simulator/headers" \
  -library "$OUT_DIR/slices/runtime-macos-arm64/libLlamaRuntime.a" \
  -headers "$OUT_DIR/slices/runtime-macos-arm64/headers" \
  -output "$XCF_DIR/LlamaRuntime.xcframework"

/usr/bin/xcodebuild -create-xcframework \
  -library "$OUT_DIR/slices/reference-macos-arm64/libLlamaReference.a" \
  -headers "$OUT_DIR/slices/reference-macos-arm64/headers" \
  -output "$XCF_DIR/LlamaReference.xcframework"

MAC_RUNTIME_BIN="$XCF_DIR/LlamaRuntime.xcframework/macos-arm64/libLlamaRuntime.a"
if ! strings "$MAC_RUNTIME_BIN" | grep -q "residency sets disabled by unpolar build opt-out"; then
  echo "ERROR: macos-arm64 LlamaRuntime missing 069p residency-set opt-out marker" >&2
  exit 1
fi
if ! nm -g "$MAC_RUNTIME_BIN" | grep -q "unpolar_metal_gpu_time_ms"; then
  echo "ERROR: macos-arm64 LlamaRuntime missing unpolar_metal_gpu_time_ms getter" >&2
  exit 1
fi

if [ "$SKIP_ZIPS" != "1" ]; then
  (
    cd "$XCF_DIR"
    ditto -c -k --sequesterRsrc --keepParent "LlamaRuntime.xcframework" "LlamaRuntime.xcframework.zip"
    ditto -c -k --sequesterRsrc --keepParent "LlamaReference.xcframework" "LlamaReference.xcframework.zip"
  )
fi

python3 - "$XCF_DIR" "$SCRIPT_DIR/patch_llama_b12110.py" "$LLAMA_TAG" "$LLAMA_TARBALL_SHA256" "$DEPLOYMENT_TARGET" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

xcf_dir = Path(sys.argv[1])
patch_path = Path(sys.argv[2])
llama_tag = sys.argv[3]
tarball_sha = sys.argv[4]
deploy_target = sys.argv[5]


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


flags_spec = {
    "llama_tag": llama_tag,
    "tarball_sha256": tarball_sha,
    "deployment_target": deploy_target,
    "patch_sha256": sha256(patch_path),
    "ios_metal": False,
    "macos_metal": True,
    "macos_metal_embed_library": True,
    "macos_metal_residency_sets": False,
    "macos_metal_gpu_stats_getter": True,
    "ggml_blas": "Apple",
    "ggml_cpu_arm_arch": "armv8.2-a+fp16+dotprod",
    "ggml_cpu_repack": False,
    "ggml_native": False,
    "ggml_openmp": False,
}
flags_hash = hashlib.sha256(
    json.dumps(flags_spec, sort_keys=True, separators=(",", ":")).encode("utf-8")
).hexdigest()[:12]

runtime_root = xcf_dir / "LlamaRuntime.xcframework"
ref_root = xcf_dir / "LlamaReference.xcframework"
slices = {
    "ios-arm64": runtime_root / "ios-arm64" / "libLlamaRuntime.a",
    "ios-arm64-simulator": runtime_root / "ios-arm64-simulator" / "libLlamaRuntime.a",
    "macos-arm64": runtime_root / "macos-arm64" / "libLlamaRuntime.a",
    "reference-macos-arm64": ref_root / "macos-arm64" / "libLlamaReference.a",
}

missing = [k for k, p in slices.items() if not p.is_file()]
if missing:
    raise SystemExit(f"Missing built XCFramework slice(s): {missing}")

manifest = {
    "llama_tag": llama_tag,
    "tarball_sha256": tarball_sha,
    "flags_hash": flags_hash,
    "release_tag": f"llamacpp-{llama_tag}-{flags_hash}",
    "flags": flags_spec,
    "slices": {
        key: {
            "relative_path": path.relative_to(xcf_dir).as_posix(),
            "bytes": path.stat().st_size,
            "sha256": sha256(path),
        }
        for key, path in slices.items()
    },
    "zips": {},
}

for zip_name in ("LlamaRuntime.xcframework.zip", "LlamaReference.xcframework.zip"):
    zp = xcf_dir / zip_name
    if zp.is_file():
        manifest["zips"][zip_name] = {
            "bytes": zp.stat().st_size,
            "sha256": sha256(zp),
        }

out_file = xcf_dir / "xcframework-manifest.json"
out_file.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(json.dumps(manifest, indent=2, sort_keys=True))
PY
