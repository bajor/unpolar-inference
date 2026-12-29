"""Task 078 / 078-bdd Python tests: A1 BUDGET-03 citation check and A3 per-device OS lock contention."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from lib.contract_checks import check_contract_package

REPO_ROOT = Path(__file__).resolve().parents[2]
LOCK_SCRIPT = REPO_ROOT / "bench" / "qualification" / "device_lock.py"


class Test078QualificationArchitecture(unittest.TestCase):
    """@task-078 A1 (BUDGET-03 citation enforcement) and A3 (shared per-device OS lockfile)."""

    def test_a1_budget03_rejects_uncited_n_ctx_seeded_deviation(self) -> None:
        """@task-078 A1 seeded deviation: writing n_ctx without a measurement citation fails BUDGET-03."""
        with tempfile.TemporaryDirectory(prefix="078-a1-") as tmp:
            copy_root = Path(tmp) / "repo"
            shutil.copytree(REPO_ROOT / "contract", copy_root / "contract")
            shutil.copytree(REPO_ROOT / "docs" / "measurements", copy_root / "docs" / "measurements")
            profiles_path = copy_root / "contract" / "profiles.yaml"
            original = profiles_path.read_text(encoding="utf-8")
            mutated = original.replace(
                "      n_ctx:\n        value: 1024\n"
                "        cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json",
                "      n_ctx:\n        value: 1024\n        cites: null",
                1,
            )
            self.assertNotEqual(mutated, original)
            profiles_path.write_text(mutated, encoding="utf-8")

            errors = check_contract_package(copy_root)
            self.assertTrue(
                any("BUDGET-03" in err and "n_ctx" in err for err in errors),
                f"Expected BUDGET-03 failure for uncited n_ctx, got: {errors}",
            )

    def test_a1_budget03_rejects_missing_local_measurement_record(self) -> None:
        """@task-078 A1: citing a non-existent local docs/measurements path fails BUDGET-03."""
        with tempfile.TemporaryDirectory(prefix="078-a1-missing-") as tmp:
            copy_root = Path(tmp) / "repo"
            shutil.copytree(REPO_ROOT / "contract", copy_root / "contract")
            shutil.copytree(REPO_ROOT / "docs" / "measurements", copy_root / "docs" / "measurements")
            profiles_path = copy_root / "contract" / "profiles.yaml"
            original = profiles_path.read_text(encoding="utf-8")
            mutated = original.replace(
                "cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json",
                "cites: docs/measurements/2099-01-01-nonexistent/report.json",
                1,
            )
            self.assertNotEqual(mutated, original)
            profiles_path.write_text(mutated, encoding="utf-8")

            errors = check_contract_package(copy_root)
            self.assertTrue(
                any("BUDGET-03" in err and "2099-01-01-nonexistent" in err for err in errors),
                f"Expected BUDGET-03 failure for missing local record, got: {errors}",
            )

    def test_a1_budget03_rejects_path_traversal_and_ledger_over_peak(self) -> None:
        """@task-078 A1: path traversal outside docs/measurements and ledger over peak fail BUDGET-03."""
        with tempfile.TemporaryDirectory(prefix="078-a1-bounds-") as tmp:
            copy_root = Path(tmp) / "repo"
            shutil.copytree(REPO_ROOT / "contract", copy_root / "contract")
            shutil.copytree(REPO_ROOT / "docs" / "measurements", copy_root / "docs" / "measurements")
            (copy_root / "AGENTS.md").write_text("# test\n", encoding="utf-8")
            profiles_path = copy_root / "contract" / "profiles.yaml"
            original = profiles_path.read_text(encoding="utf-8")

            traversal = original.replace(
                "cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json",
                "cites: docs/measurements/../../AGENTS.md",
                1,
            )
            profiles_path.write_text(traversal, encoding="utf-8")
            errors = check_contract_package(copy_root)
            self.assertTrue(
                any("BUDGET-03" in err and "AGENTS.md" in err for err in errors),
                f"Expected BUDGET-03 traversal refusal, got: {errors}",
            )

            over_peak = original.replace("max_bytes: 7897746", "max_bytes: 17897746", 1)
            self.assertNotEqual(over_peak, original)
            profiles_path.write_text(over_peak, encoding="utf-8")
            errors = check_contract_package(copy_root)
            self.assertTrue(
                any("BUDGET-03" in err and "exceeds engine_peak_mib.value" in err for err in errors),
                f"Expected BUDGET-03 ledger-over-peak refusal, got: {errors}",
            )

            neg_bytes = original.replace("max_bytes: 7897746", "max_bytes: -1", 1)
            profiles_path.write_text(neg_bytes, encoding="utf-8")
            errors = check_contract_package(copy_root)
            self.assertTrue(
                any("BUDGET-03" in err and "max_bytes" in err for err in errors),
                f"Expected BUDGET-03 negative max_bytes refusal, got: {errors}",
            )

    def test_a3_shared_per_device_os_lockfile_serializes_concurrent_runs(self) -> None:
        """@task-078 A3: concurrent bench/ and canary steps targeting same floor device serialize."""
        with tempfile.TemporaryDirectory(prefix="078-a3-") as tmp:
            lock_dir = Path(tmp) / "locks"
            events_file = Path(tmp) / "events.jsonl"
            env = {**os.environ, "UNPOLAR_DEVICE_LOCK_DIR": str(lock_dir)}
            env.pop("UNPOLAR_DEVICE_LOCK_HELD", None)

            worker_code = (
                "import json, sys, time; "
                "label, out = sys.argv[1], sys.argv[2]; "
                "open(out, 'a').write(json.dumps({'worker': label, 'event': 'enter', 't': time.monotonic()}) + '\\n'); "
                "time.sleep(0.35); "
                "open(out, 'a').write(json.dumps({'worker': label, 'event': 'exit', 't': time.monotonic()}) + '\\n')"
            )

            p1 = subprocess.Popen(
                [
                    sys.executable,
                    str(LOCK_SCRIPT),
                    "acquire",
                    "--device",
                    "floor-mobile",
                    "--",
                    sys.executable,
                    "-c",
                    worker_code,
                    "bench",
                    str(events_file),
                ],
                env=env,
            )
            p2 = subprocess.Popen(
                [
                    sys.executable,
                    str(LOCK_SCRIPT),
                    "acquire",
                    "--device",
                    "floor-mobile",
                    "--",
                    sys.executable,
                    "-c",
                    worker_code,
                    "canary",
                    str(events_file),
                ],
                env=env,
            )
            self.assertEqual(p1.wait(timeout=15), 0)
            self.assertEqual(p2.wait(timeout=15), 0)

            events = [json.loads(line) for line in events_file.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(len(events), 4)
            self.assertEqual(events[0]["event"], "enter")
            self.assertEqual(events[1]["event"], "exit")
            self.assertEqual(events[0]["worker"], events[1]["worker"])
            self.assertEqual(events[2]["event"], "enter")
            self.assertEqual(events[3]["event"], "exit")
            self.assertEqual(events[2]["worker"], events[3]["worker"])
            self.assertNotEqual(events[0]["worker"], events[2]["worker"])
            self.assertGreaterEqual(events[2]["t"], events[1]["t"])


if __name__ == "__main__":
    unittest.main()
