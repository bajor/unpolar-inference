#!/bin/sh
set -eu

# Build signed sandboxed macOS qualification app (+ .appex + .ExtXPC) for Metal or CPU reference.

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/../../.." && pwd)"
VARIANT="metal"
MODEL_DIR=""
OUT_DIR=""
RENDERED_PROMPTS=""
TEAM_ID="${UNPOLAR_DEVELOPMENT_TEAM:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --variant)
      VARIANT="$2"
      shift 2
      ;;
    --model-dir)
      MODEL_DIR="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --rendered-prompts)
      RENDERED_PROMPTS="$2"
      shift 2
      ;;
    --team-id)
      TEAM_ID="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$MODEL_DIR" ] || [ -z "$OUT_DIR" ]; then
  echo "Usage: $0 --variant <metal|cpu-ref> --model-dir <pico-dir> --out-dir <dir> [--rendered-prompts <json>] [--team-id <TEAM>]" >&2
  exit 2
fi

if [ -z "$TEAM_ID" ]; then
  for prof in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.provisionprofile; do
    [ -f "$prof" ] || continue
    cand="$(security cms -D -i "$prof" 2>/dev/null | plutil -extract TeamIdentifier.0 raw - 2>/dev/null || true)"
    if [ -n "$cand" ]; then
      TEAM_ID="$cand"
      break
    fi
  done
fi

if [ -z "$TEAM_ID" ]; then
  echo "ERROR: Could not detect Mac Development Team ID; pass --team-id or set UNPOLAR_DEVELOPMENT_TEAM" >&2
  exit 1
fi

VARIANT_DIR="$OUT_DIR/macos-${VARIANT}"
PROJ_DIR="$VARIANT_DIR/project"
DERIVED_DIR="$VARIANT_DIR/DerivedData"
mkdir -p "$PROJ_DIR" "$DERIVED_DIR"

rm -rf "$PROJ_DIR/macos" "$PROJ_DIR/shared"
cp -R "$SCRIPT_DIR" "$PROJ_DIR/macos"
cp -R "$SCRIPT_DIR/../shared" "$PROJ_DIR/shared"

SPEC_FILE="$PROJ_DIR/macos/project-${VARIANT}.yml"
if [ ! -f "$SPEC_FILE" ]; then
  echo "ERROR: missing spec file $SPEC_FILE" >&2
  exit 1
fi

REF_XCFRAMEWORK="$REPO_ROOT/.build/artifacts/unpolar-inference/LlamaReference/LlamaReference.xcframework"
if [ ! -d "$REF_XCFRAMEWORK" ]; then
  BIN_DIR="$(cd "$REPO_ROOT" && env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build --disable-keychain --show-bin-path 2>/dev/null || true)"
  if [ -n "$BIN_DIR" ]; then
    CANDIDATE="$(dirname "$(dirname "$BIN_DIR")")/artifacts/unpolar-inference/LlamaReference/LlamaReference.xcframework"
    if [ -d "$CANDIDATE" ]; then
      REF_XCFRAMEWORK="$CANDIDATE"
    fi
  fi
fi
if [ "$VARIANT" = "cpu-ref" ] && [ ! -d "$REF_XCFRAMEWORK" ]; then
  echo "ERROR: LlamaReference.xcframework not found (run swift build first)" >&2
  exit 1
fi

# Substitute repo root and xcframework path cleanly in external staging spec before xcodegen.
python3 -c '
import sys
from pathlib import Path
spec = Path(sys.argv[1])
text = spec.read_text(encoding="utf-8")
text = text.replace("$(UNPOLAR_INFERENCE_REPO_ROOT)", sys.argv[2])
text = text.replace("$(UNPOLAR_LLAMA_REFERENCE_XCFRAMEWORK)", sys.argv[3])
spec.write_text(text, encoding="utf-8")
' "$SPEC_FILE" "$REPO_ROOT" "$REF_XCFRAMEWORK"

xcodegen generate \
  --spec "$SPEC_FILE" \
  --project "$PROJ_DIR/macos"

rm -rf "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbe.app" \
       "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbeExtension.appex" \
       "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbeExtXPC.xpc"

xcodebuild \
  -project "$PROJ_DIR/macos/MacOSMetalProbe.xcodeproj" \
  -scheme MacOSMetalProbe \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$DERIVED_DIR" \
  UNPOLAR_DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_ALLOW_ENTITLEMENTS_MODIFICATION=YES \
  build

