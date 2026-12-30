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
                        "deviceProperties": {"osVersionNumber": "18.0", "osBuildUpdate": "22A"},
                    },
                    {
                        "identifier": "m3-air-id",
                        "hardwareProperties": {
                            "productType": "iPad15,3",
                            "marketingName": "iPad Air 11-inch (M3)",
                            "udid": "M3-UDID",
                        },
                        "connectionProperties": {"pairingState": "paired"},
                        "deviceProperties": {"osVersionNumber": "27.2.1", "osBuildUpdate": "24B156"},
                    },
                ]
            }
        }
        selected = driver.discover_mobile_floor_device_from_payload(payload)
        self.assertEqual(selected["hardware_model"], "iPad15,3")
        self.assertEqual(selected["device_ram_gib"], 8)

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

        # Unrelated Apple .ips v1 diagnostic (JSON header + plain-text body) must NOT fail.
        lsd_ips = (
            json.dumps({"bug_type": "145", "app_name": "lsd", "name": "lsd"})
            + "\nDate/Time: 2026-12-30 15:29:07 +0100\nCommand: lsd\nPID: 119\nEvent: disk writes\n"
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "lsd.diskwrites_resource-2026-12-30-152907.ips", lsd_ips, measured_pids={1597}
            ),
            (False, False, False),
        )

        # Plain-text .ips body naming our target PID must still flag unmatched termination.
        target_text_ips = (
            json.dumps({"bug_type": "145", "app_name": "Unknown", "name": "Unknown"})
            + "\nDate/Time: 2026-12-30 15:29:07 +0100\nCommand: Unknown\nPID: 1597\n"
        )
        self.assertEqual(
            driver.inspect_crash_log_text(
                "target.resource-2026-12-30.ips", target_text_ips, measured_pids={1597}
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
            fw_dir.mkdir(parents=True)
            gguf = fw_dir / "pico-t-Q8_0.gguf"
            gguf.write_bytes(b"fake-gguf-bytes")
            fake_sha = hashlib.sha256(b"fake-gguf-bytes").hexdigest()
            (ios_dir / "build-provenance.json").write_text(
                json.dumps({"source_commit": "abc123", "gguf_sha256": fake_sha}),
                encoding="utf-8",
            )
            fake_contract = dict(prov, model_sha256=fake_sha)

            verified = driver._verify_build_provenance(ios_dir, app_path, "abc123", fake_contract)
            self.assertEqual(verified["source_commit"], "abc123")
            self.assertEqual(verified["model_sha256"], fake_sha)

            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "def456", fake_contract)
            with self.assertRaises(RuntimeError):
                driver._verify_build_provenance(ios_dir, app_path, "abc123", prov)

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


if __name__ == "__main__":
    unittest.main()
