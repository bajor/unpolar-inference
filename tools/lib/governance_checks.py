"""Governance gates: LIC-01 (licenses.yaml), OSS-01 (Apache-2.0 & isolation), HYG-01."""

from __future__ import annotations

import fcntl
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

BUILDKITE_PIPELINES_URL = "https://github.com/bajor/buildkite-pipelines.git"
BUILDKITE_PIPELINES_TAG = "v1.6.0"
BUILDKITE_PIPELINES_SHA = "87fedb004ce85dfe3f0a590bf6988bbc10c9a7e1"

VALID_LICENSE_STATUSES = frozenset({"approved", "conditional", "excluded"})
REQUIRED_APPROVED_INPUTS = frozenset({"llama-cpp", "basal-engine", "pstack-skills"})

FORBIDDEN_DEPENDENCY_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("unpolar-premium", re.compile(r"unpolar-premium", re.IGNORECASE)),
    ("et/unpolar/unpolar", re.compile(r"et/unpolar/unpolar(?![-a-z0-9])", re.IGNORECASE)),
    ("github.com/bajor/unpolar", re.compile(r"github\.com/bajor/unpolar(?![-a-z0-9])", re.IGNORECASE)),
    ("unpolar-training", re.compile(r"unpolar-training", re.IGNORECASE)),
)


def _parse_licenses_yaml(text: str) -> tuple[list[dict[str, str]], list[str]]:
    """Parse the constrained inputs-list schema of licenses.yaml using stdlib only."""
    entries: list[dict[str, str]] = []
    errors: list[str] = []
    in_inputs = False
    current: dict[str, str] | None = None

    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped == "inputs:":
            in_inputs = True
            continue
        if not in_inputs:
            errors.append(f"LIC-01: licenses.yaml:{line_no}: unexpected top-level line '{stripped}'")
            continue
        if stripped.startswith("- "):
            if current is not None:
                entries.append(current)
            current = {}
            rest = stripped[2:].strip()
            if ":" not in rest:
                errors.append(f"LIC-01: licenses.yaml:{line_no}: malformed list item '{stripped}'")
                continue
            key, val = rest.split(":", 1)
            current[key.strip()] = val.strip().strip("\"'")
        elif current is not None and ":" in stripped:
            key, val = stripped.split(":", 1)
            current[key.strip()] = val.strip().strip("\"'")
        else:
            errors.append(f"LIC-01: licenses.yaml:{line_no}: malformed entry line '{stripped}'")

    if current is not None:
        entries.append(current)
    return entries, errors


def check_licenses(root: Path) -> list[str]:
    """Validate this repository's own licenses.yaml register (LIC-01)."""
    lic_path = root / "licenses.yaml"
    if not lic_path.is_file():
        return ["LIC-01: licenses.yaml is missing at repository root"]

    entries, errors = _parse_licenses_yaml(lic_path.read_text(encoding="utf-8", errors="replace"))
    if not entries:
        errors.append("LIC-01: licenses.yaml must contain at least one entry under 'inputs:'")
        return errors

    seen: dict[str, str] = {}
    for entry in entries:
        entry_id = entry.get("id", "")
        if not entry_id:
            errors.append("LIC-01: licenses.yaml contains an entry without an 'id'")
            continue
        if entry_id in seen:
            errors.append(f"LIC-01: licenses.yaml has duplicate id '{entry_id}'")
            continue
        for field in ("kind", "license", "status"):
            if not entry.get(field):
                errors.append(f"LIC-01: licenses.yaml entry '{entry_id}' missing required '{field}'")
        status = entry.get("status", "")
        if status and status not in VALID_LICENSE_STATUSES:
            errors.append(
                f"LIC-01: licenses.yaml entry '{entry_id}' has invalid status '{status}'"
            )
        seen[entry_id] = status

    for required_id in sorted(REQUIRED_APPROVED_INPUTS):
        status = seen.get(required_id)
        if status != "approved":
            errors.append(
                f"LIC-01: licenses.yaml required input '{required_id}' must be 'approved' "
                f"(found: {status or 'missing'})"
            )
    return errors


