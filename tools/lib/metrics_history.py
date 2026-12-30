"""HIST-01 inference metrics history loader and commit-freshness gate (069a)."""

from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .git_utils import match_glob, run_git
from .metrics_history_git import (
    HISTORY_DIR_REL,
    MEASURED_PATH_PATTERNS,
    SHA40_RE,
    resolve_effective_measured_commit,
    resolve_entry_commit,
)
from .metrics_history_schema import validate_history_entry


@dataclass(frozen=True)
class LoadedHistoryEntry:
    """One parsed JSON history entry under docs/measurements/history/."""

    rel_path: str
    path: Path
    data: dict[str, Any]


def _is_measured_path(rel_path: str) -> bool:
    return any(match_glob(rel_path, pat) for pat in MEASURED_PATH_PATTERNS)


def _parse_entry_blob(
    rel: str, path: Path, text: str
) -> tuple[LoadedHistoryEntry | None, str | None]:
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        return None, f"HIST-01: {rel}: invalid JSON: {exc}"
    if not isinstance(data, dict):
        return None, f"HIST-01: {rel}: history entry root must be a JSON object"
    return LoadedHistoryEntry(rel_path=rel, path=path, data=data), None


def load_history_entries(
    root: Path, *, ref: str | None = None
) -> tuple[list[LoadedHistoryEntry], list[str]]:
    """Load and chronologically sort all JSON entries under docs/measurements/history/."""
    entries: list[LoadedHistoryEntry] = []
    errors: list[str] = []

    if ref is not None:
        ls_proc = run_git(
            root, ["ls-tree", "-r", "--name-only", "-z", ref, "--", HISTORY_DIR_REL], check=False
        )
        if ls_proc.returncode != 0:
            return [], []
        rel_paths = sorted(
            raw.decode("utf-8", errors="replace") for raw in ls_proc.stdout.split(b"\x00") if raw
        )
        for rel in rel_paths:
            name = Path(rel).name
            if name == "README.md" or name.startswith("."):
                continue
            if Path(rel).suffix.lower() != ".json":
                errors.append(f"HIST-01: {rel}: unexpected non-JSON artifact in {HISTORY_DIR_REL}/")
                continue
            blob = run_git(root, ["show", f"{ref}:{rel}"], check=False)
            if blob.returncode != 0:
                errors.append(f"HIST-01: {rel}: failed to read blob at {ref}")
                continue
            parsed, err = _parse_entry_blob(
                rel, root / rel, blob.stdout.decode("utf-8", errors="replace")
            )
            if err:
                errors.append(err)
            elif parsed is not None:
                entries.append(parsed)
    else:
        history_dir = root / HISTORY_DIR_REL
        if not history_dir.is_dir():
            return [], []
        for path in sorted(history_dir.iterdir()):
            if path.name == "README.md" or path.name.startswith("."):
                continue
            rel = path.relative_to(root).as_posix()
            if not path.is_file() or path.suffix.lower() != ".json":
                errors.append(f"HIST-01: {rel}: unexpected non-JSON artifact in {HISTORY_DIR_REL}/")
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except OSError as exc:
                errors.append(f"HIST-01: {rel}: unreadable file: {exc}")
                continue
            parsed, err = _parse_entry_blob(rel, path, text)
            if err:
                errors.append(err)
            elif parsed is not None:
                entries.append(parsed)

    entries.sort(key=lambda item: (str(item.data.get("recorded_at_utc") or ""), item.path.name))
    return entries, errors


def _dirty_measured_paths(root: Path) -> list[str]:
    dirty: set[str] = set()
    for args in (
        ["diff", "--name-only", "-z", "HEAD"],
        ["diff", "--cached", "--name-only", "-z", "HEAD"],
        ["ls-files", "--others", "--exclude-standard", "-z"],
    ):
        proc = run_git(root, args, check=False)
        if proc.returncode != 0:
            continue
        for raw in proc.stdout.split(b"\x00"):
            if raw:
                path = raw.decode("utf-8", errors="replace")
                if _is_measured_path(path):
                    dirty.add(path)
    return sorted(dirty)


