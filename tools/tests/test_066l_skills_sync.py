"""Behavioral tests for task 066l: lock simplicity-and-reuse and Apple skills."""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from lib.governance_checks import check_licenses
from lib.policy_and_release import load_protected_paths, run_policy_gate
from lib.skills_lock import (
    check_skills,
    compute_file_sha256s,
    compute_tree_sha256,
    load_skills_lock,
    sync_skills,
)

ROOT = Path(__file__).resolve().parents[2]
REQUIRED_066L_SKILLS = (
    "simplicity-and-reuse",
    "apple-build-verify",
    "apple-debug",
    "apple-smoke-test",
    "apple-performance",
)
APPLE_SKILLS = (
    "apple-build-verify",
    "apple-debug",
    "apple-smoke-test",
    "apple-performance",
)


def _copy_skill_sandbox(tmp_root: Path) -> None:
    shutil.copy2(ROOT / "skills.lock.json", tmp_root / "skills.lock.json")
    shutil.copytree(ROOT / ".agents", tmp_root / ".agents")
    (tmp_root / ".claude").mkdir()
    os.symlink("../.agents/skills", tmp_root / ".claude" / "skills")


def _run_check_skills_cli(target_root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(ROOT / "tools" / "inference"), "--root", str(target_root), "check-skills"],
        capture_output=True,
        text=True,
        check=False,
    )