APP_PATH="$DERIVED_DIR/Build/Products/Release/MacOSMetalProbe.app"
EXT_PATH="$APP_PATH/Contents/PlugIns/MacOSMetalProbeExtension.appex"
EXT_XPC_PATH="$EXT_PATH/Contents/XPCServices/MacOSMetalProbeExtXPC.xpc"

if [ ! -d "$EXT_XPC_PATH" ]; then
  echo "ERROR: Expected ExtXPC at $EXT_XPC_PATH" >&2
  exit 1
fi

TMP_SIGN_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_SIGN_DIR"' EXIT

codesign -dv --extract-certificates="$TMP_SIGN_DIR/cert" "$APP_PATH" 2>/dev/null
SIGN_HASH="$(openssl x509 -inform DER -in "$TMP_SIGN_DIR/cert0" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"

idx=0
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_PATH"; do
  idx=$((idx + 1))
  codesign -d --entitlements - --xml "$bundle" > "$TMP_SIGN_DIR/ent_${idx}.plist" 2>/dev/null
done

RES_DIR="$EXT_XPC_PATH/Contents/Resources"
mkdir -p "$RES_DIR"
for fname in basal-omni-pico-Q8_0.gguf basal.json CALIBRATION.gguf.json CALIBRATION.json chat_template.jinja config.json tokenizer.json tokenizer_config.json; do
  if [ -f "$MODEL_DIR/$fname" ]; then
    rm -f "$RES_DIR/$fname"
    ln "$MODEL_DIR/$fname" "$RES_DIR/$fname" 2>/dev/null || cp "$MODEL_DIR/$fname" "$RES_DIR/$fname"
  fi
done
cp "$REPO_ROOT/bench/fixtures/qualification-fixtures.json" "$RES_DIR/qualification-fixtures.json"
if [ "$VARIANT" = "cpu-ref" ] && { [ -z "$RENDERED_PROMPTS" ] || [ ! -f "$RENDERED_PROMPTS" ]; }; then
  echo "ERROR: --variant cpu-ref requires --rendered-prompts <path> (generate via 'bench render-qual-prompts')" >&2
  exit 1
fi
if [ -n "$RENDERED_PROMPTS" ] && [ -f "$RENDERED_PROMPTS" ]; then
  cp "$RENDERED_PROMPTS" "$RES_DIR/qualification-rendered-prompts.json"
fi

idx=0
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_PATH"; do
  idx=$((idx + 1))
  codesign --force --sign "$SIGN_HASH" --entitlements "$TMP_SIGN_DIR/ent_${idx}.plist" --timestamp=none --generate-entitlement-der "$bundle"
done

codesign --verify --deep --strict "$APP_PATH"
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_PATH"; do
  if ! codesign -d --entitlements :- "$bundle" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
    echo "ERROR: app-sandbox entitlement missing from $bundle" >&2
    exit 1
  fi
done

python3 -c '
import hashlib, json, subprocess, sys
from pathlib import Path

repo, variant, res_dir, derived_dir, ref_xcf, out_file = (
    Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), Path(sys.argv[4]), Path(sys.argv[5]), Path(sys.argv[6])
)

def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
gguf = res_dir / "basal-omni-pico-Q8_0.gguf"
if not gguf.is_file():
    raise SystemExit(f"ERROR: Missing bundled GGUF at {gguf}")
if variant == "cpu-ref":
    linked_runtime = ref_xcf / "macos-arm64" / "libLlamaReference.a"
else:
    linked_runtime = derived_dir / "Build" / "Products" / "Release" / "libLlamaRuntime.a"
    if not linked_runtime.is_file():
        candidates = list(derived_dir.rglob("macos-arm64/libLlamaRuntime.a"))
        if candidates:
            linked_runtime = candidates[0]
if not linked_runtime.is_file():
    raise SystemExit(f"ERROR: Missing linked macOS {variant} runtime archive at {linked_runtime}")

out_file.write_text(json.dumps({
    "source_commit": sha,
    "variant": variant,
    "gguf_bytes": gguf.stat().st_size,
    "gguf_sha256": sha256_file(gguf),
    "runtime_binary_sha256": sha256_file(linked_runtime),
}, indent=2, sort_keys=True) + "\n", encoding="utf-8")
' "$REPO_ROOT" "$VARIANT" "$RES_DIR" "$DERIVED_DIR" "$REF_XCFRAMEWORK" "$VARIANT_DIR/build-provenance.json"

echo "build_macos_qualification: PASS variant=$VARIANT app=$APP_PATH"
