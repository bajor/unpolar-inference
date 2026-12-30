"""Integration tests for the tracked pre-push hook on Linux and macOS."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


HOOK = Path(__file__).resolve().parents[2] / ".githooks/pre-push"


class PrePushTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        local_vars = subprocess.check_output(["git", "rev-parse", "--local-env-vars"], text=True).split()
        self.env = {key: value for key, value in os.environ.items() if key not in local_vars}
        self.env["PYTHON"] = sys.executable
        for repo in (self.root, self.root / "fixture"):
            subprocess.run(["git", "init", "-q", str(repo)], env=self.env, check=True)
        for skill in ("verify-inference-contract", "verify-performance-sync"):
            scripts = self.root / ".agents/skills" / skill / "scripts"
            scripts.mkdir(parents=True)
            (scripts / (skill.replace("-", "_") + ".py")).touch()

    def run_hook(self, host: str, makefile: str) -> subprocess.CompletedProcess[str]:
        (self.root / "Makefile").write_text(makefile, encoding="utf-8")
        uname = self.root / "uname"
        uname.write_text(f"#!/bin/sh\necho {host}\n", encoding="utf-8")
        uname.chmod(0o755)
        env = dict(
            self.env,
            PATH=f"{self.root}:{self.env['PATH']}",
            GIT_DIR=str(self.root / ".git"),
            GIT_WORK_TREE=str(self.root),
        )
        return subprocess.run(
            [str(HOOK)], cwd=self.root, env=env, text=True, capture_output=True,
        )

    def test_linux_finds_a_supported_python_when_the_default_is_old(self) -> None:
        del self.env["PYTHON"]
        for name in ("python3", "python3.12", "python3.13", "python3.14", "python3.15"):
            status = 0 if name == "python3.15" else 1
            executable = self.root / name
            executable.write_text(f"#!/bin/sh\nexit {status}\n", encoding="utf-8")
            executable.chmod(0o755)
        result = self.run_hook("Linux", "PYTHON ?= python3\ncheck-fast:\n\t@$(PYTHON) -c 'import sys'\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_linux_push_succeeds_without_swift(self) -> None:
        result = self.run_hook("Linux", "check-fast:\n\t@true\ncheck:\n\t@echo 'Swift unavailable' >&2; exit 1\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_macos_push_blocks_on_swift_failure(self) -> None:
        result = self.run_hook("Darwin", "check-fast:\n\t@true\ncheck:\n\t@echo 'Swift failed' >&2; exit 1\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Swift failed", result.stderr)

    def test_linux_push_blocks_on_portable_failure(self) -> None:
        result = self.run_hook("Linux", "check-fast:\n\t@echo 'portable failed' >&2; exit 1\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("portable failed", result.stderr)

    def test_checks_use_the_fixture_repository_inside_a_worktree(self) -> None:
        makefile = 'check check-fast:\n\t@test "$$(git -C fixture rev-parse --show-toplevel)" = "$(CURDIR)/fixture"\n'
        result = self.run_hook("Linux", makefile)
        self.assertEqual(result.returncode, 0, result.stderr)
