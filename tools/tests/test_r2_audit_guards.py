"""Regression tests for R2 anti-drift, MOD-01 documentation guards, and CI sibling flag."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from lib.r2_doc_guards import check_r2_doc_guards

REPO_ROOT = Path(__file__).resolve().parents[2]
PERF_SYNC_SCRIPT = (
    REPO_ROOT / ".agents/skills/verify-performance-sync/scripts/verify_performance_sync.py"
)


class R2DocGuardsTests(unittest.TestCase):
    def test_live_r2_docs_pass_modularity_and_anti_drift_guards(self) -> None:
        errors = check_r2_doc_guards(REPO_ROOT)
        self.assertEqual(errors, [], f"Live R2 docs failed guards: {errors}")

    def test_seeded_stale_drift_and_missing_mod01_fail(self) -> None:
        with tempfile.TemporaryDirectory(prefix="r2-doc-guard-") as tmp:
            root = Path(tmp)
            docs_dir = root / "docs"
            docs_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO_ROOT / "docs/r2-engine-architecture.md", docs_dir / "r2-engine-architecture.md")
            shutil.copy2(REPO_ROOT / "docs/r2-model-requirements.md", docs_dir / "r2-model-requirements.md")

            arch_file = docs_dir / "r2-engine-architecture.md"
            drifted = (
                arch_file.read_text(encoding="utf-8")
                .replace("MOD-01", "REMOVED-GATE")
                .replace("formal/hardware-tcb.yaml", "contract/hardware-tcb.yaml")
                + "\nUses #[thread_local] and Option<SessionInner<'a, E>> with sync_commit.\n"
            )
            arch_file.write_text(drifted, encoding="utf-8")

            errors = check_r2_doc_guards(root)
            joined = "\n".join(errors)
            self.assertIn("MOD-01", joined)
            self.assertIn("contract/hardware-tcb.yaml", joined)
            self.assertIn("#[thread_local]", joined)
            self.assertIn("Option<SessionInner", joined)
            self.assertIn("sync_commit", joined)

    def test_allow_missing_sibling_in_ci_skips_only_when_ci_env_set(self) -> None:
        import os

        with tempfile.TemporaryDirectory(prefix="perf-sync-ci-missing-") as tmp:
            missing_perf = Path(tmp) / "does-not-exist-unpolar-performance"
            cmd = [
                sys.executable,
                str(PERF_SYNC_SCRIPT),
                "all",
                "--repo-root",
                str(REPO_ROOT),
                "--perf-root",
                str(missing_perf),
                "--allow-missing-sibling-in-ci",
            ]
            # Local run (CI unset) MUST fail closed even with --allow-missing-sibling-in-ci.
            local_env = {k: v for k, v in os.environ.items() if k != "CI"}
            local_proc = subprocess.run(cmd, env=local_env, capture_output=True, text=True, check=False)
            self.assertNotEqual(local_proc.returncode, 0, local_proc.stdout + local_proc.stderr)

            # CI run (CI=true) cleanly skips when sibling unpolar-performance is absent.
            ci_env = {**local_env, "CI": "true"}
            ci_proc = subprocess.run(cmd, env=ci_env, capture_output=True, text=True, check=False)
            self.assertEqual(ci_proc.returncode, 0, ci_proc.stdout + ci_proc.stderr)
            self.assertIn("--allow-missing-sibling-in-ci", ci_proc.stdout)


if __name__ == "__main__":
    unittest.main()
