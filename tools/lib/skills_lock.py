"""Vendored skill lock verification (SKL-01) and syncing (skills-sync)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path
from typing import Any

ALLOWED_SKILL_REPOS = frozenset(
    {
        "https://github.com/bajor/skills",
        "https://github.com/bajor/skills.git",
        "https://github.com/bajor/agents",
        "https://github.com/bajor/agents.git",
    }
)
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
REGULAR_MODE = "100644"
EXEC_MODE = "100755"
VALID_FILE_MODES = frozenset({REGULAR_MODE, EXEC_MODE})


def _file_git_mode(path: Path) -> str:
    return EXEC_MODE if bool(path.stat().st_mode & stat.S_IXUSR) else REGULAR_MODE


def compute_file_manifest(directory: Path) -> dict[str, dict[str, str]]:
    """Compute sorted relative-path -> {sha256, mode} for all non-symlink files."""
    files = sorted(
        (path for path in directory.rglob("*") if path.is_file() and not path.is_symlink()),
        key=lambda item: item.relative_to(directory).as_posix(),
    )
    return {
        file_path.relative_to(directory).as_posix(): {
            "sha256": hashlib.sha256(file_path.read_bytes()).hexdigest(),
            "mode": _file_git_mode(file_path),
        }
        for file_path in files
    }


def compute_tree_sha256(directory: Path) -> str:
    """Compute a deterministic SHA-256 over relative file paths and bytes inside directory."""
    hasher = hashlib.sha256()
    files = sorted(
        (path for path in directory.rglob("*") if path.is_file() and not path.is_symlink()),
        key=lambda item: item.relative_to(directory).as_posix(),
    )
    for file_path in files:
        rel = file_path.relative_to(directory).as_posix().encode("utf-8")
        data = file_path.read_bytes()
        hasher.update(rel)
        hasher.update(b"\x00")
        hasher.update(str(len(data)).encode("ascii"))
        hasher.update(b"\x00")
        hasher.update(data)
        hasher.update(b"\x00")
    return hasher.hexdigest()


def load_skills_lock(root: Path) -> tuple[dict[str, Any] | None, list[str]]:
    """Parse skills.lock.json and return (data, errors)."""
    lock_path = root / "skills.lock.json"
    if not lock_path.is_file():
        return None, ["SKL-01: skills.lock.json is missing"]
    try:
        data = json.loads(lock_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return None, [f"SKL-01: skills.lock.json is invalid JSON: {exc}"]
    if not isinstance(data, dict):
        return None, ["SKL-01: skills.lock.json root must be a JSON object"]
    return data, []


def _check_harness_links(root: Path, links: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    for link_rel, expected_target in links.items():
        link_path = root / link_rel
        if not link_path.is_symlink():
            errors.append(
                f"SKL-01: harness link {link_rel} is missing or not a symlink "
                f"(expected -> {expected_target})"
            )
            continue
        actual_target = os.readlink(link_path)
        if actual_target != expected_target:
            errors.append(
                f"SKL-01: harness link {link_rel} points to '{actual_target}', "
                f"expected '{expected_target}'"
            )
            continue
        if not link_path.is_dir():
            errors.append(
                f"SKL-01: harness link {link_rel} -> '{actual_target}' is dangling"
            )
    return errors


def _check_skill_files(
    dest_rel: str,
    skill_name: str,
    skill_dir: Path,
    expected_files: Any,
) -> list[str]:
    if not isinstance(expected_files, dict) or not expected_files:
        return [f"SKL-01: skill '{skill_name}' lock entry 'files' must be a non-empty mapping"]
    actual_files = compute_file_manifest(skill_dir)
    errors: list[str] = []
    for rel in sorted(set(expected_files.keys()) | set(actual_files.keys())):
        full_rel = f"{dest_rel}/{skill_name}/{rel}"
        exp_entry = expected_files.get(rel)
        act_entry = actual_files.get(rel)
        if exp_entry is None:
            errors.append(f"SKL-01: skill '{skill_name}' has unexpected file '{full_rel}'")
            continue
        if not isinstance(exp_entry, dict):
            errors.append(f"SKL-01: skill '{skill_name}' file '{full_rel}' lock entry must be an object")
            continue
        exp_sha = exp_entry.get("sha256")
        exp_mode = exp_entry.get("mode")
        if not isinstance(exp_sha, str) or not SHA64_RE.match(exp_sha):
            errors.append(
                f"SKL-01: skill '{skill_name}' file '{full_rel}' has invalid lock sha256 '{exp_sha}'"
            )
            continue
        if not isinstance(exp_mode, str) or exp_mode not in VALID_FILE_MODES:
            errors.append(
                f"SKL-01: skill '{skill_name}' file '{full_rel}' has invalid lock mode '{exp_mode}'"
            )
            continue
        if act_entry is None:
            errors.append(f"SKL-01: skill '{skill_name}' missing locked file '{full_rel}'")
            continue
        if act_entry["sha256"] != exp_sha:
            errors.append(
                f"SKL-01: skill '{skill_name}' file '{full_rel}' drifted "
                f"(expected {exp_sha}, got {act_entry['sha256']})"
            )
        if act_entry["mode"] != exp_mode:
            errors.append(
                f"SKL-01: skill '{skill_name}' file '{full_rel}' mode drifted "
                f"(expected {exp_mode}, got {act_entry['mode']})"
            )
    return errors


def _checkout_skills_source(
    source_url: str,
    ref: str,
    temp_dir: Path,
    *,
    require_on_main: bool = False,
) -> tuple[Path, str]:
    """Fetch source_url (supporting local paths and GitHub bajor/skills -> bajor/agents redirect)."""
    local_candidate = Path(source_url)
    checkout_dir = temp_dir / "skills-src"
    if local_candidate.exists():
        local_repo = local_candidate.resolve()
        checkout_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q"], cwd=checkout_dir, check=True, capture_output=True)
        if require_on_main:
            has_origin_main = (
                subprocess.run(
                    ["git", "-C", str(local_repo), "show-ref", "--verify", "--quiet", "refs/remotes/origin/main"],
                    check=False,
                    capture_output=True,
                ).returncode
                == 0
            )
            main_ref = "refs/remotes/origin/main" if has_origin_main else "refs/heads/main"
            subprocess.run(
                ["git", "fetch", "--quiet", str(local_repo), main_ref],
                cwd=checkout_dir,
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["git", "merge-base", "--is-ancestor", f"{ref}^{{commit}}", "FETCH_HEAD"],
                cwd=checkout_dir,
                check=True,
                capture_output=True,
            )
        else:
            subprocess.run(
                ["git", "fetch", "--quiet", str(local_repo), ref],
                cwd=checkout_dir,
                check=True,
                capture_output=True,
            )
        subprocess.run(
            ["git", "checkout", "--quiet", "--detach", ref],
            cwd=checkout_dir,
            check=True,
            capture_output=True,
        )
    elif require_on_main:
        subprocess.run(
            [
                "git",
                "-c",
                "http.followRedirects=true",
                "clone",
                "--quiet",
                "--no-checkout",
                "--single-branch",
                "--branch",
                "main",
                source_url,
                str(checkout_dir),
            ],
            check=True,
            capture_output=True,
        )
        subprocess.run(
            ["git", "-C", str(checkout_dir), "merge-base", "--is-ancestor", f"{ref}^{{commit}}", "refs/remotes/origin/main"],
            check=True,
            capture_output=True,
        )
        subprocess.run(
            ["git", "-C", str(checkout_dir), "checkout", "--quiet", "--detach", ref],
            check=True,
            capture_output=True,
        )
    else:
        checkout_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q"], cwd=checkout_dir, check=True, capture_output=True)
        fetch = subprocess.run(
            ["git", "-c", "http.followRedirects=true", "fetch", "--quiet", "--depth", "1", source_url, ref],
            cwd=checkout_dir,
            check=False,
            capture_output=True,
        )
        if fetch.returncode == 0:
            subprocess.run(
                ["git", "checkout", "--quiet", "--detach", "FETCH_HEAD"],
                cwd=checkout_dir,
                check=True,
                capture_output=True,
            )
        else:
            full_dir = temp_dir / "skills-src-full"
            subprocess.run(
                ["git", "-c", "http.followRedirects=true", "clone", "--quiet", "--no-checkout", source_url, str(full_dir)],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["git", "-C", str(full_dir), "checkout", "--quiet", "--detach", ref],
                check=True,
                capture_output=True,
            )
            checkout_dir = full_dir
    resolved = subprocess.run(
        ["git", "-C", str(checkout_dir), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    return checkout_dir, resolved


def _verify_source_provenance(
    repo_url: str,
    commit: str,
    skills: dict[str, Any],
    source_override: str | None = None,
) -> list[str]:
    effective_source = source_override or repo_url
    with tempfile.TemporaryDirectory(prefix="unpolar-skills-verify-") as tmp:
        try:
            src_dir, resolved_sha = _checkout_skills_source(
                effective_source,
                commit,
                Path(tmp),
                require_on_main=True,
            )
        except subprocess.CalledProcessError as exc:
            stderr = (exc.stderr or b"").decode("utf-8", errors="replace").strip()
            detail = f": {stderr}" if stderr else ""
            return [
                (
                    f"SKL-01: skills.lock.json source.commit '{commit}' could not be verified on main "
                    f"in '{effective_source}'{detail}"
                )
            ]
        if resolved_sha != commit:
            return [
                (
                    f"SKL-01: skills.lock.json source.commit '{commit}' resolved to '{resolved_sha}' "
                    f"in '{effective_source}'"
                )
            ]
        errors: list[str] = []
        for skill_name, meta in sorted(skills.items()):
            upstream_skill = src_dir / "skills" / skill_name
            if upstream_skill.is_symlink() or not upstream_skill.is_dir():
                errors.append(
                    f"SKL-01: skill '{skill_name}' not found at '{effective_source}@{commit}'"
                )
                continue
            expected_tree = meta.get("tree_sha256") if isinstance(meta, dict) else None
            upstream_tree = compute_tree_sha256(upstream_skill)
            if upstream_tree != expected_tree:
                errors.append(
                    f"SKL-01: skill '{skill_name}' lock tree_sha256 does not match upstream "
                    f"'{effective_source}@{commit}' (lock={expected_tree}, upstream={upstream_tree})"
                )
            expected_files = meta.get("files") if isinstance(meta, dict) else None
            upstream_files = compute_file_manifest(upstream_skill)
            if expected_files != upstream_files:
                errors.append(
                    f"SKL-01: skill '{skill_name}' lock files manifest does not match upstream "
                    f"'{effective_source}@{commit}'"
                )
        return errors


def check_skills(
    root: Path,
    verify_source: bool = False,
    source_override: str | None = None,
) -> list[str]:
    """Verify vendored skills and harness links match skills.lock.json (SKL-01)."""
    data, errors = load_skills_lock(root)
    if errors or data is None:
        return errors

    source = data.get("source")
    if not isinstance(source, dict):
        return ["SKL-01: skills.lock.json missing 'source' object"]
    repo_url = str(source.get("repository", "")).rstrip("/")
    commit = str(source.get("commit", ""))
    if repo_url not in ALLOWED_SKILL_REPOS:
        errors.append(
            f"SKL-01: skills.lock.json source.repository '{repo_url}' is not an allowed skills repo"
        )
    commit_valid = bool(SHA40_RE.match(commit))
    if not commit_valid:
        errors.append(
            f"SKL-01: skills.lock.json source.commit '{commit}' must be a 40-char lowercase SHA"
        )

    dest_rel = str(data.get("destination", ".agents/skills"))
    dest_root = root / dest_rel
    if dest_root.is_symlink():
        errors.append(f"SKL-01: destination '{dest_rel}' must not be a symlink")
    skills = data.get("skills")
    if not isinstance(skills, dict) or not skills:
        errors.append("SKL-01: skills.lock.json must list at least one locked skill")
        return errors

    for skill_name, meta in sorted(skills.items()):
        skill_dir = dest_root / skill_name
        if skill_dir.is_symlink():
            errors.append(f"SKL-01: locked skill '{skill_name}' at {dest_rel}/{skill_name} must not be a symlink")
            continue
        if not skill_dir.is_dir():
            errors.append(f"SKL-01: locked skill '{skill_name}' missing at {dest_rel}/{skill_name}")
            continue
        if not (skill_dir / "SKILL.md").is_file():
            errors.append(f"SKL-01: locked skill '{skill_name}' missing {dest_rel}/{skill_name}/SKILL.md")
            continue
        for symlink_path in sorted(p for p in skill_dir.rglob("*") if p.is_symlink()):
            rel = symlink_path.relative_to(skill_dir).as_posix()
            errors.append(
                f"SKL-01: skill '{skill_name}' contains disallowed symlink '{dest_rel}/{skill_name}/{rel}'"
            )
        errors.extend(
            _check_skill_files(dest_rel, skill_name, skill_dir, meta.get("files") if isinstance(meta, dict) else None)
        )
        expected_sha = meta.get("tree_sha256") if isinstance(meta, dict) else None
        actual_sha = compute_tree_sha256(skill_dir)
        if not isinstance(expected_sha, str) or actual_sha != expected_sha:
            errors.append(
                f"SKL-01: skill '{skill_name}' at {dest_rel}/{skill_name} drifted "
                f"(expected {expected_sha}, got {actual_sha})"
            )

    links = data.get("harness_links", {})
    if isinstance(links, dict):
        errors.extend(_check_harness_links(root, links))
    if verify_source and commit_valid and repo_url in ALLOWED_SKILL_REPOS:
        errors.extend(_verify_source_provenance(repo_url, commit, skills, source_override=source_override))
    return errors


def _copy_license_notices(src_dir: Path, root: Path) -> None:
    upstream_licenses = src_dir / "LICENSES"
    notices = [path for path in sorted(upstream_licenses.glob("*.txt")) if path.is_file() and not path.is_symlink()]
    if not notices:
        return
    licenses_dir = root / "LICENSES"
    licenses_dir.mkdir(parents=True, exist_ok=True)
    for notice_file in notices:
        shutil.copy2(notice_file, licenses_dir / notice_file.name)


def sync_skills(root: Path, ref: str, source_override: str | None = None) -> list[str]:
    """Copy locked skills from github.com/bajor/skills (or bajor/agents alias) at ref and update lock."""
    data, errors = load_skills_lock(root)
    if errors or data is None:
        return errors
    if not ref:
        return ["SKL-01: REF is required (for example: make skills-sync REF=<commit-sha>)"]

    source_info = data.get("source", {})
    repo_url = source_override or str(source_info.get("repository", "https://github.com/bajor/skills"))
    dest_rel = str(data.get("destination", ".agents/skills"))
    dest_root = root / dest_rel
    dest_root.mkdir(parents=True, exist_ok=True)
    skills = data.get("skills", {})
    if not isinstance(skills, dict) or not skills:
        return ["SKL-01: skills.lock.json has no skills to sync"]

    with tempfile.TemporaryDirectory(prefix="unpolar-skills-sync-") as tmp:
        try:
            src_dir, resolved_sha = _checkout_skills_source(repo_url, ref, Path(tmp))
        except subprocess.CalledProcessError as exc:
            stderr = (exc.stderr or b"").decode("utf-8", errors="replace").strip()
            detail = f": {stderr}" if stderr else ""
            return [f"SKL-01: failed to checkout '{ref}' from '{repo_url}'{detail}"]
        new_skills: dict[str, dict[str, Any]] = {}
        for skill_name in sorted(skills.keys()):
            upstream_skill = src_dir / "skills" / skill_name
            if not upstream_skill.is_dir():
                return [f"SKL-01: skill '{skill_name}' not found at {repo_url}@{resolved_sha}"]
            target_dir = dest_root / skill_name
            if target_dir.is_symlink():
                target_dir.unlink()
            elif target_dir.exists():
                shutil.rmtree(target_dir)
            shutil.copytree(upstream_skill, target_dir, symlinks=True)
            new_skills[skill_name] = {
                "tree_sha256": compute_tree_sha256(target_dir),
                "files": compute_file_manifest(target_dir),
            }
        _copy_license_notices(src_dir, root)

    data["source"]["commit"] = resolved_sha
    data["skills"] = new_skills
    (root / "skills.lock.json").write_text(
        json.dumps(data, indent=2) + "\n",
        encoding="utf-8",
    )

    links = data.get("harness_links", {})
    if isinstance(links, dict):
        for link_rel, target in links.items():
            link_path = root / link_rel
            link_path.parent.mkdir(parents=True, exist_ok=True)
            if link_path.is_symlink() or link_path.exists():
                link_path.unlink()
            os.symlink(target, link_path)

    return check_skills(root)
