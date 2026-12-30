#!/bin/sh
set -eu

# Build signed iOS qualification app + Metal-free SafariWebExtensionHandler + BenchBundledModel.framework.

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/../../.." && pwd)"
MODEL_DIR=""
OUT_DIR=""
TEAM_ID="${UNPOLAR_DEVELOPMENT_TEAM:-}"
DEVICE_ID="${UNPOLAR_IOS_DEVICE_ID:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --model-dir)
      MODEL_DIR="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --team-id)
      TEAM_ID="$2"
      shift 2
      ;;
    --device-id)
      DEVICE_ID="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "${UNPOLAR_LOCAL_XCFRAMEWORK:-}" = "1" ]; then
  echo "ERROR: UNPOLAR_LOCAL_XCFRAMEWORK=1 is forbidden for iOS qualification builds" >&2
  exit 1
fi

if [ -z "$MODEL_DIR" ] || [ -z "$OUT_DIR" ]; then
  echo "Usage: $0 --model-dir <picot-dir> --out-dir <dir> [--device-id <ID>] [--team-id <TEAM>]" >&2
  exit 2
fi

if [ -z "$TEAM_ID" ]; then
  for prof in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision; do
    [ -f "$prof" ] || continue
    cand="$(security cms -D -i "$prof" 2>/dev/null | plutil -extract TeamIdentifier.0 raw - 2>/dev/null || true)"
    if [ -n "$cand" ]; then
      TEAM_ID="$cand"
      break
    fi
  done
fi

if [ -z "$TEAM_ID" ]; then
  echo "ERROR: Could not detect iOS Development Team ID; pass --team-id or set UNPOLAR_DEVELOPMENT_TEAM" >&2
  exit 1
fi

IOS_DIR="$OUT_DIR/ios-picot"
PROJ_DIR="$IOS_DIR/project"
DERIVED_DIR="$IOS_DIR/DerivedData"
mkdir -p "$PROJ_DIR" "$DERIVED_DIR"

rm -rf "$PROJ_DIR/ios" "$PROJ_DIR/shared"
cp -R "$SCRIPT_DIR" "$PROJ_DIR/ios"
cp -R "$SCRIPT_DIR/../shared" "$PROJ_DIR/shared"

SPEC_FILE="$PROJ_DIR/ios/project.yml"
python3 -c '
import sys
from pathlib import Path
spec = Path(sys.argv[1])
text = spec.read_text(encoding="utf-8")
text = text.replace("$(UNPOLAR_INFERENCE_REPO_ROOT)", sys.argv[2])
spec.write_text(text, encoding="utf-8")
' "$SPEC_FILE" "$REPO_ROOT"

xcodegen generate \
  --spec "$SPEC_FILE" \
  --project "$PROJ_DIR/ios"

if [ -z "$DEVICE_ID" ]; then
  DEVICE_ID="$(python3 -c '
import json, subprocess, tempfile
from pathlib import Path
with tempfile.NamedTemporaryFile(suffix=".json") as tf:
    subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", tf.name], check=True, capture_output=True)
    data = json.loads(Path(tf.name).read_text(encoding="utf-8"))
for dev in (data.get("result") or {}).get("devices") or []:
    hw = dev.get("hardwareProperties") or {}
    conn = dev.get("connectionProperties") or {}
    if hw.get("productType") == "iPad15,3" and conn.get("pairingState") == "paired":
        print(hw.get("udid") or "")
        break
' 2>/dev/null || true)"
fi

DEST="generic/platform=iOS"
if [ -n "$DEVICE_ID" ]; then
  DEST="platform=iOS,id=$DEVICE_ID"
fi

# Dynamically locate local provisioning profiles covering this device UDID (no hardcoded UUIDs).
APP_PROFILE="${UNPOLAR_IOS_APP_PROFILE:-}"
EXT_PROFILE="${UNPOLAR_IOS_EXT_PROFILE:-}"
if [ -z "$APP_PROFILE" ] || [ -z "$EXT_PROFILE" ]; then
  eval "$(python3 -c '
import glob, os, subprocess, sys
device_udid = sys.argv[1]
prof_dir = os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles")
app_prof = ""
ext_prof = ""
for path in sorted(glob.glob(os.path.join(prof_dir, "*.mobileprovision"))):
    xml = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True, text=True).stdout
    if device_udid and device_udid not in xml:
        continue
    name = subprocess.run(["plutil", "-extract", "Name", "raw", "-"], input=xml, capture_output=True, text=True).stdout.strip()
    appid = subprocess.run(["plutil", "-extract", "Entitlements.application-identifier", "raw", "-"], input=xml, capture_output=True, text=True).stdout.strip()
    if appid.endswith(".org.unpolar.HandlerMemoryProbe"):
        app_prof = name
    elif appid.endswith(".org.unpolar.HandlerMemoryProbe.Extension"):
        ext_prof = name
print(f"APP_PROFILE={app_prof!r}")
print(f"EXT_PROFILE={ext_prof!r}")
' "$DEVICE_ID")"
fi

if [ -z "$APP_PROFILE" ] || [ -z "$EXT_PROFILE" ]; then
  echo "ERROR: Could not find iOS provisioning profiles including device $DEVICE_ID" >&2
  exit 1
