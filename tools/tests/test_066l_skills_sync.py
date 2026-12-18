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
    compute_file_manifest,
    compute_tree_sha256,
    load_skills_lock,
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


def _copy_skill_sandbox(tmp_root: Path, *, include_make: bool = False) -> None:
    shutil.copy2(ROOT / "skills.lock.json", tmp_root / "skills.lock.json")
    shutil.copytree(ROOT / ".agents", tmp_root / ".agents", symlinks=True)
    (tmp_root / ".claude").mkdir()
    os.symlink("../.agents/skills", tmp_root / ".claude" / "skills")
    if include_make:
        shutil.copy2(ROOT / "Makefile", tmp_root / "Makefile")
        shutil.copytree(ROOT / "tools", tmp_root / "tools")


def _run_check_skills_cli(
    target_root: Path,
    *,
    verify_source: bool = False,
    source: str | None = None,
) -> subprocess.CompletedProcess[str]:
    cmd = [sys.executable, str(ROOT / "tools" / "inference"), "--root", str(target_root), "check-skills"]
    if verify_source:
        cmd.append("--verify-source")
    if source is not None:
        cmd.extend(["--source", source])
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def _init_git_repo(repo_dir: Path) -> None:
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Skills Test"],
        ["config", "user.email", "skills@unpolar.invalid"],
    ):
        subprocess.run(["git", *args], cwd=repo_dir, check=True, capture_output=True)


def _build_fake_upstream_repo(repo_dir: Path, skill_name: str = "tdd") -> str:
    """Create a local skills repo on main containing skills/<skill_name> and return HEAD SHA."""
    repo_dir.mkdir(parents=True, exist_ok=True)
    _init_git_repo(repo_dir)
    skill_dir = repo_dir / "skills" / skill_name
    skill_dir.mkdir(parents=True)
    (skill_dir / "SKILL.md").write_text("---\nname: tdd\ndescription: fixture\n---\n", encoding="utf-8")
    subprocess.run(["git", "add", "-A"], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", "Add fixture skill"], cwd=repo_dir, check=True, capture_output=True)
    return subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo_dir, check=True, capture_output=True, text=True
    ).stdout.strip()


