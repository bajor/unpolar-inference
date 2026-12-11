"""Vendored skill lock verification (SKL-01) and syncing (skills-sync)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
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
    return errors


def check_skills(root: Path) -> list[str]:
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
    if not SHA40_RE.match(commit):
        errors.append(
            f"SKL-01: skills.lock.json source.commit '{commit}' must be a 40-char lowercase SHA"
        )

    dest_rel = str(data.get("destination", ".agents/skills"))
    dest_root = root / dest_rel
    skills = data.get("skills")
    if not isinstance(skills, dict) or not skills:
        errors.append("SKL-01: skills.lock.json must list at least one locked skill")
        return errors

    for skill_name, meta in sorted(skills.items()):
        skill_dir = dest_root / skill_name
        if not skill_dir.is_dir():
            errors.append(f"SKL-01: locked skill '{skill_name}' missing at {dest_rel}/{skill_name}")
            continue
        if not (skill_dir / "SKILL.md").is_file():
            errors.append(f"SKL-01: locked skill '{skill_name}' missing {dest_rel}/{skill_name}/SKILL.md")
            continue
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
    return errors


def _checkout_skills_source(source_url: str, ref: str, temp_dir: Path) -> tuple[Path, str]:
    """Fetch source_url (supporting local paths and GitHub bajor/skills -> bajor/agents redirect)."""
    local_candidate = Path(source_url)
    checkout_dir = temp_dir / "skills-src"
    clone_url = str(local_candidate.resolve()) if local_candidate.exists() else source_url
    subprocess.run(
        ["git", "-c", "http.followRedirects=true", "clone", "--no-checkout", clone_url, str(checkout_dir)],
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "-c", "http.followRedirects=true", "-C", str(checkout_dir), "fetch", "origin", ref],
        check=False,
        capture_output=True,
    )
    subprocess.run(
        ["git", "-C", str(checkout_dir), "checkout", "--detach", ref],
        check=True,
        capture_output=True,
    )
    resolved = subprocess.run(
        ["git", "-C", str(checkout_dir), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    return checkout_dir, resolved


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
        src_dir, resolved_sha = _checkout_skills_source(repo_url, ref, Path(tmp))
        new_skills: dict[str, dict[str, str]] = {}
        for skill_name in sorted(skills.keys()):
            upstream_skill = src_dir / "skills" / skill_name
            if not upstream_skill.is_dir():
                return [f"SKL-01: skill '{skill_name}' not found at {repo_url}@{resolved_sha}"]
            target_dir = dest_root / skill_name
            if target_dir.exists():
                shutil.rmtree(target_dir)
            shutil.copytree(upstream_skill, target_dir)
            new_skills[skill_name] = {"tree_sha256": compute_tree_sha256(target_dir)}

        pstack_license = src_dir / "LICENSES" / "pstack-MIT.txt"
        if pstack_license.is_file():
            licenses_dir = root / "LICENSES"
            licenses_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(pstack_license, licenses_dir / "pstack-MIT.txt")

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