class Task066LSkillsSyncTests(unittest.TestCase):
    """Inline behavioral checks @task-066l (B1, B2, A1) and seeded deviations."""

    def test_b1_locked_skills_present_with_matching_tree_and_file_shas(self) -> None:
        """@task-066l B1: make check-skills passes and all 5 skills match lock tree & file SHAs."""
        proc = subprocess.run(
            ["make", "check-skills"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=f"{proc.stdout}\n{proc.stderr}")

        data, errors = load_skills_lock(ROOT)
        self.assertEqual(errors, [])
        assert data is not None
        skills = data["skills"]
        for name in REQUIRED_066L_SKILLS:
            self.assertIn(name, skills)
            skill_dir = ROOT / ".agents" / "skills" / name
            self.assertTrue((skill_dir / "SKILL.md").is_file(), f"missing {name}/SKILL.md")
            self.assertEqual(
                compute_tree_sha256(skill_dir),
                skills[name]["tree_sha256"],
                f"tree_sha256 mismatch for {name}",
            )
            self.assertEqual(
                compute_file_sha256s(skill_dir),
                skills[name]["files"],
                f"file SHA map mismatch for {name}",
            )
        for apple_skill in APPLE_SKILLS:
            self.assertTrue((ROOT / ".agents" / "skills" / apple_skill / "LICENSE").is_file())
        self.assertTrue((ROOT / "LICENSES" / "dimillian-skills-MIT.txt").is_file())
        inspect_script = ROOT / ".agents" / "skills" / "simplicity-and-reuse" / "scripts" / "inspect_diff.py"
        self.assertTrue(bool(inspect_script.stat().st_mode & stat.S_IXUSR))

    def test_b2_skl01_skl02_and_lic01_pass(self) -> None:
        """@task-066l B2: SKL-01, SKL-02 protected-path gating, and LIC-01 pass."""
        self.assertEqual(check_skills(ROOT), [])
        self.assertEqual(check_licenses(ROOT), [])
        patterns, errors = load_protected_paths(ROOT)
        self.assertEqual(errors, [])
        self.assertIn("skills.lock.json", patterns)
        self.assertIn(".agents/skills/**", patterns)

        with tempfile.TemporaryDirectory(prefix="test-066l-pol-") as tmp:
            repo = Path(tmp)
            shutil.copytree(ROOT / ".github", repo / ".github")
            shutil.copytree(ROOT / "tools", repo / "tools")
            shutil.copy2(ROOT / "skills.lock.json", repo / "skills.lock.json")
            for args in (
                ["init", "-b", "main"],
                ["config", "user.name", "Skills Test"],
                ["config", "user.email", "skills@unpolar.invalid"],
                ["add", "-A"],
                ["commit", "-m", "Base"],
            ):
                subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True)
            base_sha = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()
            lock_data = json.loads((repo / "skills.lock.json").read_text(encoding="utf-8"))
            lock_data["source"]["commit"] = "a" * 40
            (repo / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", "skills.lock.json"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "Bump lock"], cwd=repo, check=True, capture_output=True)

            code, output = run_policy_gate(repo, base=base_sha, head="HEAD")
            self.assertEqual(code, 2, msg=output)
            self.assertIn("skills.lock.json", output)

    def test_a1_harness_links_resolve_all_locked_skills(self) -> None:
        """@task-066l A1: .claude/skills and configured harness links resolve all 5 skills."""
        data, errors = load_skills_lock(ROOT)
        self.assertEqual(errors, [])
        assert data is not None
        links = data["harness_links"]
        self.assertIn(".claude/skills", links)
        for link_rel, expected_target in links.items():
            link_path = ROOT / link_rel
            self.assertTrue(link_path.is_symlink(), f"{link_rel} must be a symlink")
            self.assertEqual(os.readlink(link_path), expected_target)
            for name in REQUIRED_066L_SKILLS:
                resolved = (link_path / name / "SKILL.md").resolve(strict=True)
                self.assertTrue(resolved.is_file(), f"unresolved harness link {link_rel} for {name}")

    def test_seeded_deviation_one_byte_edit_fails_naming_skill_and_file(self) -> None:
        """@task-066l seeded deviation 1: 1-byte edit fails check-skills naming skill and file."""
        with tempfile.TemporaryDirectory(prefix="test-066l-drift-") as tmp:
            tmp_root = Path(tmp)
            _copy_skill_sandbox(tmp_root)

            target = tmp_root / ".agents" / "skills" / "simplicity-and-reuse" / "SKILL.md"
            target.write_bytes(target.read_bytes() + b" ")

            proc = _run_check_skills_cli(tmp_root)
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed 1-byte drift")
            self.assertIn("SKL-01", combined)
            self.assertIn("simplicity-and-reuse", combined)
            self.assertIn("SKILL.md", combined)

    def test_seeded_deviation_invalid_commit_and_tree_sha_fail_check_skills(self) -> None:
        """@task-066l seeded deviation 2: invalid/nonexistent commit or tree SHA fails."""
        with tempfile.TemporaryDirectory(prefix="test-066l-sha-") as tmp:
            tmp_root = Path(tmp)
            _copy_skill_sandbox(tmp_root)

            data = json.loads((tmp_root / "skills.lock.json").read_text(encoding="utf-8"))
            data["source"]["commit"] = "0" * 40
            data["skills"]["apple-build-verify"]["tree_sha256"] = "0" * 64
            (tmp_root / "skills.lock.json").write_text(json.dumps(data), encoding="utf-8")

            proc = _run_check_skills_cli(tmp_root)
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed invalid SHAs")
            self.assertIn("source.commit", combined)
            self.assertIn("apple-build-verify", combined)

            fake_remote = Path(tmp) / "fake-skills-remote"
            fake_remote.mkdir()
            for args in (
                ["init", "-b", "main"],
                ["config", "user.name", "Skills Test"],
                ["config", "user.email", "skills@unpolar.invalid"],
            ):
                subprocess.run(["git", *args], cwd=fake_remote, check=True, capture_output=True)
            (fake_remote / "README.md").write_text("# empty\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md"], cwd=fake_remote, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "init"], cwd=fake_remote, check=True, capture_output=True)

            sync_errors = sync_skills(
                tmp_root,
                ref="deadbeef" * 5,
                source_override=str(fake_remote),
            )
            self.assertTrue(
                any("SKL-01" in err and "deadbeef" in err for err in sync_errors),
                msg=f"expected SKL-01 checkout failure, got: {sync_errors}",
            )


if __name__ == "__main__":
    unittest.main()