def _write_single_skill_sandbox(sandbox: Path, upstream_repo: Path, commit: str, skill_name: str = "tdd") -> None:
    sandbox.mkdir(parents=True, exist_ok=True)
    dest_skill = sandbox / ".agents" / "skills" / skill_name
    shutil.copytree(upstream_repo / "skills" / skill_name, dest_skill, symlinks=True)
    (sandbox / ".claude").mkdir()
    os.symlink("../.agents/skills", sandbox / ".claude" / "skills")
    lock_data = {
        "schema_version": 1,
        "source": {
            "repository": "https://github.com/bajor/skills",
            "commit": commit,
        },
        "destination": ".agents/skills",
        "harness_links": {".claude/skills": "../.agents/skills"},
        "skills": {
            skill_name: {
                "tree_sha256": compute_tree_sha256(dest_skill),
                "files": compute_file_manifest(dest_skill),
            }
        },
    }
    (sandbox / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")


class Task066LSkillsSyncTests(unittest.TestCase):
    """Inline behavioral checks @task-066l (B1, B2, A1) and seeded deviations."""

    def test_b1_check_skills_passes_and_locks_five_added_skills(self) -> None:
        """@task-066l B1: offline check-skills passes and all 5 added skills are locked on disk."""
        proc = _run_check_skills_cli(ROOT)
        self.assertEqual(proc.returncode, 0, msg=f"{proc.stdout}\n{proc.stderr}")

        data, errors = load_skills_lock(ROOT)
        self.assertEqual(errors, [])
        assert data is not None
        skills = data["skills"]
        for name in REQUIRED_066L_SKILLS:
            self.assertIn(name, skills)
            self.assertTrue((ROOT / ".agents" / "skills" / name / "SKILL.md").is_file())

    def test_b1_apple_skills_retain_upstream_mit_notices(self) -> None:
        """@task-066l B1 notices: vendored Apple skills keep LICENSE and LICENSES/dimillian-skills-MIT.txt."""
        for apple_skill in APPLE_SKILLS:
            self.assertTrue((ROOT / ".agents" / "skills" / apple_skill / "LICENSE").is_file())
        self.assertTrue((ROOT / "LICENSES" / "dimillian-skills-MIT.txt").is_file())

    def test_b2_lic01_register_passes_with_dimillian_skills(self) -> None:
        """@task-066l B2 LIC-01: licenses.yaml passes with approved dimillian-skills entry."""
        self.assertEqual(check_licenses(ROOT), [])

    def test_b2_skl02_protected_paths_gate_skills_lock(self) -> None:
        """@task-066l B2 SKL-02: skills.lock.json and .agents/skills/** trigger policy-gate approval."""
        patterns, errors = load_protected_paths(ROOT)
        self.assertEqual(errors, [])
        self.assertIn("skills.lock.json", patterns)
        self.assertIn(".agents/skills/**", patterns)

        with tempfile.TemporaryDirectory(prefix="test-066l-pol-") as tmp:
            repo = Path(tmp)
            shutil.copytree(ROOT / ".github", repo / ".github")
            shutil.copytree(ROOT / "tools", repo / "tools")
            shutil.copy2(ROOT / "skills.lock.json", repo / "skills.lock.json")
            _init_git_repo(repo)
            subprocess.run(["git", "add", "-A"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "Base"], cwd=repo, check=True, capture_output=True)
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

    def test_seeded_deviation_nonexistent_commit_fails_make_check_skills(self) -> None:
        """@task-066l seeded deviation 2a: nonexistent 40-hex commit fails make check-skills."""
        with tempfile.TemporaryDirectory(prefix="test-066l-commit-") as tmp:
            tmp_root = Path(tmp) / "sandbox"
            tmp_root.mkdir()
            _copy_skill_sandbox(tmp_root, include_make=True)
            fake_remote = Path(tmp) / "fake-skills-remote"
            _build_fake_upstream_repo(fake_remote)

            data = json.loads((tmp_root / "skills.lock.json").read_text(encoding="utf-8"))
            data["source"]["commit"] = "deadbeef" * 5
            (tmp_root / "skills.lock.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

            local_env = {k: v for k, v in os.environ.items() if k != "CI"}
            proc = subprocess.run(
                ["make", "check-skills", f"PYTHON={sys.executable}", f"SKILLS_SOURCE={fake_remote}"],
                cwd=tmp_root,
                env=local_env,
                capture_output=True,
                text=True,
                check=False,
            )
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="make check-skills allowed nonexistent source.commit")
            self.assertIn("SKL-01", combined)
            self.assertIn("source.commit", combined)

    def test_seeded_deviation_wrong_tree_sha_fails_check_skills(self) -> None:
        """@task-066l seeded deviation 2b: wrong tree_sha256 alone fails check-skills."""
        with tempfile.TemporaryDirectory(prefix="test-066l-tree-") as tmp:
            tmp_root = Path(tmp)
            _copy_skill_sandbox(tmp_root)

            data = json.loads((tmp_root / "skills.lock.json").read_text(encoding="utf-8"))
            data["skills"]["apple-build-verify"]["tree_sha256"] = "0" * 64
            (tmp_root / "skills.lock.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

            proc = _run_check_skills_cli(tmp_root)
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed wrong tree_sha256")
            self.assertIn("SKL-01", combined)
            self.assertIn("apple-build-verify", combined)

    def test_verify_source_rejects_consistent_hand_edit_against_upstream(self) -> None:
        """@task-066l stop condition: re-hashed hand edit still fails --verify-source vs upstream."""
        with tempfile.TemporaryDirectory(prefix="test-066l-handedit-") as tmp:
            upstream = Path(tmp) / "upstream"
            commit = _build_fake_upstream_repo(upstream, skill_name="tdd")
            sandbox = Path(tmp) / "sandbox"
            _write_single_skill_sandbox(sandbox, upstream, commit, skill_name="tdd")

            skill_dir = sandbox / ".agents" / "skills" / "tdd"
            skill_md = skill_dir / "SKILL.md"
            skill_md.write_bytes(skill_md.read_bytes() + b"\nHand edit.\n")
            lock_data = json.loads((sandbox / "skills.lock.json").read_text(encoding="utf-8"))
            lock_data["skills"]["tdd"]["tree_sha256"] = compute_tree_sha256(skill_dir)
            lock_data["skills"]["tdd"]["files"] = compute_file_manifest(skill_dir)
            (sandbox / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")

            self.assertEqual(check_skills(sandbox), [])
            errs = check_skills(sandbox, verify_source=True, source_override=str(upstream))
            self.assertTrue(
                any("tdd" in err and "does not match upstream" in err for err in errs),
                errs,
            )

    def test_verify_source_rejects_non_main_commit(self) -> None:
        """@task-066l provenance: commit on a non-main branch fails --verify-source."""
        with tempfile.TemporaryDirectory(prefix="test-066l-branch-") as tmp:
            upstream = Path(tmp) / "upstream"
            _build_fake_upstream_repo(upstream, skill_name="tdd")
            subprocess.run(["git", "checkout", "-b", "feature/unmerged"], cwd=upstream, check=True, capture_output=True)
            skill_md = upstream / "skills" / "tdd" / "SKILL.md"
            skill_md.write_text(skill_md.read_text(encoding="utf-8") + "feature\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=upstream, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "Unmerged branch edit"], cwd=upstream, check=True, capture_output=True)
            branch_sha = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=upstream, check=True, capture_output=True, text=True
            ).stdout.strip()

            sandbox = Path(tmp) / "sandbox"
            _write_single_skill_sandbox(sandbox, upstream, branch_sha, skill_name="tdd")

            errs = check_skills(sandbox, verify_source=True, source_override=str(upstream))
            self.assertTrue(any("source.commit" in err and "main" in err for err in errs), errs)

    def test_skl01_rejects_missing_files_manifest(self) -> None:
        """@task-066l hardening: removing per-file manifest fails SKL-01."""
        with tempfile.TemporaryDirectory(prefix="test-066l-nofiles-") as tmp:
            sandbox = Path(tmp)
            _copy_skill_sandbox(sandbox)
            lock_data = json.loads((sandbox / "skills.lock.json").read_text(encoding="utf-8"))
            del lock_data["skills"]["tdd"]["files"]
            (sandbox / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")
            errs = check_skills(sandbox)
            self.assertTrue(any("tdd" in err and "files" in err for err in errs), errs)

    def test_skl01_rejects_symlinked_skill_directory(self) -> None:
        """@task-066l hardening: symlinked skill directory fails SKL-01."""
        with tempfile.TemporaryDirectory(prefix="test-066l-symlink-") as tmp:
            base = Path(tmp)
            sandbox = base / "sandbox"
            sandbox.mkdir()
            _copy_skill_sandbox(sandbox)
            outside = base / "outside-tdd"
            shutil.move(str(sandbox / ".agents" / "skills" / "tdd"), str(outside))
            os.symlink(str(outside), sandbox / ".agents" / "skills" / "tdd")
            errs = check_skills(sandbox)
            self.assertTrue(any("tdd" in err and "symlink" in err for err in errs), errs)

    def test_skl01_rejects_file_mode_drift(self) -> None:
        """@task-066l hardening: dropping executable bit on inspect_diff.py fails SKL-01."""
        with tempfile.TemporaryDirectory(prefix="test-066l-mode-") as tmp:
            sandbox = Path(tmp)
            _copy_skill_sandbox(sandbox)
            script = sandbox / ".agents" / "skills" / "simplicity-and-reuse" / "scripts" / "inspect_diff.py"
            os.chmod(script, script.stat().st_mode & ~(stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))
            errs = check_skills(sandbox)
            self.assertTrue(
                any("simplicity-and-reuse" in err and "scripts/inspect_diff.py" in err and "mode" in err for err in errs),
                errs,
            )


if __name__ == "__main__":
    unittest.main()
