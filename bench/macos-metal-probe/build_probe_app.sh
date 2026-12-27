#!/bin/sh
set -eu

# Generate and build signed sandboxed MacOSMetalProbe.app (+ .appex + .xpc) on external storage.

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
VARIANT="default"
LLAMA_OUT_DIR=""
MODEL_PATH=""
BUILD_OUT_DIR=""
TEAM_ID="${UNPOLAR_DEVELOPMENT_TEAM:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --variant)
      VARIANT="$2"
      shift 2
      ;;
    --llama-dir)
      LLAMA_OUT_DIR="$2"
      shift 2
      ;;
    --model-path)
      MODEL_PATH="$2"
      shift 2
      ;;
    --out-dir)
      BUILD_OUT_DIR="$2"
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

if [ -z "$LLAMA_OUT_DIR" ] || [ -z "$MODEL_PATH" ] || [ -z "$BUILD_OUT_DIR" ]; then
  echo "Usage: $0 --variant <default|no-residency> --llama-dir <dir> --model-path <gguf> --out-dir <dir> [--team-id <TEAM>]" >&2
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

VARIANT_DIR="$BUILD_OUT_DIR/app-${VARIANT}"
PROJ_DIR="$VARIANT_DIR/project"
DERIVED_DIR="$VARIANT_DIR/DerivedData"
mkdir -p "$PROJ_DIR" "$DERIVED_DIR"

# Copy tiny probe sources to external project dir so XcodeGen never writes generated Info.plists into git.
rm -rf "$PROJ_DIR/Apple" "$PROJ_DIR/Native"
cp -R "$SCRIPT_DIR/Apple" "$PROJ_DIR/Apple"
cp -R "$SCRIPT_DIR/Native" "$PROJ_DIR/Native"

xcodegen generate \
  --spec "$PROJ_DIR/Apple/project.yml" \
  --project "$PROJ_DIR/Apple"

# Remove stale hardlinked models from previous Products so xcodebuild builtin-copy never byte-copies 812 MB.
rm -rf "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbe.app" \
       "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbeExtension.appex" \
       "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbeAppXPC.xpc" \
       "$DERIVED_DIR/Build/Products/Release/MacOSMetalProbeExtXPC.xpc"

xcodebuild \
  -project "$PROJ_DIR/Apple/MacOSMetalProbe.xcodeproj" \
  -scheme MacOSMetalProbe \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$DERIVED_DIR" \
  UNPOLAR_DEVELOPMENT_TEAM="$TEAM_ID" \
  UNPOLAR_LLAMA_INCLUDE_DIR="$LLAMA_OUT_DIR/include" \
  UNPOLAR_LLAMA_LIB_DIR="$LLAMA_OUT_DIR/lib-${VARIANT}" \
  UNPOLAR_PROBE_MODEL_PATH="$MODEL_PATH" \
  CODE_SIGN_ALLOW_ENTITLEMENTS_MODIFICATION=YES \
  build

APP_PATH="$DERIVED_DIR/Build/Products/Release/MacOSMetalProbe.app"
if [ ! -d "$APP_PATH" ]; then
  echo "ERROR: Expected built app at $APP_PATH" >&2
  exit 1
fi

EXT_PATH="$APP_PATH/Contents/PlugIns/MacOSMetalProbeExtension.appex"
APP_XPC_PATH="$APP_PATH/Contents/XPCServices/MacOSMetalProbeAppXPC.xpc"
EXT_XPC_PATH="$EXT_PATH/Contents/XPCServices/MacOSMetalProbeExtXPC.xpc"

# Extract exact signing identity and Xcode-compiled entitlements (including provisioning profile
# entitlements) before hardlinking the verified 812 MB model and re-signing inside-out.
TMP_SIGN_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_SIGN_DIR"' EXIT

codesign -dv --extract-certificates="$TMP_SIGN_DIR/cert" "$APP_PATH" 2>/dev/null
SIGN_HASH="$(openssl x509 -inform DER -in "$TMP_SIGN_DIR/cert0" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
if [ -z "$SIGN_HASH" ]; then
  echo "ERROR: Could not extract signing certificate SHA-1 from $APP_PATH" >&2
  exit 1
fi

idx=0
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_XPC_PATH" "$APP_PATH"; do
  idx=$((idx + 1))
  codesign -d --entitlements - --xml "$bundle" > "$TMP_SIGN_DIR/ent_${idx}.plist" 2>/dev/null
done

# Hardlink the verified 812 MB model into final bundle Resources (0 extra APFS bytes).
for bundle in "$EXT_XPC_PATH" "$APP_XPC_PATH" "$EXT_PATH"; do
  mkdir -p "$bundle/Contents/Resources"
  rm -f "$bundle/Contents/Resources/basal-omni-pico-Q8_0.gguf"
  ln "$MODEL_PATH" "$bundle/Contents/Resources/basal-omni-pico-Q8_0.gguf" 2>/dev/null || \
    cp "$MODEL_PATH" "$bundle/Contents/Resources/basal-omni-pico-Q8_0.gguf"
done

idx=0
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_XPC_PATH" "$APP_PATH"; do
  idx=$((idx + 1))
  codesign --force --sign "$SIGN_HASH" --entitlements "$TMP_SIGN_DIR/ent_${idx}.plist" --timestamp=none --generate-entitlement-der "$bundle"
done

codesign --verify --deep --strict "$APP_PATH"
for bundle in "$EXT_XPC_PATH" "$EXT_PATH" "$APP_XPC_PATH" "$APP_PATH"; do
  if ! codesign -d --entitlements :- "$bundle" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
    echo "ERROR: app-sandbox entitlement missing from $bundle" >&2
    exit 1
  fi
done
echo "build_probe_app: PASS variant=$VARIANT app=$APP_PATH"
