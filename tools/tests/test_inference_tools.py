"""Fast stdlib unit tests for tools/inference gates on ubuntu-latest (@task-M05)."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from lib.governance_checks import check_open_source
from lib.policy_and_release import run_plan, run_policy_gate
from lib.source_checks import check_purity, is_included_swift_path

REPO_ROOT = Path(__file__).resolve().parents[2]


def _init_temp_repo() -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="unpolar-tools-test-"))
    for name in (".github", "tools", "Sources", "Package.swift", "LICENSE", "NOTICE", "README.md"):
        src = REPO_ROOT / name
        dst = tmp / name
        if src.is_dir():
            shutil.copytree(src, dst)
        elif src.is_file():
            shutil.copy2(src, dst)
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Tools Test"],
        ["config", "user.email", "tools@unpolar.invalid"],
        ["add", "-A"],
        ["commit", "-m", "Initial"],
    ):
        subprocess.run(["git", *args], cwd=tmp, check=True, capture_output=True)
    return tmp


def _commit(repo: Path, rel: str, content: str) -> str:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    subprocess.run(["git", "add", rel], cwd=repo, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", f"Edit {rel}"], cwd=repo, check=True, capture_output=True)
    return subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
    ).stdout.strip()


class InferenceToolsUnitTests(unittest.TestCase):
    def test_diff_swift_inclusion_matches_swiftlint_scope(self) -> None:
        """@task-M05 A1 diff-scoped Swift inclusion matches .swiftlint.yml."""
        self.assertTrue(is_included_swift_path("Sources/DecisionContract/Foo.swift"))
        self.assertTrue(is_included_swift_path("Tests/DecisionKitTests/Foo.swift"))
        self.assertTrue(is_included_swift_path("bench/Sources/BenchCLI.swift"))
        self.assertTrue(is_included_swift_path("Package.swift"))
        self.assertFalse(is_included_swift_path("fixtures/Scratch.swift"))
        self.assertFalse(is_included_swift_path("tools/inference"))

    def test_oss01_rejects_extensionless_and_ssh_consumer_urls(self) -> None:
        """@task-M05 @REQ-OPEN-SOURCE OSS-01 rejects extensionless HTTPS and SSH consumer URLs."""
        for url in (
            "https://github.com/bajor/unpolar",
            "git@github.com:bajor/unpolar.git",
        ):
            repo = _init_temp_repo()
            try:
                manifest = repo / "Package.swift"
                manifest.write_text(
                    manifest.read_text(encoding="utf-8") + f"// {url}\n",
                    encoding="utf-8",
                )
                errors = check_open_source(repo)
                self.assertTrue(
                    any("OSS-01" in err for err in errors),
                    msg=f"Missed {url}: {errors}",
                )
            finally:
                shutil.rmtree(repo, ignore_errors=True)

    def test_plan_skips_swift_on_python_only_pr(self) -> None:
        """@task-M05 A1 plan skips macos-26 on Python-only PRs."""
        repo = _init_temp_repo()
        try:
            base = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()
            _commit(repo, "tools/lib/__init__.py", '"""Updated."""\n')
            code, output = run_plan(repo, event_name="pull_request", base_sha=base)
            self.assertEqual(code, 0)
            self.assertIn("diff_scoped=false", output)
            self.assertIn("run_swift=false", output)
            self.assertIn("run_actionlint=false", output)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_policy_gate_rejects_removed_or_spoofed_protected_environment(self) -> None:
        """@task-M05 B2 policy-gate requires top-level job environment: protected-paths."""
        for replacement in ("", "          environment: protected-paths\n"):
            repo = _init_temp_repo()
            try:
                base = subprocess.run(
                    ["git", "rev-parse", "HEAD"],
                    cwd=repo,
                    check=True,
                    capture_output=True,
                    text=True,
                ).stdout.strip()
                wf = repo / ".github" / "workflows" / "ci.yml"
                tampered = wf.read_text(encoding="utf-8").replace(
                    "    environment: protected-paths\n", replacement
                )
                _commit(repo, ".github/workflows/ci.yml", tampered)
                code, output = run_policy_gate(repo, base=base)
                self.assertEqual(code, 1)
                self.assertIn("environment: protected-paths", output)
            finally:
                shutil.rmtree(repo, ignore_errors=True)

    def test_policy_gate_accepts_mapping_form_protected_environment(self) -> None:
        """@task-M05 B2 policy-gate accepts YAML mapping form environment.name."""
        repo = _init_temp_repo()
        try:
            base = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()
            wf = repo / ".github" / "workflows" / "ci.yml"
            mapping_form = wf.read_text(encoding="utf-8").replace(
                "    environment: protected-paths\n",
                "    environment:\n      name: protected-paths\n",
            )
            _commit(repo, ".github/workflows/ci.yml", mapping_form)
            code, output = run_policy_gate(repo, base=base)
            self.assertEqual(code, 2, msg=output)
            self.assertIn(".github/workflows/ci.yml", output)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_pure01_rejects_swift6_access_imports_llama_and_init_bypass(self) -> None:
        """@task-066c B2/A2 PURE-01 rejects access-level/attributed imports, llama, Date.init(), and IO."""
        cases = (
            ("internal import Foundation\n", "Foundation"),
            ("@preconcurrency import llama\n", "llama"),
            ("public import struct Foundation.Date\n", "Foundation"),
            ("let t = Date.init().timeIntervalSince1970\n", "Date()"),
            ("let u = ProcessInfo.processInfo.systemUptime\n", "ProcessInfo"),
            ("let x = [1, 2].randomElement()\n", ".randomElement()"),
            ("let y = [1, 2].shuffled()\n", ".shuffled()"),
            ("let s = try? String(contentsOfFile: \"/tmp/a\")\n", "contentsOf:"),
        )
        for snippet, expected in cases:
            repo = _init_temp_repo()
            try:
                rel = "Sources/DecisionContract/BypassProbe.swift"
                target = repo / rel
                target.write_text(snippet, encoding="utf-8")
                subprocess.run(["git", "add", rel], cwd=repo, check=True, capture_output=True)
                errors = check_purity(repo, staged=True)
                self.assertTrue(
                    any("PURE-01" in err and expected in err for err in errors),
                    msg=f"Expected PURE-01 mentioning {expected!r} for {snippet!r}, got {errors}",
                )
            finally:
                shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
