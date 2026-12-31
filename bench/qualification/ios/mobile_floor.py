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
        "found via xcrun devicectl list devices"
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


def discover_reachable_mobile_floor_device(*, require_reachable: bool = True) -> dict[str, Any]:
    """Select one floor-mobile device (iPhone Air first, iPad Air M3 fallback) verifying lockState."""
    ordered = ordered_mobile_floor_devices_from_payload(list_devicectl_devices())
    if not ordered:
        raise RuntimeError(
            f"No paired admitted mobile floor device ({list(MOBILE_FLOOR_PRIORITY)}) "
            "found via xcrun devicectl list devices"
        )
    for cand in ordered:
        if is_device_reachable(cand["core_id"]):
            return cand
    if not require_reachable:
        return ordered[0]
    models = ", ".join(cand["hardware_model"] for cand in ordered)
    raise RuntimeError(
        f"Paired floor-mobile device(s) ({models}) are locked or unreachable via "
        "xcrun devicectl device info lockState; unlock one device or record a blocked history entry."
    )


def main() -> int:
    parser = argparse.ArgumentParser(prog="mobile_floor.py")
    parser.add_argument("--udid", action="store_true", help="Print selected floor-mobile UDID")
    parser.add_argument(
        "--require-reachable",
        action="store_true",
        help="Fail when paired candidates do not answer lockState",
    )
    args = parser.parse_args()
    device = discover_reachable_mobile_floor_device(require_reachable=args.require_reachable)
    if args.udid:
        print(device["udid"] or device["core_id"])
    else:
        print(json.dumps(device, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
