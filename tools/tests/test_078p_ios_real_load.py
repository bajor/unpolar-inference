"""Task 078p / 078p-bdd Python tests: script CLI parsing, crash-log Jetsam audit, and wrapper."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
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
    """@task-078p @REQ-EFFICIENCY runner range parsing and systemCrashLogs Jetsam audit."""

    def test_parse_range_arg_accepts_ranges_and_rejects_invalid(self) -> None:
        driver = _load_driver()
        self.assertEqual(driver.parse_range_arg("12-15", "tabs"), (12, 15))
        self.assertEqual(driver.parse_range_arg("3-5", "filters"), (3, 5))
        self.assertEqual(driver.parse_range_arg("14", "tabs"), (14, 14))
        with self.assertRaises(ValueError):
            driver.parse_range_arg("15-12", "tabs")
        with self.assertRaises(ValueError):
            driver.parse_range_arg("0", "posts")

    def test_crash_log_diff_and_jetsam_detection(self) -> None:
        driver = _load_driver()
        before = driver.parse_crash_log_snapshot(
            {
                "result": {
                    "files": [
                        {
                            "name": "JetsamEvent-old.ips",
                            "relativePath": "JetsamEvent-old.ips",
                            "resources": {"isDirectory": False},
                            "metadata": {"size": 100, "lastModDate": "2026-12-01T00:00:00Z"},
                        }
                    ]
                }
            }
        )
        after = driver.parse_crash_log_snapshot(
            {
                "result": {
                    "files": [
                        {
                            "name": "JetsamEvent-old.ips",
                            "relativePath": "JetsamEvent-old.ips",
                            "resources": {"isDirectory": False},
                            "metadata": {"size": 100, "lastModDate": "2026-12-01T00:00:00Z"},
                        },
                        {
                            "name": "JetsamEvent-2026-12-30.ips",
                            "relativePath": "JetsamEvent-2026-12-30.ips",
                            "resources": {"isDirectory": False},
                            "metadata": {"size": 4200, "lastModDate": "2026-12-30T12:00:00Z"},
                        },
                    ]
                }
            }
        )
        self.assertEqual(driver.diff_crash_logs(before, after), ["JetsamEvent-2026-12-30.ips"])

        # Jetsam kill mentioning HandlerMemoryProbeExtension must register both jetsam & unmatched.
        jetsam_hit = driver.inspect_crash_log_text(
            "JetsamEvent-2026-12-30.ips",
            '{"reason":"per-process-limit","name":"HandlerMemoryProbeExtension"}',
        )
        self.assertEqual(jetsam_hit, (True, True))

        # Unrelated system log must not trigger a false positive.
        unrelated = driver.inspect_crash_log_text(
            "WiFiLQMMetrics-2026-12-30.ips",
            '{"process":"wifid"}',
        )
        self.assertEqual(unrelated, (False, False))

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
