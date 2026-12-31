"""Git commit, evidence-walk, and code-tree hash helpers for HIST-01 metrics history."""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Any

from .git_utils import match_glob, run_git

HISTORY_DIR_REL = "docs/measurements/history"
EVIDENCE_ONLY_PREFIXES: tuple[str, ...] = (
    "docs/measurements/history/",
    "docs/measurements/charts/",
)
MEASURED_PATH_PATTERNS: tuple[str, ...] = (
    "Sources/**", "contract/**", "bench/**", "Package.swift", "Package.resolved",
    "tools/llama/**", "tools/trim_vocab.py", "tools/generate_bundled_manifests.py", "Makefile",
)
NON_MEASURED_SOURCE_PREFIXES: tuple[str, ...] = (
    "Sources/perf-charts/",
)
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA256_TAGGED_RE = re.compile(r"^sha256:[0-9a-f]{64}$")


def is_measured_path(rel_path: str) -> bool:
    """Return True if rel_path affects measured inference/qualification execution."""
    if rel_path.startswith(NON_MEASURED_SOURCE_PREFIXES):
        return False
    return any(match_glob(rel_path, pat) for pat in MEASURED_PATH_PATTERNS)


def compute_code_tree_hash(root: Path, ref: str = "HEAD") -> str:
    """Compute deterministic SHA-256 of tracked tree excluding evidence-only directories."""
    proc = run_git(root, ["ls-tree", "-r", "-z", ref])
    rows: list[str] = []
    for raw in proc.stdout.split(b"\x00"):
        if not raw:
            continue
        meta, _, path_bytes = raw.partition(b"\t")
        rel_path = path_bytes.decode("utf-8", errors="replace")
        if rel_path.startswith(EVIDENCE_ONLY_PREFIXES):
            continue
        rows.append(f"{meta.decode('utf-8', errors='replace')}\t{rel_path}")
    rows.sort()
    digest = hashlib.sha256("\n".join(rows).encode("utf-8")).hexdigest()
    return f"sha256:{digest}"


def resolve_effective_measured_commit(root: Path, head: str = "HEAD") -> tuple[str | None, str | None]:
    """Walk back past strictly evidence-only commits to find the commit requiring measurement."""
    proc = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if proc.returncode != 0:
        return None, f"HIST-01: cannot resolve git ref '{head}'"
    cursor = proc.stdout.decode("utf-8", errors="replace").strip()

    while True:
        files_proc = run_git(
            root,
            ["diff-tree", "--no-commit-id", "--name-only", "-r", "--root", "-z", cursor],
            check=False,
        )
        if files_proc.returncode != 0:
            return None, f"HIST-01: failed to inspect changed files at {cursor}"
        changed = [
            item.decode("utf-8", errors="replace")
            for item in files_proc.stdout.split(b"\x00")
            if item
        ]
        if not changed or not all(path.startswith(EVIDENCE_ONLY_PREFIXES) for path in changed):
            return cursor, None
        parent_proc = run_git(root, ["rev-parse", "--verify", f"{cursor}^"], check=False)
        if parent_proc.returncode != 0:
            return cursor, None
        cursor = parent_proc.stdout.decode("utf-8", errors="replace").strip()


def resolve_entry_commit(
    root: Path,
    entry_rel: str,
    entry: dict[str, Any],
    *,
    anchor_ref: str | None = None,
) -> str | None:
    """Resolve an entry's measured commit, verifying code_tree_hash and rebase-merged SHAs."""
    measured_commit = str(entry.get("measured_commit") or "")
    expected_hash = str(entry.get("code_tree_hash") or "")
    if not SHA40_RE.match(measured_commit) or not SHA256_TAGGED_RE.match(expected_hash):
        return None
    search_ref = anchor_ref or "HEAD"
    exists = run_git(root, ["cat-file", "-e", f"{measured_commit}^{{commit}}"], check=False).returncode == 0
    if (
        exists
        and run_git(root, ["merge-base", "--is-ancestor", measured_commit, search_ref], check=False).returncode == 0
    ):
        if compute_code_tree_hash(root, ref=measured_commit) == expected_hash:
            return measured_commit
        return None
    added_proc = run_git(
        root, ["log", "--diff-filter=A", "-n", "1", "--format=%H", search_ref, "--", entry_rel], check=False
    )
    added_sha = added_proc.stdout.decode("utf-8", errors="replace").strip() if added_proc.returncode == 0 else ""
    if not added_sha:
        return None
    eff_sha, _ = resolve_effective_measured_commit(root, head=added_sha)
    if eff_sha is None:
        return None
    if expected_hash == compute_code_tree_hash(root, ref=eff_sha):
        return eff_sha
    return None


