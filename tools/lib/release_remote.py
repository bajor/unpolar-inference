"""Remote git snapshot, atomic tag+ledger push, and draft-safe GitHub Release helpers (078b)."""

from __future__ import annotations

import hashlib
import json
import subprocess
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .git_utils import run_git
from .policy_and_release import CI_TAGGER_EMAIL, CI_TAGGER_NAME
from .release_info import NONCANONICAL_RELEASE_TAG_RE, parse_release_tag

REMOTE_TAG_LEDGER_REF = "refs/rel02/tag-ledger"


@dataclass(frozen=True)
class RemoteReleaseSnapshot:
    has_origin: bool
    main_sha: str | None
    remote_tags: dict[str, str]
    noncanonical_tags: tuple[str, ...]
    ledger_known: dict[str, str]


def git_identity_args(root: Path) -> list[str]:
    args: list[str] = []
    if run_git(root, ["config", "user.name"], check=False).returncode != 0:
        args.extend(["-c", f"user.name={CI_TAGGER_NAME}"])
    if run_git(root, ["config", "user.email"], check=False).returncode != 0:
        args.extend(["-c", f"user.email={CI_TAGGER_EMAIL}"])
    return args


def repo_root_commit(root: Path) -> str | None:
    proc = run_git(root, ["rev-list", "--max-parents=0", "HEAD"], check=False)
    if proc.returncode != 0:
        return None
    lines = [
        ln.strip()
        for ln in proc.stdout.decode("utf-8", errors="replace").splitlines()
        if ln.strip()
    ]
    return lines[-1] if lines else None


def has_origin_remote(root: Path, remote: str = "origin") -> bool:
    return run_git(root, ["remote", "get-url", remote], check=False).returncode == 0