def _check_freshness(
    root: Path,
    committed_entries: list[LoadedHistoryEntry],
    *,
    head: str,
    head_sha: str,
    committed_only: bool,
) -> list[str]:
    expected_sha, walk_err = resolve_effective_measured_commit(root, head=head_sha)
    if walk_err is not None or expected_sha is None:
        return [walk_err or "HIST-01: failed to resolve effective measured commit"]

    if not committed_entries:
        return [
            f"HIST-01: missing history entry under '{HISTORY_DIR_REL}/' for measured commit {expected_sha}"
        ]

    newest = committed_entries[-1]
    newest_commit = str(newest.data.get("measured_commit") or "")
    errors: list[str] = []

    if head == "HEAD" and not committed_only:
        dirty = _dirty_measured_paths(root)
        if dirty:
            errors.append(
                f"HIST-01: uncommitted changes to measured path(s) after '{newest.rel_path}': "
                + ", ".join(dirty)
            )

    anc_proc = run_git(
        root, ["merge-base", "--is-ancestor", newest_commit, head_sha], check=False
    )
    if not SHA40_RE.match(newest_commit) or anc_proc.returncode != 0:
        # Rebase merges rewrite commit SHAs while keeping the non-evidence tree identical (078a).
        rebased_sha = resolve_entry_commit(root, newest.rel_path, newest.data, anchor_ref=head_sha)
        if rebased_sha == expected_sha:
            return errors
        errors.append(
            f"HIST-01: {newest.rel_path}: field 'measured_commit' ('{newest_commit}') "
            f"is not an ancestor of {head_sha} (expected {expected_sha})"
        )
        return errors

    diff_proc = run_git(
        root, ["diff", "--name-only", "-z", f"{newest_commit}..{head_sha}"], check=False
    )
    if diff_proc.returncode == 0:
        touched_measured = sorted(
            path
            for raw in diff_proc.stdout.split(b"\x00")
            if raw
            for path in (raw.decode("utf-8", errors="replace"),)
            if _is_measured_path(path)
        )
        if touched_measured:
            errors.append(
                f"HIST-01: {newest.rel_path}: field 'measured_commit' ({newest_commit[:7]}) is stale; "
                f"measured path(s) changed after it: {', '.join(touched_measured)}"
            )

    if newest_commit != expected_sha:
        errors.append(
            f"HIST-01: {newest.rel_path}: field 'measured_commit' names {newest_commit}, "
            f"expected current measured commit {expected_sha}"
        )
    return errors


def _validate_loaded_entries(
    root: Path,
    entries: list[LoadedHistoryEntry],
    *,
    git_ref: str | None = None,
) -> list[str]:
    errors: list[str] = []
    entries_by_rel = {loaded.rel_path: loaded.data for loaded in entries}
    seen_record_ids: set[str] = set()
    for loaded in entries:
        errors.extend(
            validate_history_entry(
                root,
                loaded.data,
                loaded.rel_path,
                entries_by_rel=entries_by_rel,
                git_ref=git_ref,
            )
        )
        rec_id = str(loaded.data.get("record_id") or "")
        if rec_id:
            if rec_id in seen_record_ids:
                errors.append(
                    f"HIST-01: {loaded.rel_path}: duplicate field 'record_id' ('{rec_id}')"
                )
            seen_record_ids.add(rec_id)
    return errors


def check_metrics_history(
    root: Path,
    *,
    require_fresh: bool = False,
    head: str = "HEAD",
    committed_only: bool = False,
) -> list[str]:
    """Validate docs/measurements/history/ schema (always) and commit freshness (when require_fresh)."""
    use_git_tree = committed_only or head != "HEAD"
    head_sha: str | None = None
    if use_git_tree or require_fresh:
        head_proc = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
        if head_proc.returncode != 0:
            return [f"HIST-01: cannot resolve ref '{head}'"]
        head_sha = head_proc.stdout.decode("utf-8", errors="replace").strip()

    entries, errors = load_history_entries(root, ref=head_sha if use_git_tree else None)
    errors.extend(
        _validate_loaded_entries(root, entries, git_ref=head_sha if use_git_tree else None)
    )
    if not require_fresh or head_sha is None:
        return errors

    committed_entries = entries
    if not use_git_tree:
        committed_entries, tree_errors = load_history_entries(root, ref=head_sha)
        errors.extend(tree_errors)
        errors.extend(_validate_loaded_entries(root, committed_entries, git_ref=head_sha))
    errors.extend(
        _check_freshness(
            root,
            committed_entries,
            head=head,
            head_sha=head_sha,
            committed_only=committed_only,
        )
    )
    return errors