def check_open_source(root: Path) -> list[str]:
    """Verify Apache-2.0 LICENSE, NOTICE, and zero consumer/private coupling (OSS-01)."""
    errors: list[str] = []
    license_path = root / "LICENSE"
    if not license_path.is_file():
        errors.append("OSS-01: LICENSE is missing at repository root")
    else:
        license_text = license_path.read_text(encoding="utf-8", errors="replace")
        if "Apache License" not in license_text or "Version 2.0, January 2004" not in license_text:
            errors.append("OSS-01: LICENSE must be Apache License, Version 2.0")

    if not (root / "NOTICE").is_file():
        errors.append("OSS-01: NOTICE is missing at repository root")

    scan_paths: list[Path] = []
    for rel in ("Package.swift", "Package.resolved", "skills.lock.json"):
        candidate = root / rel
        if candidate.is_file():
            scan_paths.append(candidate)
    buildkite_dir = root / ".buildkite"
    if buildkite_dir.is_dir():
        scan_paths.extend(sorted(path for path in buildkite_dir.rglob("*") if path.is_file()))

    for path in scan_paths:
        rel_path = path.relative_to(root).as_posix()
        text = path.read_text(encoding="utf-8", errors="replace")
        for label, pattern in FORBIDDEN_DEPENDENCY_PATTERNS:
            if pattern.search(text):
                errors.append(
                    f"OSS-01: {rel_path}: forbidden reference to '{label}' "
                    f"(inference repo must not depend on product, training, or private repos)"
                )
    return errors


def _git_head_sha(repo_dir: Path) -> str | None:
    proc = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "HEAD"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return proc.stdout.strip()


def _resolve_buildkite_pipelines_dir() -> Path:
    """Resolve pinned bajor/buildkite-pipelines#v1.6.0 checkout for HYG-01."""
    override = os.environ.get("UNPOLAR_BUILDKITE_PIPELINES_DIR")
    if override:
        override_path = Path(override)
        if not (override_path / "checks" / "repo-hygiene.sh").is_file():
            raise RuntimeError(
                f"HYG-01: UNPOLAR_BUILDKITE_PIPELINES_DIR '{override_path}' missing checks/repo-hygiene.sh"
            )
        return override_path

    xdg_env = os.environ.get("XDG_CACHE_HOME", "")
    xdg_cache = Path(xdg_env) if xdg_env and Path(xdg_env).is_absolute() else (Path.home() / ".cache")
    cache_root = xdg_cache / "unpolar-buildkite-pipelines"
    cache_root.mkdir(parents=True, exist_ok=True)
    cache_dir = cache_root / f"plugin-{BUILDKITE_PIPELINES_TAG}"
    lock_path = cache_root / f"plugin-{BUILDKITE_PIPELINES_TAG}.lock"

    with lock_path.open("a+", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        if cache_dir.is_dir() and _git_head_sha(cache_dir) == BUILDKITE_PIPELINES_SHA:
            return cache_dir

        with tempfile.TemporaryDirectory(prefix="bk-pipelines-", dir=cache_root) as tmp:
            clone_dest = Path(tmp) / "repo"
            subprocess.run(
                [
                    "git",
                    "clone",
                    "--depth",
                    "1",
                    "--branch",
                    BUILDKITE_PIPELINES_TAG,
                    BUILDKITE_PIPELINES_URL,
                    str(clone_dest),
                ],
                check=True,
                capture_output=True,
            )
            sha = _git_head_sha(clone_dest)
            if sha != BUILDKITE_PIPELINES_SHA:
                raise RuntimeError(
                    f"HYG-01: bajor/buildkite-pipelines#{BUILDKITE_PIPELINES_TAG} SHA mismatch "
                    f"(expected {BUILDKITE_PIPELINES_SHA}, got {sha})"
                )
            if cache_dir.exists():
                shutil.rmtree(cache_dir)
            shutil.move(str(clone_dest), str(cache_dir))
    return cache_dir


def check_hygiene(root: Path, staged: bool = False, skip_secrets: bool = False) -> list[str]:
    """Run pinned bajor/buildkite-pipelines#v1.6.0 repo-hygiene and secrets checks (HYG-01)."""
    try:
        plugin_dir = _resolve_buildkite_pipelines_dir()
    except (RuntimeError, OSError, subprocess.CalledProcessError) as exc:
        return [f"HYG-01: failed to resolve buildkite-pipelines#{BUILDKITE_PIPELINES_TAG}: {exc}"]

    args = ["--staged"] if staged else []
    checks = ["repo-hygiene.sh"] if skip_secrets else ["repo-hygiene.sh", "secrets.sh"]
    errors: list[str] = []
    for script_name in checks:
        script_path = plugin_dir / "checks" / script_name
        proc = subprocess.run(
            ["bash", str(script_path), *args],
            cwd=root,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            detail = (proc.stdout + "\n" + proc.stderr).strip()
            errors.append(f"HYG-01 ({script_name}): {detail}")
    return errors