fi

rm -rf "$DERIVED_DIR/Build/Products/Release-iphoneos/HandlerMemoryProbe.app"

xcodebuild \
  -project "$PROJ_DIR/ios/HandlerMemoryProbe.xcodeproj" \
  -scheme HandlerMemoryProbe \
  -configuration Release \
  -destination "$DEST" \
  -derivedDataPath "$DERIVED_DIR" \
  UNPOLAR_DEVELOPMENT_TEAM="$TEAM_ID" \
  UNPOLAR_IOS_APP_PROFILE="$APP_PROFILE" \
  UNPOLAR_IOS_EXT_PROFILE="$EXT_PROFILE" \
  build-for-testing

APP_PATH="$DERIVED_DIR/Build/Products/Release-iphoneos/HandlerMemoryProbe.app"
EXT_PATH="$APP_PATH/PlugIns/HandlerMemoryProbeExtension.appex"
FW_PATH="$APP_PATH/Frameworks/BenchBundledModel.framework"

if [ ! -d "$FW_PATH" ] || [ ! -d "$EXT_PATH" ]; then
  echo "ERROR: Expected built app/framework/extension under $APP_PATH" >&2
  exit 1
fi

# Extract signing cert and entitlements before populating BenchBundledModel.framework with pico-t (ADR-0064).
TMP_SIGN_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_SIGN_DIR"' EXIT

codesign -dv --extract-certificates="$TMP_SIGN_DIR/cert" "$APP_PATH" 2>/dev/null
SIGN_HASH="$(openssl x509 -inform DER -in "$TMP_SIGN_DIR/cert0" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"

codesign -d --entitlements - --xml "$EXT_PATH" > "$TMP_SIGN_DIR/ent_ext.plist" 2>/dev/null
codesign -d --entitlements - --xml "$APP_PATH" > "$TMP_SIGN_DIR/ent_app.plist" 2>/dev/null

for fname in pico-t-Q8_0.gguf basal.json CALIBRATION.gguf.json CALIBRATION.json chat_template.jinja config.json tokenizer.json tokenizer_config.json; do
  if [ -f "$MODEL_DIR/$fname" ]; then
    rm -f "$FW_PATH/$fname"
    ln "$MODEL_DIR/$fname" "$FW_PATH/$fname" 2>/dev/null || cp "$MODEL_DIR/$fname" "$FW_PATH/$fname"
  fi
done
cp "$REPO_ROOT/bench/fixtures/qualification-fixtures.json" "$FW_PATH/qualification-fixtures.json"

codesign --force --sign "$SIGN_HASH" --timestamp=none "$FW_PATH"
codesign --force --sign "$SIGN_HASH" --entitlements "$TMP_SIGN_DIR/ent_ext.plist" --timestamp=none --generate-entitlement-der "$EXT_PATH"
codesign --force --sign "$SIGN_HASH" --entitlements "$TMP_SIGN_DIR/ent_app.plist" --timestamp=none --generate-entitlement-der "$APP_PATH"

codesign --verify --deep --strict "$APP_PATH"

# PERF-08 mandatory check on the built iOS .app and .appex (zero Metal frameworks or shaders).
python3 "$REPO_ROOT/tools/inference" check-no-metal --ios-bundle "$APP_PATH"

# Record build provenance binding the signed Metal-free bundle to HEAD, linked runtime, and GGUF.
python3 -c '
import hashlib, json, re, subprocess, sys
from pathlib import Path

repo, app_path, derived_dir, out_file = (
    Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
)

def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
gguf = app_path / "Frameworks" / "BenchBundledModel.framework" / "pico-t-Q8_0.gguf"
ext_bin = app_path / "PlugIns" / "HandlerMemoryProbeExtension.appex" / "HandlerMemoryProbeExtension"
app_bin = app_path / "HandlerMemoryProbe"

# Extract exact linked ios-arm64 libLlamaRuntime.a path from Xcode XCBuildData manifest.json.
linked_runtime = None
manifests = sorted(
    (derived_dir / "Build" / "Intermediates.noindex" / "XCBuildData").glob("*/manifest.json"),
    key=lambda p: p.stat().st_mtime,
    reverse=True,
)
for mf in manifests:
    text = mf.read_text(encoding="utf-8", errors="replace")
    m = re.search(r"\"([^\"]+/ios-arm64/libLlamaRuntime\.a)\"", text)
    if m:
        cand = Path(m.group(1))
        if cand.is_file():
            linked_runtime = cand
            break
if linked_runtime is None:
    raise SystemExit("ERROR: Could not locate linked ios-arm64/libLlamaRuntime.a in XCBuildData")

out_file.write_text(json.dumps({
    "source_commit": sha,
    "gguf_sha256": sha256_file(gguf),
    "runtime_binary_sha256": sha256_file(linked_runtime),
    "extension_binary_sha256": sha256_file(ext_bin),
    "app_binary_sha256": sha256_file(app_bin),
    "no_metal_verified": True,
}, indent=2, sort_keys=True) + "\n", encoding="utf-8")
' "$REPO_ROOT" "$APP_PATH" "$DERIVED_DIR" "$IOS_DIR/build-provenance.json"

echo "build_ios_qualification: PASS app=$APP_PATH"