def load_committed_history_map(root: Path, git_ref: str) -> dict[str, dict[str, Any]]:
    """Load all valid JSON history entries committed in git_ref's tree under HISTORY_DIR_REL."""
    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", git_ref, "--", HISTORY_DIR_REL], check=False
    )
    if ls_proc.returncode != 0:
        return {}
    out: dict[str, dict[str, Any]] = {}
    for raw in ls_proc.stdout.split(b"\x00"):
        if not raw:
            continue
        rel = raw.decode("utf-8", errors="replace")
        name = Path(rel).name
        if name == "README.md" or name.startswith(".") or Path(rel).suffix.lower() != ".json":
            continue
        blob = run_git(root, ["show", f"{git_ref}:{rel}"], check=False)
        if blob.returncode != 0:
            continue
        try:
            data = json.loads(blob.stdout.decode("utf-8", errors="replace"))
        except json.JSONDecodeError:
            continue
        if isinstance(data, dict):
            out[rel] = data
    return out


def resolve_main_ref_for_check(root: Path, fallback_commit: str) -> str:
    """Resolve main's ancestry tip (origin/main -> main -> fallback)."""
    for candidate in ("origin/main", "main"):
        proc = run_git(root, ["rev-parse", "--verify", f"{candidate}^{{commit}}"], check=False)
        if proc.returncode == 0:
            return proc.stdout.decode("utf-8", errors="replace").strip()
    return fallback_commit


def resolve_baseline_anchor(
    root: Path,
    entry: dict[str, Any],
    measured_commit: str,
) -> tuple[str, str | None]:
    """Resolve the main-ancestry anchor commit for baseline selection (stable across branch/evidence rebases)."""
    main_tip = resolve_main_ref_for_check(root, measured_commit)
    mb_proc = run_git(root, ["merge-base", measured_commit, main_tip], check=False)
    live_mb = mb_proc.stdout.decode("utf-8", errors="replace").strip() if mb_proc.returncode == 0 else main_tip
    on_main = (
        run_git(root, ["merge-base", "--is-ancestor", measured_commit, main_tip], check=False).returncode == 0
    )
    recorded_anchor = entry.get("baseline_main_commit")
    if recorded_anchor is None:
        return live_mb, None
    if not isinstance(recorded_anchor, str) or not SHA40_RE.match(recorded_anchor):
        return live_mb, "field 'baseline_main_commit' must be a 40-char lowercase git SHA"
    if on_main and recorded_anchor == str(entry.get("measured_commit") or ""):
        return measured_commit, None
    if (
        run_git(root, ["merge-base", "--is-ancestor", recorded_anchor, measured_commit], check=False).returncode != 0
        or run_git(root, ["merge-base", "--is-ancestor", recorded_anchor, main_tip], check=False).returncode != 0
    ):
        return live_mb, f"field 'baseline_main_commit' ('{recorded_anchor}') is not an ancestor of measured_commit and main"
    if (
        not on_main
        and recorded_anchor != live_mb
        and compute_code_tree_hash(root, ref=recorded_anchor) != compute_code_tree_hash(root, ref=live_mb)
    ):
        return live_mb, f"field 'baseline_main_commit' ('{recorded_anchor}') must match merge-base with main ('{live_mb}')"
    return recorded_anchor, None


def load_baseline_data(
    root: Path,
    base_rec: str,
    *,
    entries_by_rel: dict[str, dict[str, Any]] | None,
    git_ref: str | None,
) -> dict[str, Any] | None:
    """Load a cited baseline JSON entry from git_ref (when set) or entries_by_rel/disk."""
    if base_rec.startswith("/") or ".." in Path(base_rec).parts:
        return None
    if git_ref is not None:
        blob = run_git(root, ["show", f"{git_ref}:{base_rec}"], check=False)
        if blob.returncode != 0:
            return None
        try:
            data = json.loads(blob.stdout.decode("utf-8", errors="replace"))
            return data if isinstance(data, dict) else None
        except json.JSONDecodeError:
            return None
    if entries_by_rel is not None and base_rec in entries_by_rel:
        return entries_by_rel[base_rec]
    candidate = root / base_rec
    if not candidate.is_file():
        return None
    try:
        data = json.loads(candidate.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


