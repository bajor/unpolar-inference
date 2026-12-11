"""Git file discovery, staged/diff-scoped blob reading, and .gitattributes matching."""

from __future__ import annotations

import fnmatch
import subprocess
from dataclasses import dataclass
from pathlib import Path, PurePosixPath


@dataclass(frozen=True)
class FileSnapshot:
    """In-memory snapshot of a file's path and UTF-8 bytes."""

    rel_path: str
    content: bytes


def run_git(root: Path, args: list[str], check: bool = True) -> subprocess.CompletedProcess[bytes]:
    """Run a git command inside root and capture raw stdout/stderr."""
    return subprocess.run(
        ["git", *args],
        cwd=root,
        capture_output=True,
        check=check,
    )


def _normalize_rel_path(value: str) -> str:
    """Normalize a relative POSIX path without stripping leading dots from dotfiles."""
    norm = value
    while norm.startswith("./"):
        norm = norm[2:]
    return norm.lstrip("/")


def match_glob(path: str, pattern: str) -> bool:
    """Match a POSIX relative path against a glob supporting recursive '**'."""
    norm_path = _normalize_rel_path(path)
    norm_pattern = _normalize_rel_path(pattern)
    if "**" not in norm_pattern:
        return fnmatch.fnmatchcase(norm_path, norm_pattern)
    parts = norm_pattern.split("/**")
    if len(parts) == 2 and parts[1] == "":
        prefix = parts[0].rstrip("/")
        return norm_path == prefix or norm_path.startswith(prefix + "/")
    return PurePosixPath(norm_path).match(norm_pattern)


def load_vendored_patterns(root: Path) -> list[str]:
    """Return path patterns marked linguist-vendored or linguist-generated in .gitattributes."""
    attrs_file = root / ".gitattributes"
    if not attrs_file.is_file():
        return []
    patterns: list[str] = []
    for raw_line in attrs_file.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if len(fields) < 2:
            continue
        if any(attr in ("linguist-vendored", "linguist-generated") for attr in fields[1:]):
            patterns.append(fields[0])
    return patterns


def is_vendored_or_generated(rel_path: str, patterns: list[str]) -> bool:
    """Return True if rel_path matches any vendored or generated .gitattributes pattern."""
    return any(match_glob(rel_path, pattern) for pattern in patterns)


def _list_staged_paths(root: Path) -> list[str]:
    proc = run_git(root, ["diff", "--cached", "--name-only", "--diff-filter=ACMRT", "-z"])
    return [item.decode("utf-8") for item in proc.stdout.split(b"\x00") if item]


def list_changed_paths_since(root: Path, base: str, head: str = "HEAD") -> list[str]:
    """List paths added, copied, modified, renamed, or type-changed between base...head."""
    proc = run_git(root, ["diff", "--name-only", "--diff-filter=ACMRT", "-z", f"{base}...{head}"])
    return sorted(item.decode("utf-8") for item in proc.stdout.split(b"\x00") if item)


def _list_tracked_and_staged_paths(root: Path) -> list[str]:
    tracked_proc = run_git(root, ["ls-files", "-z"])
    tracked = {item.decode("utf-8") for item in tracked_proc.stdout.split(b"\x00") if item}
    staged = set(_list_staged_paths(root))
    deleted_proc = run_git(root, ["diff", "--name-only", "--diff-filter=D", "-z"], check=False)
    deleted = {item.decode("utf-8") for item in deleted_proc.stdout.split(b"\x00") if item}
    return sorted((tracked | staged) - deleted)


def read_file_snapshots(
    root: Path,
    staged: bool = False,
    base: str | None = None,
) -> list[FileSnapshot]:
    """Read staged index blobs, diff-scoped paths since base, or working-tree tracked+staged files."""
    if staged:
        snapshots: list[FileSnapshot] = []
        for rel_path in _list_staged_paths(root):
            blob = run_git(root, ["show", f":{rel_path}"])
            snapshots.append(FileSnapshot(rel_path=rel_path, content=blob.stdout))
        return snapshots
    rel_paths = (
        list_changed_paths_since(root, base=base) if base else _list_tracked_and_staged_paths(root)
    )
    snapshots = []
    for rel_path in rel_paths:
        full_path = root / rel_path
        if full_path.is_file() and not full_path.is_symlink():
            snapshots.append(FileSnapshot(rel_path=rel_path, content=full_path.read_bytes()))
    return snapshots
