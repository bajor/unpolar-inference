#!/usr/bin/env python3
"""Run the 078 floor-mobile qualification suite inside Mobile Safari on floor-mobile (iPhone Air first, iPad Air M3 fallback)."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent))
sys.path.insert(0, str(SCRIPT_DIR))

from device_lock import device_lock
from mobile_floor import (
    MOBILE_FLOOR_PRIORITY,
    discover_reachable_mobile_floor_device,
    resolve_signed_build_device,
    sanitize_shared_build_provenance,
)


def _discover_floor_mobile(
    *,
    ios_dir: Path | None = None,
    project_path: Path | None = None,
    override_device_id: str | None = None,
) -> tuple[str, str, str, str, str, str]:
    """Dynamically locate one reachable Xcode-eligible floor-mobile device (iPhone Air first, iPad Air M3 fallback)."""
    scheme = "HandlerMemoryProbe" if project_path is not None else None
    if ios_dir is not None:
        dev = resolve_signed_build_device(
            ios_dir,
            override_device_id=override_device_id,
            project_path=project_path,
            scheme=scheme,
        )
    else:
        dev = discover_reachable_mobile_floor_device(
            require_reachable=True,
            project_path=project_path,
            scheme=scheme,
            pinned_device_id=override_device_id,
        )
    return (
        dev["core_id"],
        dev["udid"],
        dev["hardware_model"],
        dev["marketing_name"],
        dev["os_version"],
        dev["os_build"],
    )


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_ios_qualification.py")
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--raw-out-dir", type=Path, required=True)
    parser.add_argument("--out-json", type=Path, required=True)
    parser.add_argument("--model-dir", type=Path, default=None, help="Optional pico-t dir to build under device_lock before running")
    parser.add_argument("--device-id", type=str, default=None, help="Optional pinned UDID or CoreDevice ID matching the signed build")
    args = parser.parse_args()

    ios_dir = args.build_dir / "ios-picot"
    derived_dir = ios_dir / "DerivedData"
    app_path = derived_dir / "Build" / "Products" / "Release-iphoneos" / "HandlerMemoryProbe.app"
    project_path = ios_dir / "project" / "ios" / "HandlerMemoryProbe.xcodeproj"

    args.raw_out_dir.mkdir(parents=True, exist_ok=True)
    run_started_epoch = time.time() - 5.0

    with device_lock("floor-mobile"):
        if args.model_dir is not None:
            build_cmd = [
                "sh",
                str(SCRIPT_DIR / "build_ios_qualification.sh"),
                "--model-dir",
                str(args.model_dir),
                "--out-dir",
                str(args.build_dir),
            ]
            if args.device_id:
                build_cmd.extend(["--device-id", args.device_id])
            subprocess.run(build_cmd, check=True)

        core_id, udid, hardware_model, marketing_name, os_ver, os_build = _discover_floor_mobile(
            ios_dir=ios_dir,
            project_path=project_path,
            override_device_id=args.device_id,
        )
        dest_id = udid or core_id

        xctestrun_candidates = sorted(
            (derived_dir / "Build" / "Products").glob("HandlerMemoryProbe*.xctestrun")
        )
        if not xctestrun_candidates:
            raise RuntimeError(f"Missing .xctestrun under {derived_dir / 'Build/Products'}")
        xctestrun = xctestrun_candidates[-1]

        # Install the signed app carrying embedded BenchBundledModel.framework (with pico-t-Q8_0.gguf).
        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", core_id, str(app_path)],
            check=True,
        )

        # Execute each Mobile Safari qualification test in its own short xcodebuild invocation.
        # Timeout (210 s) exceeds the UITest 180 s step timeout; non-zero exit fails loudly (B4).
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
                rc = proc.wait(timeout=210)
            except subprocess.TimeoutExpired as exc:
                proc.terminate()
                proc.wait(timeout=10)
                raise RuntimeError(f"iOS qualification step {method} timed out after 210s (B4)") from exc
            if rc != 0:
                raise RuntimeError(f"iOS qualification step {method} failed with exit code {rc} (B4)")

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
        if export_dir.exists():
            subprocess.run(["rm", "-rf", str(export_dir)], check=True)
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
        if p.stat().st_mtime < run_started_epoch:
            raise RuntimeError(f"Stale iOS telemetry file predates this run: {p}")
        parsed = json.loads(p.read_text(encoding="utf-8"))
        if parsed.get("status") != "ok":
            raise RuntimeError(f"iOS telemetry file {name} did not succeed: {parsed}")
        return parsed

    prov_path = args.build_dir / "ios-picot" / "build-provenance.json"
    raw_prov = json.loads(prov_path.read_text(encoding="utf-8")) if prov_path.is_file() else None
    build_prov = sanitize_shared_build_provenance(raw_prov)
    git_sha = subprocess.check_output(
        ["git", "-C", str(SCRIPT_DIR.parents[2]), "rev-parse", "--verify", "HEAD^{commit}"],
        text=True,
    ).strip()

    summary = {
        "schema": 1,
        "source_commit": git_sha,
        "measured_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hardware_model": hardware_model,
        "marketing_name": marketing_name,
        "os_version": os_ver,
        "os_build": os_build,
        "build_provenance": build_prov,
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