def load_git_ref_tag_ledger(root: Path) -> tuple[dict[str, str], list[str]]:
    """Read durable append-only post-078b tag ledger stored under refs/rel02/tag-ledger."""
    show = run_git(root, ["show", f"{REMOTE_TAG_LEDGER_REF}:release-tags.json"], check=False)
    if show.returncode != 0:
        return {}, []
    try:
        doc = json.loads(show.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        return {}, [f"REL-02: invalid {REMOTE_TAG_LEDGER_REF}: {exc}"]
    if not isinstance(doc, dict) or not isinstance(doc.get("releases"), dict):
        return {}, [f"REL-02: {REMOTE_TAG_LEDGER_REF} must contain a 'releases' object"]
    ledger_root = str(doc.get("root_commit") or "").strip()
    actual_root = repo_root_commit(root)
    if ledger_root and actual_root and ledger_root != actual_root:
        return {}, []
    known: dict[str, str] = {}
    for tag_name, meta in doc["releases"].items():
        if parse_release_tag(str(tag_name)) is None or not isinstance(meta, dict):
            continue
        commit = str(meta.get("commit") or "").strip()
        if commit:
            known[str(tag_name)] = commit
    return known, []


def fetch_remote_release_snapshot(
    root: Path,
    *,
    remote: str = "origin",
) -> tuple[RemoteReleaseSnapshot, list[str]]:
    """Fetch origin/main, all v* release tags, and refs/rel02/tag-ledger from one consistent snapshot."""
    if not has_origin_remote(root, remote=remote):
        ledger, errs = load_git_ref_tag_ledger(root)
        return RemoteReleaseSnapshot(False, None, {}, (), ledger), errs

    ls_proc = run_git(
        root,
        ["ls-remote", remote, "refs/heads/main", "refs/tags/*", REMOTE_TAG_LEDGER_REF],
        check=False,
    )
    if ls_proc.returncode != 0:
        detail = ls_proc.stderr.decode("utf-8", errors="replace").strip()
        return (
            RemoteReleaseSnapshot(True, None, {}, (), {}),
            [f"REL-02: failed to query remote snapshot from '{remote}': {detail}"],
        )

    main_sha: str | None = None
    has_remote_ledger = False
    direct: dict[str, str] = {}
    peeled: dict[str, str] = {}
    noncanonical: set[str] = set()
    for raw_line in ls_proc.stdout.decode("utf-8", errors="replace").splitlines():
        parts = raw_line.split()
        if len(parts) != 2:
            continue
        sha, ref_name = parts[0], parts[1]
        if ref_name == "refs/heads/main":
            main_sha = sha
        elif ref_name == REMOTE_TAG_LEDGER_REF:
            has_remote_ledger = True
        elif ref_name.startswith("refs/tags/"):
            tag_raw = ref_name[len("refs/tags/") :]
            is_peeled = tag_raw.endswith("^{}")
            tag = tag_raw[:-3] if is_peeled else tag_raw
            if NONCANONICAL_RELEASE_TAG_RE.match(tag):
                noncanonical.add(tag)
            elif parse_release_tag(tag) is not None:
                if is_peeled:
                    peeled[tag] = sha
                else:
                    direct[tag] = sha

    remote_tags = dict(direct)
    remote_tags.update(peeled)

    local_proc = run_git(
        root, ["for-each-ref", "--format=%(refname:short)", "refs/tags"], check=False
    )
    local_names = (
        set(local_proc.stdout.decode("utf-8", errors="replace").splitlines())
        if local_proc.returncode == 0
        else set()
    )

    refspecs: list[str] = []
    if main_sha is not None:
        refspecs.append("refs/heads/main:refs/remotes/origin/main")
    if has_remote_ledger:
        refspecs.append(f"+{REMOTE_TAG_LEDGER_REF}:{REMOTE_TAG_LEDGER_REF}")
    for tag in sorted(remote_tags):
        if tag not in local_names:
            refspecs.append(f"refs/tags/{tag}:refs/tags/{tag}")

    if refspecs:
        fetch_proc = run_git(root, ["fetch", "--no-tags", remote, *refspecs], check=False)
        if fetch_proc.returncode != 0:
            detail = fetch_proc.stderr.decode("utf-8", errors="replace").strip()
            return (
                RemoteReleaseSnapshot(True, main_sha, remote_tags, tuple(sorted(noncanonical)), {}),
                [f"REL-02: failed to fetch remote release snapshot from '{remote}': {detail}"],
            )

    ledger, ledger_errs = load_git_ref_tag_ledger(root)
    return (
        RemoteReleaseSnapshot(
            has_origin=True,
            main_sha=main_sha,
            remote_tags=remote_tags,
            noncanonical_tags=tuple(sorted(noncanonical)),
            ledger_known=ledger,
        ),
        ledger_errs,
    )


def prepare_local_ledger_entry(
    root: Path,
    *,
    tag: str,
    commit_sha: str,
) -> tuple[str | None, str | None]:
    """Update local refs/rel02/tag-ledger with tag -> commit_sha; return (prev_tip, error)."""
    existing, load_errs = load_git_ref_tag_ledger(root)
    if load_errs:
        return None, "\n".join(load_errs)
    prev_proc = run_git(root, ["rev-parse", "--verify", REMOTE_TAG_LEDGER_REF], check=False)
    prev_tip = prev_proc.stdout.decode("utf-8").strip() if prev_proc.returncode == 0 else None
    if existing.get(tag) == commit_sha:
        return prev_tip, None
    if tag in existing and existing[tag] != commit_sha:
        return (
            prev_tip,
            f"REL-02: {REMOTE_TAG_LEDGER_REF} already maps '{tag}' to "
            f"{existing[tag][:12]}, refusing overwrite with {commit_sha[:12]}",
        )
    merged = dict(existing)
    merged[tag] = commit_sha
    doc = {
        "schema": 1,
        "root_commit": repo_root_commit(root) or "",
        "releases": {k: {"commit": merged[k]} for k in sorted(merged)},
    }
    blob_proc = subprocess.run(
        ["git", "-C", str(root), "hash-object", "-w", "--stdin"],
        input=(json.dumps(doc, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if blob_proc.returncode != 0:
        return prev_tip, f"REL-02: failed writing {REMOTE_TAG_LEDGER_REF} blob"
    blob_sha = blob_proc.stdout.decode("utf-8").strip()
    tree_proc = subprocess.run(
        ["git", "-C", str(root), "mktree"],
        input=f"100644 blob {blob_sha}\trelease-tags.json\n".encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if tree_proc.returncode != 0:
        return prev_tip, f"REL-02: failed writing {REMOTE_TAG_LEDGER_REF} tree"
    tree_sha = tree_proc.stdout.decode("utf-8").strip()
    commit_cmd = ["git", "-C", str(root), *git_identity_args(root), "commit-tree", tree_sha]
    if prev_tip is not None:
        commit_cmd.extend(["-p", prev_tip])
    commit_cmd.extend(["-m", f"REL-02 ledger: record {tag} -> {commit_sha}"])
    new_commit = subprocess.run(commit_cmd, capture_output=True, check=False)
    if new_commit.returncode != 0:
        return prev_tip, f"REL-02: failed committing {REMOTE_TAG_LEDGER_REF}"
    tip_sha = new_commit.stdout.decode("utf-8").strip()
    run_git(root, ["update-ref", REMOTE_TAG_LEDGER_REF, tip_sha])
    return prev_tip, None


def rollback_local_ledger(root: Path, prev_tip: str | None) -> None:
    if prev_tip is None:
        run_git(root, ["update-ref", "-d", REMOTE_TAG_LEDGER_REF], check=False)
    else:
        run_git(root, ["update-ref", REMOTE_TAG_LEDGER_REF, prev_tip], check=False)


def push_tag_and_ledger_atomic(root: Path, *, tag: str, remote: str = "origin") -> str | None:
    """Atomically push both refs/tags/<tag> and refs/rel02/tag-ledger to origin."""
    proc = run_git(
        root,
        [
            "push",
            "--atomic",
            remote,
            f"refs/tags/{tag}",
            f"{REMOTE_TAG_LEDGER_REF}:{REMOTE_TAG_LEDGER_REF}",
        ],
        check=False,
    )
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", errors="replace").strip()
        return f"REL-02: atomic push of {tag} and {REMOTE_TAG_LEDGER_REF} failed: {detail}"
    return None


def _verify_existing_release_asset(
    run_gh: Callable[[list[str]], subprocess.CompletedProcess[str]],
    *,
    tag: str,
    repo_slug: str,
    asset: dict[str, Any],
    asset_name: str,
    expected_sha: str,
) -> tuple[bool, str]:
    """Verify an existing GitHub Release asset matches expected_sha via API digest or download."""
    raw_digest = str(asset.get("digest") or "").strip().lower()
    if raw_digest.startswith("sha256:"):
        actual = raw_digest[len("sha256:") :]
        if actual == expected_sha:
            return True, "api digest verified"
        return False, f"api digest mismatch (expected {expected_sha}, got {actual})"

    with tempfile.TemporaryDirectory(prefix="rel02-asset-verify-") as tmp_dir:
        dl_path = Path(tmp_dir) / asset_name
        dl = run_gh(
            [
                "gh",
                "release",
                "download",
                tag,
                "--pattern",
                asset_name,
                "--repo",
                repo_slug,
                "--output",
                str(dl_path),
            ]
        )
        if dl.returncode != 0 or not dl_path.is_file():
            detail = (dl.stderr or dl.stdout).strip()
            return False, f"failed to download existing {asset_name} for verification: {detail}"
        actual = hashlib.sha256(dl_path.read_bytes()).hexdigest()
        if actual != expected_sha:
            return False, f"downloaded {asset_name} mismatch (expected {expected_sha}, got {actual})"
        return True, "downloaded bytes verified"


def publish_github_release(
    root: Path,
    *,
    tag: str,
    release_json_path: Path,
    payload: dict[str, Any],
    evidence_ref: str | None,
    repo_slug: str,
    gh_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None = None,
) -> tuple[int, str]:
    """Create or safely resume a GitHub Release without ever clobbering published release assets."""
    def _run_gh(args: list[str]) -> subprocess.CompletedProcess[str]:
        if gh_runner is not None:
            return gh_runner(args)
        return subprocess.run(args, cwd=root, capture_output=True, text=True, check=False)

    existing = _run_gh(
        ["gh", "release", "view", tag, "--repo", repo_slug, "--json", "isDraft,assets"]
    )
    if existing.returncode == 0:
        try:
            rel_doc = json.loads(existing.stdout or "{}")
        except json.JSONDecodeError:
            rel_doc = {}
        is_draft = rel_doc.get("isDraft") is True
        expected_sha = hashlib.sha256(release_json_path.read_bytes()).hexdigest()
        asset = next(
            (
                a
                for a in (rel_doc.get("assets") or [])
                if isinstance(a, dict) and str(a.get("name") or "") == release_json_path.name
            ),
            None,
        )
        resumed_steps: list[str] = []
        if asset is None:
            upload_cmd = [
                "gh", "release", "upload", tag, str(release_json_path), "--repo", repo_slug
            ]
            if is_draft:
                upload_cmd.append("--clobber")
            upload = _run_gh(upload_cmd)
            if upload.returncode != 0:
                detail = (upload.stderr or upload.stdout).strip()
                return 1, f"REL-02: gh release upload {tag} failed: {detail}"
            resumed_steps.append("uploaded release.json")
        else:
            matches, detail = _verify_existing_release_asset(
                _run_gh,
                tag=tag,
                repo_slug=repo_slug,
                asset=asset,
                asset_name=release_json_path.name,
                expected_sha=expected_sha,
            )
            if not matches:
                if not is_draft:
                    return (
                        1,
                        f"REL-02: published GitHub Release {tag} already has mismatched "
                        f"{release_json_path.name} ({detail}); refusing to clobber published release",
                    )
                upload = _run_gh(
                    [
                        "gh", "release", "upload", tag, str(release_json_path),
                        "--repo", repo_slug, "--clobber",
                    ]
                )
                if upload.returncode != 0:
                    err = (upload.stderr or upload.stdout).strip()
                    return 1, f"REL-02: gh release upload {tag} failed: {err}"
                resumed_steps.append("replaced draft release.json")

        if is_draft:
            publish = _run_gh(
                ["gh", "release", "edit", tag, "--repo", repo_slug, "--draft=false"]
            )
            if publish.returncode != 0:
                detail = (publish.stderr or publish.stdout).strip()
                return 1, f"REL-02: gh release edit {tag} --draft=false failed: {detail}"
            resumed_steps.append("published draft")
        if not resumed_steps:
            return 0, f"REL-02: GitHub Release {tag} already published with verified {release_json_path.name}."
        return 0, f"REL-02: resumed GitHub Release {tag} ({', '.join(resumed_steps)}) on {repo_slug}"

    notes = (
        f"DecisionKit `{tag}`\n\n"
        f"- Source commit: `{payload['source_commit']}`\n"
        f"- Contract version: `{payload['contract_version']}`\n"
        f"- Chart index: `{payload['chart_index']['path']}` "
        f"(`{payload['chart_index']['chart_count']}` charts)\n"
    )
    if evidence_ref:
        notes += f"- CI evidence: {evidence_ref.strip()}\n"
    proc = _run_gh(
        [
            "gh", "release", "create", tag, str(release_json_path),
            "--repo", repo_slug, "--verify-tag",
            "--title", f"DecisionKit {tag}", "--notes", notes,
        ]
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        return 1, f"REL-02: gh release create {tag} failed: {detail}"
    return 0, f"REL-02: published GitHub Release {tag} on {repo_slug}"
