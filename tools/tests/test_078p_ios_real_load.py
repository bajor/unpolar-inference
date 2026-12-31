"""Task 078p / 078p-bdd Python tests: script CLI parsing, device match, and Jetsam victim audit."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
DRIVER_PATH = (
    REPO_ROOT / "bench" / "qualification" / "ios" / "run_ios_real_load_qualification.py"
)
SCRIPT_PATH = REPO_ROOT / "bench" / "scripts" / "run-ios-real-load-qualification.sh"


def _load_driver():
    spec = importlib.util.spec_from_file_location("run_ios_real_load_qualification", DRIVER_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


class Test078pIOSRealLoadRunner(unittest.TestCase):
    """@task-078p @REQ-EFFICIENCY runner range parsing, exact hardware match, and crash-log audit."""

    def test_parse_range_arg_accepts_ranges_and_rejects_invalid(self) -> None:
        driver = _load_driver()
        self.assertEqual(driver.parse_range_arg("12-15", "tabs"), (12, 15))
        self.assertEqual(driver.parse_range_arg("3-5", "filters"), (3, 5))
        self.assertEqual(driver.parse_range_arg("14", "tabs"), (14, 14))
        with self.assertRaises(ValueError):
            driver.parse_range_arg("15-12", "tabs")
        with self.assertRaises(ValueError):
            driver.parse_range_arg("0", "posts")

    def test_exact_admitted_hardware_model_rejects_older_ipad_air(self) -> None:
        driver = _load_driver()
        payload = {
            "result": {
                "devices": [
                    {
                        "identifier": "old-air-id",
                        "hardwareProperties": {
                            "productType": "iPad13,1",
                            "marketingName": "iPad Air (4th generation)",
                            "udid": "OLD-UDID",
                        },
                        "connectionProperties": {"pairingState": "paired"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "18.0",
                            "osBuildUpdate": "22A",
                        },
                    },
                    {
                        "identifier": "m3-air-id",
                        "hardwareProperties": {
                            "productType": "iPad15,3",
                            "marketingName": "iPad Air 11-inch (M3)",
                            "udid": "M3-UDID",
                        },
                        "connectionProperties": {"pairingState": "paired"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                ]
            }
        }
        selected = driver.discover_mobile_floor_device_from_payload(payload)
        self.assertEqual(selected["hardware_model"], "iPad15,3")
        self.assertEqual(selected["device_ram_gib"], 8)

    def test_mobile_floor_prefers_iphone_air_before_ipad_air_m3(self) -> None:
        """@ADR-0099: When both iPhone Air (iPhone18,4) and iPad Air M3 (iPad15,3) are paired, iPhone Air wins."""
        driver = _load_driver()
        payload = {
            "result": {
                "devices": [
                    {
                        "identifier": "m3-air-id",
                        "hardwareProperties": {
                            "productType": "iPad15,3",
                            "marketingName": "iPad Air 11-inch (M3)",
                            "udid": "M3-UDID",
                        },
                        "connectionProperties": {"pairingState": "paired"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                    {
                        "identifier": "iphone-air-id",
                        "hardwareProperties": {
                            "productType": "iPhone18,4",
                            "marketingName": "iPhone Air",
                            "udid": "IPHONE-UDID",
                        },
                        "connectionProperties": {"pairingState": "paired"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                ]
            }
        }
        selected = driver.discover_mobile_floor_device_from_payload(payload)
        self.assertEqual(selected["hardware_model"], "iPhone18,4")
        self.assertEqual(selected["device_ram_gib"], 12)

    def test_crash_log_diff_and_jetsam_victim_vs_bystander(self) -> None:
        driver = _load_driver()
        old_log = {
            "name": "JetsamEvent-old.ips",
            "relativePath": "JetsamEvent-old.ips",
            "resources": {"isDirectory": False},
            "metadata": {"size": 100, "lastModDate": "2026-12-01T00:00:00Z"},
        }
        new_log = {
            "name": "JetsamEvent-2026-12-30.ips",
            "relativePath": "JetsamEvent-2026-12-30.ips",
            "resources": {"isDirectory": False},
            "metadata": {"size": 4200, "lastModDate": "2026-12-30T12:00:00Z"},
        }
        before = driver.parse_crash_log_snapshot({"result": {"files": [old_log]}})
        after = driver.parse_crash_log_snapshot({"result": {"files": [old_log, new_log]}})
        self.assertEqual(driver.diff_crash_logs(before, after), ["JetsamEvent-2026-12-30.ips"])

        # Living handler listed in JetsamEvent where an unrelated app was killed must NOT flag.
        bystander_ips = json.dumps({"bug_type": "298"}) + "\n" + json.dumps(
            {
                "processes": [
                    {"name": "UnrelatedGame", "pid": 9999, "reason": "vm-pageshortage"},
                    {"name": "HandlerMemoryProbeExtension", "pid": 1597},
                ]
            }
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30.ips", bystander_ips, measured_pids={1597}
            ),
            (False, False, False),
        )

        # Handler killed with per-process-limit must flag both jetsam_kills and unmatched.
        victim_ips = json.dumps({"bug_type": "298"}) + "\n" + json.dumps(
            {
                "processes": [
                    {
                        "name": "HandlerMemoryProbeExtension",
                        "pid": 1597,
                        "reason": "per-process-limit",
                    }
                ]
            }
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30.ips", victim_ips, measured_pids={1597}
            ),
            (True, True, False),
        )

        # Truncated or header-only JetsamEvent must fail audit rather than silently passing.
        truncated_ips = json.dumps({"bug_type": "298"}) + "\n{\"processes\": ["
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30-trunc.ips", truncated_ips, measured_pids={1597}
            ),
            (True, True, True),
        )
        header_only_ips = json.dumps({"bug_type": "298"}) + "\n"
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30-hdr.ips", header_only_ips, measured_pids={1597}
            ),
            (True, True, True),
        )

        # Empty or malformed JetsamEvent logs must fail audit as unreadable.
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30-empty.ips", "", measured_pids={1597}
            ),
            (True, True, True),
        )
        null_proc_ips = json.dumps({"bug_type": "298"}) + "\n" + json.dumps({"processes": [None]})
        self.assertEqual(
            driver.inspect_crash_log_text(
                "JetsamEvent-2026-12-30-null.ips", null_proc_ips, measured_pids={1597}
            ),
            (True, True, True),
        )

        # Unrelated Apple .ips v1 diagnostic (JSON header + plain-text body) must NOT fail.
        lsd_ips = (
            json.dumps({"bug_type": "145", "app_name": "lsd", "name": "lsd"})
            + "\nDate/Time: 2026-12-30 15:29:07 +0100\nCommand: lsd\nPID: 119\n"
            + "Event: disk writes\nAction taken: none\n"
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "lsd.diskwrites_resource-2026-12-30-152907.ips", lsd_ips, measured_pids={1597}
            ),
            (False, False, False),
        )

        # Nonfatal bug_type 145 resource diagnostic for our handler (Action taken: none) is NOT a termination.
        nonfatal_handler_ips = (
            json.dumps(
                {
                    "bug_type": "145",
                    "app_name": "HandlerMemoryProbeExtension",
                    "name": "HandlerMemoryProbeExtension",
                }
            )
            + "\nDate/Time: 2026-12-30 15:29:07 +0100\nCommand: HandlerMemoryProbeExtension\n"
            + "PID: 1597\nEvent: disk writes\nAction taken:     none\n"
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "handler.diskwrites_resource-2026-12-30.ips",
                nonfatal_handler_ips,
                measured_pids={1597},
            ),
            (False, False, False),
        )

        # Fatal termination / killed resource report naming our target PID MUST flag unmatched termination.
        target_killed_ips = (
            json.dumps({"bug_type": "145", "app_name": "Unknown", "name": "Unknown"})
            + "\nDate/Time: 2026-12-30 15:29:07 +0100\nCommand: Unknown\nPID: 1597\n"
            + "Event: cpu usage\nAction taken: Process killed\n"
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "target.resource-2026-12-30.ips", target_killed_ips, measured_pids={1597}
            ),
            (False, True, False),
        )

        # Truncated JSON body in a non-Jetsam .ips must flag parse_failed.
        trunc_crash = json.dumps({"bug_type": "309"}) + "\n{\"procName\": \"Handler"
        self.assertEqual(
            driver.inspect_crash_log_text(
                "crash-2026-12-30.ips", trunc_crash, measured_pids={1597}
            ),
            (False, True, True),
        )

    def test_provenance_verification_reads_contract_and_rejects_stale_bundle(self) -> None:
        driver = _load_driver()
        prov = driver._load_ios_contract_provenance(REPO_ROOT)
        self.assertEqual(len(prov["runtime_binary_sha256"]), 64)
        self.assertEqual(len(prov["model_sha256"]), 64)
        self.assertTrue(prov["runtime_xcframework_tag"].startswith("llamacpp-"))

        with tempfile.TemporaryDirectory() as tmp:
            ios_dir = Path(tmp) / "ios-picot"
            app_path = ios_dir / "HandlerMemoryProbe.app"
            fw_dir = app_path / "Frameworks" / "BenchBundledModel.framework"
            ext_dir = app_path / "PlugIns" / "HandlerMemoryProbeExtension.appex"
            fw_dir.mkdir(parents=True)
            ext_dir.mkdir(parents=True)
            gguf = fw_dir / "pico-t-Q8_0.gguf"
            gguf.write_bytes(b"fake-gguf-bytes")
            ext_bin = ext_dir / "HandlerMemoryProbeExtension"
            ext_bin.write_bytes(b"fake-ext-bin")
            app_bin = app_path / "HandlerMemoryProbe"
            app_bin.write_bytes(b"fake-app-bin")
            fake_sha = hashlib.sha256(b"fake-gguf-bytes").hexdigest()
            ext_sha = hashlib.sha256(b"fake-ext-bin").hexdigest()
            app_sha = hashlib.sha256(b"fake-app-bin").hexdigest()
            prov_file = ios_dir / "build-provenance.json"
            good_prov = {
                "source_commit": "abc123",
                "gguf_sha256": fake_sha,
                "runtime_binary_sha256": prov["runtime_binary_sha256"],
                "extension_binary_sha256": ext_sha,
                "app_binary_sha256": app_sha,
                "no_metal_verified": True,
            }
            prov_file.write_text(json.dumps(good_prov), encoding="utf-8")
            fake_contract = dict(prov, model_sha256=fake_sha)

            verified = driver._verify_build_provenance(ios_dir, app_path, "abc123", fake_contract)
            self.assertEqual(verified["source_commit"], "abc123")
            self.assertEqual(verified["model_sha256"], fake_sha)
            self.assertEqual(verified["runtime_binary_sha256"], prov["runtime_binary_sha256"])

            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "def456", fake_contract)
            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "abc123", prov)

            # Wrong linked runtime digest (e.g. UNPOLAR_LOCAL_XCFRAMEWORK=1) must fail.
            prov_file.write_text(
                json.dumps(dict(good_prov, runtime_binary_sha256="0" * 64)), encoding="utf-8"
            )
            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "abc123", fake_contract)

            # Modified extension binary after build must fail.
            prov_file.write_text(json.dumps(good_prov), encoding="utf-8")
            ext_bin.write_bytes(b"tampered-ext-bin")
            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "abc123", fake_contract)

    def test_shell_wrapper_is_executable_and_supports_help(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), f"Missing {SCRIPT_PATH}")
        proc = subprocess.run(
            ["sh", str(SCRIPT_PATH), "--help"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("--tabs", proc.stdout)
        self.assertIn("--posts", proc.stdout)
        self.assertIn("--filters", proc.stdout)

    def test_mobile_floor_skips_unavailable_simulators_and_falls_back_on_lock_state(self) -> None:
        from unittest import mock

        sys.path.insert(0, str(REPO_ROOT / "bench" / "qualification" / "ios"))
        import mobile_floor
        import run_ios_qualification
        from tools.lib.metrics_history_record import _default_device_metadata

        # Simulator / non-admitted models and unavailable tunnels are excluded.
        payload = {
            "result": {
                "devices": [
                    {
                        "identifier": "sim-1",
                        "hardwareProperties": {"productType": "iPhone18,4-Simulator", "udid": "SIM-1"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "connected"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                    {
                        "identifier": "iphone-unavail",
                        "hardwareProperties": {"productType": "iPhone18,4", "udid": "UDID-IPHONE-U"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "unavailable"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                    {
                        "identifier": "iphone-missing-devmode",
                        "hardwareProperties": {"productType": "iPhone18,4", "udid": "UDID-IPHONE-M"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "connected"},
                        "deviceProperties": {"osVersionNumber": "27.2.1", "osBuildUpdate": "24B156"},
                    },
                    {
                        "identifier": "ipad-ok",
                        "hardwareProperties": {"productType": "iPad15,3", "udid": "UDID-IPAD"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                ]
            }
        }
        ordered = mobile_floor.ordered_mobile_floor_devices_from_payload(payload)
        self.assertEqual([d["hardware_model"] for d in ordered], ["iPad15,3"])

        # Simulator-only payload raises RuntimeError (never substitutes simulator).
        sim_only = {"result": {"devices": [payload["result"]["devices"][0]]}}
        with self.assertRaises(RuntimeError):
            mobile_floor.discover_mobile_floor_device_from_payload(sim_only)

        # When both iPhone18,4 and iPad15,3 are paired, unreachable/locked iPhone falls back to iPad.
        both_payload = {
            "result": {
                "devices": [
                    {
                        "identifier": "ipad-1",
                        "hardwareProperties": {"productType": "iPad15,3", "udid": "UDID-IPAD"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                    {
                        "identifier": "iphone-1",
                        "hardwareProperties": {"productType": "iPhone18,4", "udid": "UDID-IPHONE"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                ]
            }
        }
        with (
            mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
            mock.patch.object(
                mobile_floor,
                "is_device_reachable",
                side_effect=lambda cid: cid == "ipad-1",
            ),
            mock.patch.object(mobile_floor, "is_device_xcode_eligible", return_value=True),
        ):
            chosen = mobile_floor.discover_reachable_mobile_floor_device(require_reachable=True)
            self.assertEqual(chosen["hardware_model"], "iPad15,3")
            # run_ios_qualification shares the exact same selector.
            self.assertEqual(run_ios_qualification._discover_floor_mobile()[2], "iPad15,3")

        # Reachable iPhone that fails Xcode eligibility (e.g. unsupported OS / Ineligible destinations)
        # falls back to eligible iPad Air M3.
        with (
            mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
            mock.patch.object(mobile_floor, "is_device_reachable", return_value=True),
            mock.patch.object(
                mobile_floor,
                "is_device_xcode_eligible",
                side_effect=lambda cid, _udid, **_kw: cid == "ipad-1",
            ),
        ):
            chosen = mobile_floor.discover_reachable_mobile_floor_device(require_reachable=True)
            self.assertEqual(chosen["hardware_model"], "iPad15,3")

        # Developer Mode disabled on iPhone18,4 is skipped in favor of enabled iPad15,3.
        devmode_payload = {
            "result": {
                "devices": [
                    {
                        "identifier": "iphone-dev-off",
                        "hardwareProperties": {"productType": "iPhone18,4", "udid": "UDID-IPHONE"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "connected"},
                        "deviceProperties": {
                            "developerModeStatus": "disabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                    {
                        "identifier": "ipad-dev-on",
                        "hardwareProperties": {"productType": "iPad15,3", "udid": "UDID-IPAD"},
                        "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"},
                        "deviceProperties": {
                            "developerModeStatus": "enabled",
                            "osVersionNumber": "27.2.1",
                            "osBuildUpdate": "24B156",
                        },
                    },
                ]
            }
        }
        ordered_dm = mobile_floor.ordered_mobile_floor_devices_from_payload(devmode_payload)
        self.assertEqual([d["hardware_model"] for d in ordered_dm], ["iPad15,3"])

        # parse_eligible_ios_destination_ids ignores Ineligible destinations lines.
        showdest = (
            "Available destinations for the \"HandlerMemoryProbe\" scheme:\n"
            "\t{ platform:iOS, arch:arm64, id:UDID-IPAD, name:iPad (2) }\n"
            "Ineligible destinations for the \"HandlerMemoryProbe\" scheme:\n"
            "\t{ platform:iOS, id:UDID-IPHONE, name:iPhone Air, error:OS unsupported }\n"
        )
        self.assertEqual(
            mobile_floor.parse_eligible_ios_destination_ids(showdest),
            {"UDID-IPAD"},
        )

        # Pinned device ID (from build-provenance.json) stays pinned to that signed device
        # and fails if that signed device is unreachable rather than switching devices.
        with (
            mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
            mock.patch.object(mobile_floor, "is_device_reachable", return_value=True),
            mock.patch.object(mobile_floor, "is_device_xcode_eligible", return_value=True),
        ):
            pinned = mobile_floor.discover_reachable_mobile_floor_device(
                require_reachable=True, pinned_device_id="UDID-IPAD"
            )
            self.assertEqual(pinned["hardware_model"], "iPad15,3")
        with (
            mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
            mock.patch.object(
                mobile_floor,
                "is_device_reachable",
                side_effect=lambda cid: cid == "iphone-1",
            ),
            mock.patch.object(mobile_floor, "is_device_xcode_eligible", return_value=True),
        ):
            with self.assertRaises(RuntimeError):
                mobile_floor.discover_reachable_mobile_floor_device(
                    require_reachable=True, pinned_device_id="UDID-IPAD"
                )

        # DDI metadata requires positive isUsable and contentIsCompatible flags.
        self.assertTrue(
            mobile_floor.is_ddi_metadata_ready(
                {"result": {"ddiMetadata": {"isUsable": True, "contentIsCompatible": True}}}
            )
        )
        self.assertFalse(
            mobile_floor.is_ddi_metadata_ready(
                {"result": {"ddiMetadata": {"isUsable": False, "contentIsCompatible": True}}}
            )
        )
        self.assertFalse(
            mobile_floor.is_ddi_metadata_ready(
                {"result": {"ddiMetadata": {"isUsable": True, "contentIsCompatible": False}}}
            )
        )
        self.assertFalse(mobile_floor.is_ddi_metadata_ready({"result": {}}))

        # resolve_signed_build_device requires both target-device.local.json and generated .xcodeproj,
        # pins to the recorded device, and rejects conflicting --device-id overrides.
        with tempfile.TemporaryDirectory() as td:
            ios_dir = Path(td)
            proj = ios_dir / "project" / "ios" / "HandlerMemoryProbe.xcodeproj"
            with (
                mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
                mock.patch.object(mobile_floor, "is_device_reachable", return_value=True),
                mock.patch.object(mobile_floor, "is_device_xcode_eligible", return_value=True),
            ):
                # Missing local pin must fail rather than falling back to another device.
                with self.assertRaises(RuntimeError):
                    mobile_floor.resolve_signed_build_device(
                        ios_dir, project_path=proj, scheme="HandlerMemoryProbe"
                    )
                (ios_dir / mobile_floor.LOCAL_TARGET_DEVICE_FILE).write_text(
                    json.dumps({"target_device_id": "UDID-IPAD"}), encoding="utf-8"
                )
                # Missing generated .xcodeproj must fail rather than skipping -showdestinations.
                with self.assertRaises(RuntimeError):
                    mobile_floor.resolve_signed_build_device(
                        ios_dir, project_path=proj, scheme="HandlerMemoryProbe"
                    )
                proj.mkdir(parents=True)
                resolved = mobile_floor.resolve_signed_build_device(
                    ios_dir,
                    override_device_id="UDID-IPAD",
                    project_path=proj,
                    scheme="HandlerMemoryProbe",
                )
                self.assertEqual(resolved["hardware_model"], "iPad15,3")
                with self.assertRaises(RuntimeError):
                    mobile_floor.resolve_signed_build_device(
                        ios_dir,
                        override_device_id="UDID-IPHONE",
                        project_path=proj,
                        scheme="HandlerMemoryProbe",
                    )

        # sanitize_shared_build_provenance strips any legacy target_device_id before report export.
        sanitized = mobile_floor.sanitize_shared_build_provenance(
            {"source_commit": "abc", "target_device_id": "SECRET-UDID", "no_metal_verified": True}
        )
        self.assertEqual(sanitized, {"source_commit": "abc", "no_metal_verified": True})

        # is_device_xcode_eligible reaches Xcode check after valid DDI JSON and fails closed
        # on missing .xcodeproj or explicitly empty scheme.
        def _fake_ddi_run(cmd, **_kwargs):
            if "--json-output" in cmd:
                out_path = Path(cmd[cmd.index("--json-output") + 1])
                out_path.write_text(
                    json.dumps(
                        {"result": {"ddiMetadata": {"isUsable": True, "contentIsCompatible": True}}}
                    ),
                    encoding="utf-8",
                )
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with mock.patch.object(mobile_floor.subprocess, "run", side_effect=_fake_ddi_run):
            self.assertTrue(mobile_floor.is_device_xcode_eligible("core-1", "UDID-1"))
            self.assertFalse(
                mobile_floor.is_device_xcode_eligible(
                    "core-1",
                    "UDID-1",
                    project_path=Path("/nonexistent/HandlerMemoryProbe.xcodeproj"),
                    scheme="HandlerMemoryProbe",
                )
            )
            self.assertFalse(
                mobile_floor.is_device_xcode_eligible("core-1", "UDID-1", scheme="")
            )

        # build_ios_qualification.sh skips Xcode-managed provisioning profiles and keeps
        # target_device_id out of shared build-provenance.json.
        build_sh = (
            REPO_ROOT / "bench" / "qualification" / "ios" / "build_ios_qualification.sh"
        ).read_text(encoding="utf-8")
        self.assertIn("IsXcodeManaged", build_sh)
        self.assertIn("target-device.local.json", build_sh)
        prov_block = build_sh.split("out_file.write_text(", 1)[1].split("local_target_file.write_text(", 1)[0]
        self.assertNotIn("target_device_id", prov_block)

        # When neither paired device answers lockState, require_reachable=True raises RuntimeError.
        with (
            mock.patch.object(mobile_floor, "list_devicectl_devices", return_value=both_payload),
            mock.patch.object(mobile_floor, "is_device_reachable", return_value=False),
        ):
            with self.assertRaises(RuntimeError):
                mobile_floor.discover_reachable_mobile_floor_device(require_reachable=True)

        # Blocked floor-mobile metadata aligns OS name with hardware_model (ADR-0099).
        _, os_iphone = _default_device_metadata(
            "floor-mobile", "Mac16,12", {"name": "macOS", "version": "15", "build": "x"},
            is_blocked=True, hardware_model="iPhone18,4",
        )
        _, os_ipad = _default_device_metadata(
            "floor-mobile", "Mac16,12", {"name": "macOS", "version": "15", "build": "x"},
            is_blocked=True, hardware_model="iPad15,3",
        )
        self.assertEqual(os_iphone["name"], "iOS")
        self.assertEqual(os_ipad["name"], "iPadOS")


if __name__ == "__main__":
    unittest.main()
