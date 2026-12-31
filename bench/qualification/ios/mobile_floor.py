#!/usr/bin/env python3
"""Shared ADR-0099 physical floor-mobile discovery for iOS qualification scripts."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

# Exact admitted >= 8 GiB mobile floor models in ADR-0099 priority order.
MOBILE_FLOOR_PRIORITY: tuple[str, ...] = ("iPhone18,4", "iPad15,3")
ADMITTED_MOBILE_FLOOR_MODELS: dict[str, int] = {
    "iPhone18,4": 12,
    "iPad15,3": 8,
}
MOBILE_FLOOR_DEFAULT_NAMES: dict[str, str] = {
    "iPhone18,4": "iPhone Air",
    "iPad15,3": "iPad Air 11-inch (M3)",
}
LOCAL_TARGET_DEVICE_FILE = "target-device.local.json"
SHARED_BUILD_PROVENANCE_KEYS: tuple[str, ...] = (
    "source_commit",
    "gguf_bytes",
    "gguf_sha256",
    "runtime_binary_sha256",
    "extension_binary_sha256",
    "app_binary_sha256",
    "no_metal_verified",
)


def sanitize_shared_build_provenance(raw: dict[str, Any] | None) -> dict[str, Any] | None:
    """Keep only allowlisted shareable provenance fields so device IDs never leak into reports."""
    if not isinstance(raw, dict):
        return None
    return {k: raw[k] for k in SHARED_BUILD_PROVENANCE_KEYS if k in raw}


def ordered_mobile_floor_devices_from_payload(data: dict[str, Any]) -> list[dict[str, Any]]:
    """Return paired admitted >= 8 GiB mobile floor devices ordered iPhone Air first, iPad Air M3 fallback."""
    devices = (data.get("result") or {}).get("devices") or []
    priority = {model: idx for idx, model in enumerate(MOBILE_FLOOR_PRIORITY)}
    candidates: list[tuple[int, dict[str, Any]]] = []
    for dev in devices:
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        props = dev.get("deviceProperties") or {}
        product_type = str(hw.get("productType") or "")
        pairing = str(conn.get("pairingState") or "")
        if product_type not in ADMITTED_MOBILE_FLOOR_MODELS or pairing != "paired":
            continue
        if str(conn.get("tunnelState") or "") == "unavailable":
            continue
        if str(props.get("developerModeStatus") or "") != "enabled":
            continue
        candidates.append(
            (
                priority.get(product_type, len(MOBILE_FLOOR_PRIORITY)),
                {
                    "core_id": str(dev.get("identifier") or ""),
                    "udid": str(hw.get("udid") or ""),
                    "hardware_model": product_type,
                    "marketing_name": str(
                        hw.get("marketingName") or MOBILE_FLOOR_DEFAULT_NAMES[product_type]
                    ),
                    "device_ram_gib": ADMITTED_MOBILE_FLOOR_MODELS[product_type],
                    "os_version": str(props.get("osVersionNumber") or "unknown"),
                    "os_build": str(props.get("osBuildUpdate") or "unknown"),
                },
            )
        )
    candidates.sort(key=lambda item: item[0])
    return [entry for _, entry in candidates]


def discover_mobile_floor_device_from_payload(data: dict[str, Any]) -> dict[str, Any]:
    """Select one admitted >= 8 GiB mobile floor device strictly by exact hardware model."""
    ordered = ordered_mobile_floor_devices_from_payload(data)
    if ordered:
        return ordered[0]
    raise RuntimeError(
        f"No paired admitted mobile floor device ({list(MOBILE_FLOOR_PRIORITY)}) "
        "with Developer Mode enabled found via xcrun devicectl list devices"
    )


def is_device_reachable(core_id: str) -> bool:
    """Return True when the paired physical device answers devicectl lockState and is unlocked."""
    if not core_id:
        return False
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-floor-lock-", suffix=".json", delete=False
    ) as tf:
        lock_json = Path(tf.name)
    try:
        proc = subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "info",
                "lockState",
                "--device",
                core_id,
                "--json-output",
                str(lock_json),
            ],
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0 or not lock_json.is_file():
            return False
        res = (json.loads(lock_json.read_text(encoding="utf-8")).get("result") or {})
        return res.get("passcodeRequired") is not True
    finally:
        lock_json.unlink(missing_ok=True)


def parse_eligible_ios_destination_ids(showdestinations_output: str) -> set[str]:
    """Extract eligible physical iOS destination IDs from xcodebuild -showdestinations output."""
    eligible: set[str] = set()
    in_ineligible = False
    for raw_line in showdestinations_output.splitlines():
        line = raw_line.strip()
        if line.startswith("Ineligible destinations"):
            in_ineligible = True
            continue
        if line.startswith("Available destinations"):
            in_ineligible = False
            continue
        if in_ineligible or "platform:iOS," not in line:
            continue
        for part in line.strip("{}").split(","):
            token = part.strip()
            if token.startswith("id:"):
                dest_id = token[3:].strip()
                if dest_id and "placeholder" not in dest_id.lower():
                    eligible.add(dest_id)
    return eligible


def is_ddi_metadata_ready(payload: dict[str, Any]) -> bool:
    """Return True only when devicectl ddiServices reports usable and compatible DDI metadata."""
    res = payload.get("result")
    if not isinstance(res, dict):
        return False
    meta = res.get("ddiMetadata")
    if not isinstance(meta, dict):
        return False
    return meta.get("isUsable") is True and meta.get("contentIsCompatible") is True


def is_device_xcode_eligible(
    core_id: str,
    udid: str,
    *,
    project_path: Path | None = None,
    scheme: str | None = None,
) -> bool:
    """Return True when DDI metadata confirms usable/compatible services and (if given) Xcode accepts the device."""
    if not core_id:
        return False
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-floor-ddi-", suffix=".json", delete=False
    ) as tf:
        ddi_json = Path(tf.name)
    try:
        proc = subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "info",
                "ddiServices",
                "--device",
                core_id,
                "--json-output",
                str(ddi_json),
            ],
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0 or not ddi_json.is_file():
            return False
        try:
            ddi_payload = json.loads(ddi_json.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return False
        if not is_ddi_metadata_ready(ddi_payload):
            return False
    finally:
        ddi_json.unlink(missing_ok=True)

    if project_path is not None or scheme is not None:
        if project_path is None or not scheme or not project_path.exists():
            return False
        dest_proc = subprocess.run(
            [
                "xcodebuild",
                "-project",
                str(project_path),
                "-scheme",
                scheme,
                "-showdestinations",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if dest_proc.returncode != 0:
            return False
        eligible_ids = parse_eligible_ios_destination_ids(
            f"{dest_proc.stdout}\n{dest_proc.stderr}"
        )
        return any(ident and ident in eligible_ids for ident in (udid, core_id))
    return True


def list_devicectl_devices() -> dict[str, Any]:
    """Query xcrun devicectl list devices as JSON."""
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-floor-devicectl-", suffix=".json", delete=False
    ) as tf:
        tmp_json = Path(tf.name)
    try:
        subprocess.run(
            ["xcrun", "devicectl", "list", "devices", "--json-output", str(tmp_json)],
            check=True,
            capture_output=True,
        )
        return json.loads(tmp_json.read_text(encoding="utf-8"))
    finally:
        tmp_json.unlink(missing_ok=True)


def read_local_target_device_id(ios_dir: Path) -> str | None:
    """Return target_device_id recorded in local-only target-device.local.json (never shared reports)."""
    local_path = ios_dir / LOCAL_TARGET_DEVICE_FILE
    if not local_path.is_file():
        return None
    try:
        data = json.loads(local_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    val = str(data.get("target_device_id") or "").strip()
    return val or None


def discover_reachable_mobile_floor_device(
    *,
    require_reachable: bool = True,
    project_path: Path | None = None,
    scheme: str | None = None,
    pinned_device_id: str | None = None,
) -> dict[str, Any]:
    """Select one floor-mobile device (iPhone Air first, iPad Air M3 fallback) verifying lockState & Xcode eligibility."""
    ordered = ordered_mobile_floor_devices_from_payload(list_devicectl_devices())
    if pinned_device_id:
        ordered = [
            cand
            for cand in ordered
            if pinned_device_id in (cand["udid"], cand["core_id"])
        ]
        if not ordered:
            raise RuntimeError(
                f"Pinned signed floor-mobile device '{pinned_device_id}' is not paired or has Developer Mode disabled."
            )
    if not ordered:
        raise RuntimeError(
            f"No paired admitted mobile floor device ({list(MOBILE_FLOOR_PRIORITY)}) "
            "with Developer Mode enabled found via xcrun devicectl list devices"
        )
    for cand in ordered:
        if not is_device_reachable(cand["core_id"]):
            continue
        if not is_device_xcode_eligible(
            cand["core_id"], cand["udid"], project_path=project_path, scheme=scheme
        ):
            continue
        return cand
    if not require_reachable:
        return ordered[0]
    models = ", ".join(cand["hardware_model"] for cand in ordered)
    raise RuntimeError(
        f"Paired floor-mobile device(s) ({models}) are locked, unreachable, or ineligible for Xcode "
        "(lockState / ddiServices / -showdestinations); unlock/prepare one device or record a blocked history entry."
    )


def resolve_signed_build_device(
    ios_dir: Path,
    *,
    override_device_id: str | None = None,
    project_path: Path | None = None,
    scheme: str | None = None,
) -> dict[str, Any]:
    """Resolve the device bound to a built bundle, requiring a local pin and generated .xcodeproj."""
    recorded_id = read_local_target_device_id(ios_dir)
    if not recorded_id:
        raise RuntimeError(
            f"Missing or unreadable local device pin {ios_dir / LOCAL_TARGET_DEVICE_FILE}; "
            "rebuild with build_ios_qualification.sh or --model-dir before running."
        )
    if project_path is None or not project_path.exists() or not scheme:
        raise RuntimeError(
            f"Missing generated Xcode project ({project_path}) required for -showdestinations "
            "validation; rebuild with build_ios_qualification.sh or --model-dir before running."
        )
    device = discover_reachable_mobile_floor_device(
        require_reachable=True,
        project_path=project_path,
        scheme=scheme,
        pinned_device_id=recorded_id,
    )
    if override_device_id and override_device_id not in (
        device["udid"],
        device["core_id"],
    ):
        raise RuntimeError(
            "Requested --device-id conflicts with the device signed in target-device.local.json; "
            "rebuild with --model-dir to target a different floor-mobile device."
        )
    return device


def main() -> int:
    parser = argparse.ArgumentParser(prog="mobile_floor.py")
    parser.add_argument("--udid", action="store_true", help="Print selected floor-mobile UDID")
    parser.add_argument(
        "--require-reachable",
        action="store_true",
        help="Fail when paired candidates do not answer lockState or fail Xcode eligibility",
    )
    parser.add_argument("--project", type=Path, default=None, help="Optional .xcodeproj for -showdestinations check")
    parser.add_argument("--scheme", type=str, default=None, help="Optional Xcode scheme for -showdestinations check")
    parser.add_argument("--device-id", type=str, default=None, help="Optional pinned UDID or CoreDevice ID")
    args = parser.parse_args()
    device = discover_reachable_mobile_floor_device(
        require_reachable=args.require_reachable,
        project_path=args.project,
        scheme=args.scheme,
        pinned_device_id=args.device_id,
    )
    if args.udid:
        print(device["udid"] or device["core_id"])
    else:
        print(json.dumps(device, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
