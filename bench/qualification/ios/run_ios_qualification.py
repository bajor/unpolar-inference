#!/usr/bin/env python3
"""Run the 078 floor-mobile qualification suite inside Mobile Safari on paired iPad Air M3."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent))

from device_lock import device_lock


def _discover_ipad_air_m3() -> tuple[str, str, str, str]:
    """Dynamically locate the paired iPad Air M3 (iPad15,3) via devicectl; never hardcode UDIDs."""
    tmp_json = Path("/tmp/unpolar-078-devicectl-list.json")
    subprocess.run(
        ["xcrun", "devicectl", "list", "devices", "--json-output", str(tmp_json)],
        check=True,
        capture_output=True,
    )
    data = json.loads(tmp_json.read_text(encoding="utf-8"))
    tmp_json.unlink(missing_ok=True)
    devices = (data.get("result") or {}).get("devices") or []
    for dev in devices:
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        props = dev.get("deviceProperties") or {}
        product_type = str(hw.get("productType") or "")
        marketing = str(hw.get("marketingName") or "")
        pairing = str(conn.get("pairingState") or "")
        if product_type == "iPad15,3" or "iPad Air" in marketing:
            if pairing != "paired":
                continue
            udid = str(hw.get("udid") or "")
            core_id = str(dev.get("identifier") or "")
            os_ver = str(props.get("osVersionNumber") or "unknown")
            os_build = str(props.get("osBuildUpdate") or "unknown")
            return core_id, udid, os_ver, os_build
    raise RuntimeError("No paired iPad Air M3 (iPad15,3) found via xcrun devicectl list devices")


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_ios_qualification.py")
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--raw-out-dir", type=Path, required=True)
    parser.add_argument("--out-json", type=Path, required=True)
    args = parser.parse_args()

    ios_dir = args.build_dir / "ios-picot"
    derived_dir = ios_dir / "DerivedData"
    app_path = derived_dir / "Build" / "Products" / "Release-iphoneos" / "HandlerMemoryProbe.app"
    xctestrun_candidates = sorted(
        (derived_dir / "Build" / "Products").glob("HandlerMemoryProbe*.xctestrun")
    )
    if not xctestrun_candidates:
        raise RuntimeError(f"Missing .xctestrun under {derived_dir / 'Build/Products'}")
    xctestrun = xctestrun_candidates[-1]

    args.raw_out_dir.mkdir(parents=True, exist_ok=True)

    with device_lock("floor-mobile"):
        core_id, udid, os_ver, os_build = _discover_ipad_air_m3()
        dest_id = udid or core_id

        # Install the signed app carrying embedded BenchBundledModel.framework (with pico-t-Q8_0.gguf).
        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", core_id, str(app_path)],
            check=True,
        )

        # Execute each Mobile Safari qualification test in its own short xcodebuild invocation
        # (< 60s each) so iPadOS never background-terminates the XCTest runner mid-suite.
        # Export uses devicectl process launch of the containing app so telemetry is copied from
        # the App Group into Documents/export/qualify-078/ (never appGroupDataContainer).
        test_methods = [
            "test01PingTokenizerMismatchAndStateReuse",
            "test02QualifyFreshPIDRun1",
            "test03QualifyFreshPIDRun2",
            "test04QualifyFreshPIDRun3",
        ]
        for idx, method in enumerate(test_methods, start=1):
            step_xcresult = args.raw_out_dir / f"ios-qualification-{idx:02d}-{method}.xcresult"
            if step_xcresult.exists():
                subprocess.run(["rm", "-rf", str(step_xcresult)], check=True)
            proc = subprocess.Popen(
                [
                    "xcodebuild",
                    "test-without-building",
                    "-xctestrun",
                    str(xctestrun),
                    "-destination",
                    f"platform=iOS,id={dest_id}",
                    "-resultBundlePath",
                    str(step_xcresult),
                    f"-only-testing:HandlerMemoryProbeUITests/QualificationIOSUITests/{method}",
                ],
                stdin=subprocess.DEVNULL,
            )
            try:
                proc.wait(timeout=120)
            except subprocess.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=10)

        subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "process",
                "launch",
                "--device",
                core_id,
                "--terminate-existing",
                "org.unpolar.HandlerMemoryProbe",
            ],
            check=True,
        )
        time.sleep(4.0)

        # Export raw .appex JSON telemetry via containing app Documents/export/ + appDataContainer.
        export_dir = args.raw_out_dir / "exported"
        export_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "copy",
                "from",
                "--device",
                core_id,
                "--domain-type",
                "appDataContainer",
                "--domain-identifier",
                "org.unpolar.HandlerMemoryProbe",
                "--source",
                "Documents/export/qualify-078",
                "--destination",
                str(export_dir),
            ],
            check=True,
        )

    qual_dir = export_dir / "qualify-078"
    if not qual_dir.is_dir():
        qual_dir = export_dir

    def _load(name: str) -> dict[str, Any]:
        p = qual_dir / name
        if not p.is_file():
            raise RuntimeError(f"Missing exported iOS telemetry file: {p}")
        return json.loads(p.read_text(encoding="utf-8"))

    summary = {
        "schema": 1,
        "measured_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hardware_model": "iPad15,3",
        "marketing_name": "iPad Air 11-inch (M3)",
        "os_version": os_ver,
        "os_build": os_build,
        "ping": _load("ios-00-ping.json"),
        "tokenizer_mismatch": _load("ios-01-tokenizer-mismatch.json"),
        "state_reuse_check": _load("ios-02-state-reuse.json"),
        "completions": [
            _load("ios-03-run-1.json"),
            _load("ios-03-run-2.json"),
            _load("ios-03-run-3.json"),
        ],
    }
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"run_ios_qualification: DONE -> {args.out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
