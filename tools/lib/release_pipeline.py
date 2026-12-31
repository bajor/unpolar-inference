"""REL-02 DecisionKit release pipeline and monotonic tag enforcement (078b)."""

from __future__ import annotations

import hashlib
import json
import subprocess
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .contract_checks import check_contract_package
from .format2_golden import check_format2_golden
from .git_utils import match_glob, run_git
from .metrics_history_git import HISTORY_DIR_REL
from .perf11_gate import check_perf11, check_perf_charts_portable
from .policy_and_release import CI_TAGGER_EMAIL, CI_TAGGER_NAME, _is_shallow_repo
from .release_info import (
    build_release_info,
    check_decisions_check_evidence_at_ref,
    format_canonical_json,
    parse_release_tag,
    read_contract_version,
    validate_perf11_artifact,
    verify_binary_targets_at_ref,
)

SHIPPED_PATH_PATTERNS: tuple[str, ...] = (
    "Sources/**",
    "contract/**",
    "Package.swift",
    "tools/llama/**",
)
NON_SHIPPED_SOURCE_PREFIXES: tuple[str, ...] = (
    "Sources/perf-charts/",
)
DEFAULT_GITHUB_REPO = "bajor/unpolar-inference"
RELEASE_TAGS_LEDGER_REL = "tools/release-tags.json"
REMOTE_TAG_LEDGER_REF = "refs/rel02/tag-ledger"
ZERO_SHA = "0" * 40


@dataclass(frozen=True)
class ReleaseTagRecord:
    tag: str
    major: int
    minor: int
    commit: str
    contract_version: int | None


@dataclass(frozen=True)
class ReleasePlan:
    tag: str | None
    reason: str
    already_tagged: bool = False


def is_shipped_path(rel_path: str) -> bool:
    """Return True if rel_path is part of the shipped DecisionKit engine/contract surface."""
    if rel_path.startswith(NON_SHIPPED_SOURCE_PREFIXES):
        return False
    return any(match_glob(rel_path, pattern) for pattern in SHIPPED_PATH_PATTERNS)


def _git_identity_args(root: Path) -> list[str]:
    args: list[str] = []
    if run_git(root, ["config", "user.name"], check=False).returncode != 0:
        args.extend(["-c", f"user.name={CI_TAGGER_NAME}"])
    if run_git(root, ["config", "user.email"], check=False).returncode != 0:
        args.extend(["-c", f"user.email={CI_TAGGER_EMAIL}"])
    return args


def _repo_root_commit(root: Path) -> str | None:
    proc = run_git(root, ["rev-list", "--max-parents=0", "HEAD"], check=False)
    if proc.returncode != 0:
        return None
    lines = [ln.strip() for ln in proc.stdout.decode("utf-8", errors="replace").splitlines() if ln.strip()]
    return lines[-1] if lines else None


def load_release_tags_ledger(root: Path) -> tuple[dict[str, str], set[str], list[str]]:
    """Load durable protected tag ledger tools/release-tags.json when root_commit matches this repo."""
    ledger_path = root / RELEASE_TAGS_LEDGER_REL
    if not ledger_path.is_file():
        return {}, set(), []
    try:
        doc = json.loads(ledger_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return {}, set(), [f"REL-02: invalid {RELEASE_TAGS_LEDGER_REL}: {exc}"]
    if not isinstance(doc, dict) or not isinstance(doc.get("releases"), dict):
        return {}, set(), [f"REL-02: {RELEASE_TAGS_LEDGER_REL} must contain a 'releases' object"]
    ledger_root = str(doc.get("root_commit") or "").strip()
    actual_root = _repo_root_commit(root)
    if ledger_root and actual_root and ledger_root != actual_root:
        return {}, set(), []
    known: dict[str, str] = {}
    legacy_pre_078b: set[str] = set()
    for tag_name, meta in doc["releases"].items():
        if parse_release_tag(str(tag_name)) is None or not isinstance(meta, dict):
            continue
        commit = str(meta.get("commit") or "").strip()
        if commit:
            known[str(tag_name)] = commit
        if meta.get("legacy_pre_078b") is True:
            legacy_pre_078b.add(str(tag_name))
    return known, legacy_pre_078b, []


def _load_git_ref_tag_ledger(root: Path, *, fetch_remote: bool = False) -> tuple[dict[str, str], list[str]]:
    """Read durable append-only post-078b tag ledger stored under refs/rel02/tag-ledger."""
    if fetch_remote and run_git(root, ["remote", "get-url", "origin"], check=False).returncode == 0:
        has_remote = run_git(root, ["ls-remote", "origin", REMOTE_TAG_LEDGER_REF], check=False)
        if has_remote.returncode == 0 and has_remote.stdout.strip():
            run_git(
                root,
                ["fetch", "origin", f"+{REMOTE_TAG_LEDGER_REF}:{REMOTE_TAG_LEDGER_REF}"],
                check=False,
            )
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
    actual_root = _repo_root_commit(root)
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


def _record_tag_in_remote_ledger(root: Path, *, tag: str, commit_sha: str, push: bool) -> str | None:
    """Append (tag -> commit_sha) to append-only refs/rel02/tag-ledger and push if requested."""
    existing, load_errs = _load_git_ref_tag_ledger(root, fetch_remote=push)
    if load_errs:
        return "\n".join(load_errs)
    if existing.get(tag) == commit_sha:
        return None
    if tag in existing and existing[tag] != commit_sha:
        return (
            f"REL-02: {REMOTE_TAG_LEDGER_REF} already maps '{tag}' to "
            f"{existing[tag][:12]}, refusing overwrite with {commit_sha[:12]}"
        )
    merged = dict(existing)
    merged[tag] = commit_sha
    doc = {
        "schema": 1,
        "root_commit": _repo_root_commit(root) or "",
        "releases": {k: {"commit": merged[k]} for k in sorted(merged)},
    }
    blob_proc = subprocess.run(
        ["git", "-C", str(root), "hash-object", "-w", "--stdin"],
        input=(json.dumps(doc, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if blob_proc.returncode != 0:
        return f"REL-02: failed writing {REMOTE_TAG_LEDGER_REF} blob"
    blob_sha = blob_proc.stdout.decode("utf-8").strip()
    tree_proc = subprocess.run(
        ["git", "-C", str(root), "mktree"],
        input=f"100644 blob {blob_sha}\trelease-tags.json\n".encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if tree_proc.returncode != 0:
        return f"REL-02: failed writing {REMOTE_TAG_LEDGER_REF} tree"
    tree_sha = tree_proc.stdout.decode("utf-8").strip()
    parent_proc = run_git(root, ["rev-parse", "--verify", REMOTE_TAG_LEDGER_REF], check=False)
    commit_cmd = ["git", "-C", str(root), *_git_identity_args(root), "commit-tree", tree_sha]
    if parent_proc.returncode == 0:
        commit_cmd.extend(["-p", parent_proc.stdout.decode("utf-8").strip()])
    commit_cmd.extend(["-m", f"REL-02 ledger: record {tag} -> {commit_sha}"])
    new_commit = subprocess.run(commit_cmd, capture_output=True, check=False)
    if new_commit.returncode != 0:
        return f"REL-02: failed committing {REMOTE_TAG_LEDGER_REF}"
    tip_sha = new_commit.stdout.decode("utf-8").strip()
    run_git(root, ["update-ref", REMOTE_TAG_LEDGER_REF, tip_sha])
    if push:
        push_proc = run_git(
            root,
            ["push", "origin", f"{REMOTE_TAG_LEDGER_REF}:{REMOTE_TAG_LEDGER_REF}"],
            check=False,
        )
        if push_proc.returncode != 0:
            detail = push_proc.stderr.decode("utf-8", errors="replace").strip()
            return f"REL-02: failed pushing {REMOTE_TAG_LEDGER_REF}: {detail}"
    return None


def list_release_tags(root: Path) -> list[ReleaseTagRecord]:
    """Return all vMAJOR.MINOR.0 tags sorted ascending by (major, minor)."""
    proc = run_git(
        root,
        ["for-each-ref", "--format=%(objectname) %(*objectname) %(refname:short)", "refs/tags"],
        check=False,
    )
    if proc.returncode != 0:
        return []
    records: list[ReleaseTagRecord] = []
    for raw_line in proc.stdout.decode("utf-8", errors="replace").splitlines():
        parts = raw_line.split()
        if len(parts) < 2:
            continue
        tag_name = parts[-1]
        parsed = parse_release_tag(tag_name)
        if parsed is None:
            continue
        commit_sha = parts[1] if len(parts) >= 3 and parts[1] else parts[0]
        ver, _ = read_contract_version(root, commit_sha)
        records.append(
            ReleaseTagRecord(
                tag=tag_name,
                major=parsed[0],
                minor=parsed[1],
                commit=commit_sha,
                contract_version=ver,
            )
        )
    records.sort(key=lambda rec: (rec.major, rec.minor))
    return records


def list_remote_release_tags(root: Path, remote: str = "origin") -> tuple[dict[str, str], str | None]:
    """Query remote vMAJOR.MINOR.0 release tags (peeled commits), ignoring asset tags."""
    if run_git(root, ["remote", "get-url", remote], check=False).returncode != 0:
        return {}, None
    proc = run_git(root, ["ls-remote", "--tags", remote], check=False)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", errors="replace").strip()
        return {}, f"REL-02: failed to query tags from '{remote}': {detail}"
    direct: dict[str, str] = {}
    peeled: dict[str, str] = {}
    for raw_line in proc.stdout.decode("utf-8", errors="replace").splitlines():
        parts = raw_line.split()
        if len(parts) != 2 or not parts[1].startswith("refs/tags/"):
            continue
        sha, ref_name = parts[0], parts[1][len("refs/tags/") :]
        if ref_name.endswith("^{}"):
            tag = ref_name[:-3]
            if parse_release_tag(tag) is not None:
                peeled[tag] = sha
        elif parse_release_tag(ref_name) is not None:
            direct[ref_name] = sha
    merged = dict(direct)
    merged.update(peeled)
    return merged, None


def _resolve_main_commit(
    root: Path,
    explicit_main: str | None,
    *,
    prefer_origin: bool = False,
) -> tuple[str | None, str | None]:
    if explicit_main:
        candidates: tuple[str, ...] = (explicit_main,)
    elif prefer_origin:
        candidates = ("refs/remotes/origin/main", "refs/heads/main")
    else:
        candidates = ("refs/heads/main", "refs/remotes/origin/main")
    for ref in candidates:
        proc = run_git(root, ["rev-parse", "--verify", f"{ref}^{{commit}}"], check=False)
        if proc.returncode == 0:
            return proc.stdout.decode("utf-8", errors="replace").strip(), None
    return None, "REL-02: cannot resolve main branch reference"


def _is_ancestor(root: Path, ancestor: str, descendant: str) -> bool:
    return (
        run_git(root, ["merge-base", "--is-ancestor", ancestor, descendant], check=False).returncode
        == 0
    )


def _ensure_unshallowed_for_release(root: Path) -> str | None:
    """Unshallow repository when origin exists so tag ancestry on main is accurate."""
    if not _is_shallow_repo(root):
        return None
    if run_git(root, ["remote", "get-url", "origin"], check=False).returncode != 0:
        return "REL-02: shallow repository without origin cannot verify release history"
    unshallow = run_git(root, ["fetch", "--unshallow", "--tags", "origin"], check=False)
    if unshallow.returncode != 0:
        detail = unshallow.stderr.decode("utf-8", errors="replace").strip()
        return f"REL-02: failed to unshallow repository history: {detail}"
    return None


def check_release_tag_invariants(
    root: Path,
    *,
    main_ref: str | None = None,
    known_tags: dict[str, str] | None = None,
    check_remote_tags: bool = False,
    verify_post_078b_tag_perf11: bool = False,
) -> list[str]:
    """Validate REL-02 tag invariants: on-main, monotonic, contract-consistent, never moved/deleted."""
    errors: list[str] = []
    ledger_known, legacy_pre_078b, ledger_errs = load_release_tags_ledger(root)
    errors.extend(ledger_errs)
    ref_ledger_known, ref_ledger_errs = _load_git_ref_tag_ledger(root, fetch_remote=check_remote_tags)
    errors.extend(ref_ledger_errs)

    remote_tags: dict[str, str] = {}
    if check_remote_tags:
        remote_tags, rem_err = list_remote_release_tags(root)
        if rem_err is not None:
            errors.append(rem_err)
        elif remote_tags:
            local_pre = {rec.tag for rec in list_release_tags(root)}
            missing_locally = sorted(set(remote_tags.keys()) - local_pre)
            if missing_locally:
                run_git(root, ["fetch", "--tags", "origin", "main"], check=False)

    tags = list_release_tags(root)
    if tags and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return [unshallow_err]
        tags = list_release_tags(root)
    local_by_tag = {rec.tag: rec.commit for rec in tags}

    main_sha: str | None = None
    if tags:
        main_sha, main_err = _resolve_main_commit(root, main_ref, prefer_origin=check_remote_tags)
        if main_err is not None:
            errors.append(main_err)

    for rec in tags:
        if main_sha is not None and not _is_ancestor(root, rec.commit, main_sha):
            errors.append(
                f"REL-02: release tag '{rec.tag}' points to commit {rec.commit[:12]} outside main"
            )
        if rec.contract_version is None:
            errors.append(f"REL-02: release tag '{rec.tag}' missing valid contract/VERSION")
        if verify_post_078b_tag_perf11 and rec.tag not in legacy_pre_078b:
            tag_perf_errs = check_perf11(
                root,
                head=rec.commit,
                branch="main",
                committed_only=True,
                require_floor_devices=True,
            )
            errors.extend(f"REL-02 ({rec.tag}): {err}" for err in tag_perf_errs)

    for prev, curr in zip(tags, tags[1:]):
        if not _is_ancestor(root, prev.commit, curr.commit):
            errors.append(
                f"REL-02: release tag '{curr.tag}' ({curr.commit[:12]}) does not descend from "
                f"previous tag '{prev.tag}' ({prev.commit[:12]})"
            )
        if prev.contract_version is None or curr.contract_version is None:
            continue
        if curr.major == prev.major and curr.contract_version != prev.contract_version:
            errors.append(
                f"REL-02: MINOR release '{curr.tag}' changed contract/VERSION "
                f"({prev.contract_version} -> {curr.contract_version}) relative to '{prev.tag}'"
            )
        if curr.major > prev.major and curr.contract_version <= prev.contract_version:
            errors.append(
                f"REL-02: MAJOR release '{curr.tag}' did not raise contract/VERSION "
                f"({prev.contract_version} -> {curr.contract_version}) relative to '{prev.tag}'"
            )
        if curr.tag not in legacy_pre_078b:
            if curr.contract_version > prev.contract_version:
                if curr.major != curr.contract_version or curr.minor != 0:
                    errors.append(
                        f"REL-02: MAJOR release '{curr.tag}' must be v{curr.contract_version}.0.0 "
                        f"for contract/VERSION {curr.contract_version}"
                    )
            elif curr.contract_version == prev.contract_version:
                if curr.major != prev.major or curr.minor != prev.minor + 1:
                    errors.append(
                        f"REL-02: MINOR release '{curr.tag}' must follow '{prev.tag}' as "
                        f"v{prev.major}.{prev.minor + 1}.0"
                    )

    baseline: dict[str, str] = dict(ledger_known)
    baseline.update(ref_ledger_known)
    if known_tags:
        baseline.update(known_tags)

    for tag_name, expected_sha in sorted(baseline.items()):
        if parse_release_tag(tag_name) is None:
            continue
        actual_sha = local_by_tag.get(tag_name)
        if actual_sha is None:
            errors.append(
                f"REL-02: release tag '{tag_name}' ({expected_sha[:12]}) was deleted; "
                "never delete vMAJOR.MINOR.0 tags"
            )
        elif actual_sha != expected_sha:
            errors.append(
                f"REL-02: release tag '{tag_name}' moved from {expected_sha[:12]} to "
                f"{actual_sha[:12]}; never move vMAJOR.MINOR.0 tags"
            )
        if check_remote_tags and remote_tags:
            rem_sha = remote_tags.get(tag_name)
            if rem_sha is None:
                errors.append(
                    f"REL-02: release tag '{tag_name}' ({expected_sha[:12]}) was deleted from origin; "
                    "never delete vMAJOR.MINOR.0 tags"
                )
            elif rem_sha != expected_sha:
                errors.append(
                    f"REL-02: remote release tag '{tag_name}' moved from {expected_sha[:12]} to "
                    f"{rem_sha[:12]}; never move vMAJOR.MINOR.0 tags"
                )

    if check_remote_tags and remote_tags:
        for r_tag, r_sha in sorted(remote_tags.items()):
            l_sha = local_by_tag.get(r_tag)
            if l_sha is not None and l_sha != r_sha:
                errors.append(
                    f"REL-02: release tag '{r_tag}' diverged between local ({l_sha[:12]}) "
                    f"and origin ({r_sha[:12]}); never move vMAJOR.MINOR.0 tags"
                )
    return errors


def _changed_files_in_range(root: Path, prev_commit: str | None, head_sha: str) -> list[str]:
    if prev_commit is None:
        proc = run_git(root, ["ls-tree", "-r", "--name-only", "-z", head_sha])
    else:
        proc = run_git(root, ["diff", "--name-only", "-z", f"{prev_commit}..{head_sha}"])
    return sorted(p.decode("utf-8", errors="replace") for p in proc.stdout.split(b"\x00") if p)


def _resolve_valid_base_sha(root: Path, base: str | None) -> str | None:
    if not base or base.strip() in ("", ZERO_SHA):
        return None
    proc = run_git(root, ["rev-parse", "--verify", f"{base.strip()}^{{commit}}"], check=False)
    return proc.stdout.decode("utf-8", errors="replace").strip() if proc.returncode == 0 else None


def determine_next_release(
    root: Path,
    *,
    head_sha: str,
    base: str | None = None,
) -> tuple[ReleasePlan, str | None]:
    """Decide whether head_sha should be tagged and what vMAJOR.MINOR.0 tag applies."""
    head_ver, ver_err = read_contract_version(root, head_sha)
    if ver_err is not None or head_ver is None:
        return ReleasePlan(None, ""), ver_err or "REL-02: missing contract/VERSION"

    tags = list_release_tags(root)
    reachable_tags = [rec for rec in tags if _is_ancestor(root, rec.commit, head_sha)]
    prev_tag = reachable_tags[-1] if reachable_tags else None

    if prev_tag is None and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return ReleasePlan(None, ""), unshallow_err
        tags = list_release_tags(root)
        reachable_tags = [rec for rec in tags if _is_ancestor(root, rec.commit, head_sha)]
        prev_tag = reachable_tags[-1] if reachable_tags else None

    if tags:
        latest = tags[-1]
        if not _is_ancestor(root, latest.commit, head_sha):
            return (
                ReleasePlan(None, ""),
                f"REL-02: commit {head_sha[:12]} does not descend from latest release tag "
                f"'{latest.tag}' ({latest.commit[:12]}); refusing out-of-order release",
            )

    if prev_tag is not None and prev_tag.commit == head_sha:
        return (
            ReleasePlan(
                prev_tag.tag,
                f"REL-02: {head_sha[:12]} is already tagged {prev_tag.tag}; tagging nothing.",
                already_tagged=True,
            ),
            None,
        )

    base_sha = _resolve_valid_base_sha(root, base)
    if base_sha is not None:
        push_changed = _changed_files_in_range(root, base_sha, head_sha)
        push_shipped = [p for p in push_changed if is_shipped_path(p)]
        push_history = [p for p in push_changed if p.startswith(f"{HISTORY_DIR_REL}/")]
        if not push_shipped:
            if push_history and prev_tag is not None:
                unreleased = _changed_files_in_range(root, prev_tag.commit, head_sha)
                if not any(is_shipped_path(p) for p in unreleased):
                    return (
                        ReleasePlan(None, f"REL-02: no shipped path changed in push; tagging nothing."),
                        None,
                    )
            else:
                return (
                    ReleasePlan(None, f"REL-02: no shipped path changed in push; tagging nothing."),
                    None,
                )
    else:
        changed = _changed_files_in_range(root, prev_tag.commit if prev_tag else None, head_sha)
        if not any(is_shipped_path(path) for path in changed):
            since = prev_tag.tag if prev_tag else "initial commit"
            return (
                ReleasePlan(None, f"REL-02: no shipped path changed since {since}; tagging nothing."),
                None,
            )

    if prev_tag is None:
        return ReleasePlan(f"v{head_ver}.0.0", f"initial MAJOR release v{head_ver}.0.0"), None
    if prev_tag.contract_version is None:
        return (
            ReleasePlan(None, ""),
            f"REL-02: previous release tag '{prev_tag.tag}' lacks valid contract/VERSION",
        )
    if head_ver < prev_tag.contract_version:
        return (
            ReleasePlan(None, ""),
            f"REL-02: contract/VERSION decreased ({prev_tag.contract_version} -> {head_ver})",
        )
    if head_ver > prev_tag.contract_version:
        next_tag = f"v{head_ver}.0.0"
        reason = f"MAJOR release {next_tag} (contract/VERSION {prev_tag.contract_version} -> {head_ver})"
    else:
        next_tag = f"v{prev_tag.major}.{prev_tag.minor + 1}.0"
        reason = f"MINOR release {next_tag} (contract/VERSION {head_ver} unchanged)"

    existing = run_git(root, ["rev-parse", "--verify", f"refs/tags/{next_tag}"], check=False)
    if existing.returncode == 0:
        existing_sha = run_git(root, ["rev-list", "-n", "1", next_tag]).stdout.decode("utf-8").strip()
        return (
            ReleasePlan(None, ""),
            f"REL-02: release tag '{next_tag}' already exists on {existing_sha[:12]}; never reuse or move tags",
        )
    return ReleasePlan(next_tag, reason), None


def _check_release_qualification(
    root: Path,
    head_sha: str,
    *,
    require_perf11: bool,
    verify_remote_assets: bool,
    perf11_artifact: Path | None = None,
    require_perf11_artifact: bool = False,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None = None,
) -> list[str]:
    _, bin_errs = verify_binary_targets_at_ref(
        root,
        head_sha,
        verify_remote_assets=verify_remote_assets,
        asset_checker=asset_checker,
    )
    errors = list(bin_errs)
    if require_perf11:
        errors.extend(check_contract_package(root))
        errors.extend(check_format2_golden(root))
        if require_perf11_artifact and perf11_artifact is None:
            errors.append(
                "REL-02: missing required live PERF-11 workflow evidence artifact (--perf11-artifact)"
            )
        if perf11_artifact is not None:
            _, art_errs = validate_perf11_artifact(root, perf11_artifact, source_commit=head_sha)
            errors.extend(art_errs)
        errors.extend(
            check_perf11(
                root,
                head=head_sha,
                branch="main",
                committed_only=True,
                require_floor_devices=True,
            )
        )
        errors.extend(check_decisions_check_evidence_at_ref(root, head_sha))
        errors.extend(check_perf_charts_portable(root))
    return errors


def check_rel02(
    root: Path,
    *,
    head: str = "HEAD",
    main_ref: str | None = None,
    require_main: bool = False,
    require_perf11: bool = False,
    verify_remote_assets: bool = False,
    check_remote_tags: bool = False,
    verify_post_078b_tag_perf11: bool = False,
    known_tags: dict[str, str] | None = None,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None = None,
) -> list[str]:
    """Run REL-02 release gate: tag invariants, main ancestry, binary targets, DEC-01, PERF-11."""
    rev = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return [f"REL-02: cannot resolve ref '{head}'"]
    head_sha = rev.stdout.decode("utf-8", errors="replace").strip()

    errors = check_release_tag_invariants(
        root,
        main_ref=main_ref,
        known_tags=known_tags,
        check_remote_tags=check_remote_tags,
        verify_post_078b_tag_perf11=verify_post_078b_tag_perf11,
    )
    if require_main:
        main_sha, main_err = _resolve_main_commit(root, main_ref)
        if main_err is not None:
            errors.append(main_err)
        elif main_sha is not None and not _is_ancestor(root, head_sha, main_sha):
            errors.append(
                f"REL-02: commit {head_sha[:12]} is outside main; never release from a branch"
            )

    errors.extend(
        _check_release_qualification(
            root,
            head_sha,
            require_perf11=require_perf11,
            verify_remote_assets=verify_remote_assets,
            asset_checker=asset_checker,
        )
    )
    return errors


def _publish_github_release(
    root: Path,
    *,
    tag: str,
    release_json_path: Path,
    payload: dict[str, Any],
    evidence_ref: str | None,
    repo_slug: str,
    gh_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None = None,
) -> tuple[int, str]:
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
        expected_digest = f"sha256:{hashlib.sha256(release_json_path.read_bytes()).hexdigest()}"
        matching_asset = next(
            (
                a
                for a in (rel_doc.get("assets") or [])
                if isinstance(a, dict)
                and str(a.get("name") or "") == release_json_path.name
                and str(a.get("digest") or "").strip().lower() == expected_digest
            ),
            None,
        )
        resumed_steps: list[str] = []
        if matching_asset is None:
            upload = _run_gh(
                [
                    "gh",
                    "release",
                    "upload",
                    tag,
                    str(release_json_path),
                    "--repo",
                    repo_slug,
                    "--clobber",
                ]
            )
            if upload.returncode != 0:
                detail = (upload.stderr or upload.stdout).strip()
                return 1, f"REL-02: gh release upload {tag} failed: {detail}"
            resumed_steps.append("uploaded release.json")
        if rel_doc.get("isDraft") is True:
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
            "gh",
            "release",
            "create",
            tag,
            str(release_json_path),
            "--repo",
            repo_slug,
            "--verify-tag",
            "--title",
            f"DecisionKit {tag}",
            "--notes",
            notes,
        ]
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        return 1, f"REL-02: gh release create {tag} failed: {detail}"
    return 0, f"REL-02: published GitHub Release {tag} on {repo_slug}"


def run_release_publish(
    root: Path,
    *,
    head: str = "HEAD",
    base: str | None = None,
    main_ref: str | None = None,
    require_main: bool = True,
    push: bool = False,
    publish_github_release: bool = False,
    dry_run: bool = False,
    verify_remote_assets: bool = False,
    evidence_ref: str | None = None,
    perf11_artifact: Path | None = None,
    require_perf11_artifact: bool = False,
    out_path: Path | None = None,
    repo_slug: str = DEFAULT_GITHUB_REPO,
    known_tags: dict[str, str] | None = None,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None = None,
    gh_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None = None,
) -> tuple[int, str]:
    """Execute the REL-02 release step on main: validate, tag vMAJOR.MINOR.0, emit release.json."""
    if not require_main and (push or publish_github_release):
        return (
            1,
            "REL-02: --allow-non-main is forbidden with --push or --publish-github-release; "
            "releases must target canonical main",
        )
    if (push or publish_github_release) and main_ref not in (None, "refs/remotes/origin/main"):
        return (
            1,
            f"REL-02: --main-ref '{main_ref}' override is forbidden with --push or "
            "--publish-github-release; releases must target canonical origin/main",
        )
    if push:
        fetch_tags = run_git(root, ["fetch", "--tags", "origin", "main"], check=False)
        if fetch_tags.returncode != 0:
            detail = fetch_tags.stderr.decode("utf-8", errors="replace").strip()
            return 1, f"REL-02: failed to fetch remote tags/main from origin: {detail}"

    rev = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return 1, f"REL-02: cannot resolve ref '{head}'"
    head_sha = rev.stdout.decode("utf-8", errors="replace").strip()

    tag_errors = check_release_tag_invariants(
        root,
        main_ref=main_ref,
        known_tags=known_tags,
        check_remote_tags=push,
    )
    if require_main:
        main_sha, main_err = _resolve_main_commit(
            root, main_ref, prefer_origin=(push or publish_github_release)
        )
        if main_err is not None:
            tag_errors.append(main_err)
        elif main_sha is not None and not _is_ancestor(root, head_sha, main_sha):
            tag_errors.append(
                f"REL-02: commit {head_sha[:12]} is outside main; never release from a branch"
            )
    if tag_errors:
        return 1, "\n".join(tag_errors)

    plan, plan_err = determine_next_release(root, head_sha=head_sha, base=base)
    if plan_err is not None:
        return 1, plan_err
    if plan.tag is None:
        return 0, plan.reason
    if plan.already_tagged and not publish_github_release:
        return 0, plan.reason

    gate_errors = _check_release_qualification(
        root,
        head_sha,
        require_perf11=True,
        verify_remote_assets=verify_remote_assets,
        perf11_artifact=perf11_artifact,
        require_perf11_artifact=require_perf11_artifact,
        asset_checker=asset_checker,
    )
    if gate_errors:
        return 1, "\n".join(gate_errors)

    if dry_run:
        verb = "resume release for" if plan.already_tagged else "tag"
        return 0, f"REL-02: dry-run would {verb} {plan.tag} on {head_sha} ({plan.reason})"

    created_tag = False
    if not plan.already_tagged:
        run_git(
            root,
            [
                *_git_identity_args(root),
                "tag",
                "-a",
                plan.tag,
                "-m",
                f"DecisionKit {plan.tag} ({plan.reason})",
                head_sha,
            ],
        )
        created_tag = True

    payload, info_errs = build_release_info(root, plan.tag, perf11_artifact=perf11_artifact)
    if info_errs or payload is None:
        if created_tag:
            run_git(root, ["tag", "-d", plan.tag], check=False)
        return 1, "\n".join(info_errs or ["REL-02: failed to assemble release.json"])

    canonical = format_canonical_json(payload)
    if out_path is not None:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(canonical + "\n", encoding="utf-8")

    if push:
        run_git(root, ["push", "origin", f"refs/tags/{plan.tag}"])
    ledger_err = _record_tag_in_remote_ledger(root, tag=plan.tag, commit_sha=head_sha, push=push)
    if ledger_err is not None:
        return 1, ledger_err
    if publish_github_release:
        if out_path is None:
            return 1, "REL-02: --publish-github-release requires --out <path/to/release.json>"
        gh_code, gh_msg = _publish_github_release(
            root,
            tag=plan.tag,
            release_json_path=out_path,
            payload=payload,
            evidence_ref=evidence_ref,
            repo_slug=repo_slug,
            gh_runner=gh_runner,
        )
        if gh_code != 0:
            return gh_code, gh_msg
        return 0, f"REL-02: {plan.tag} on {head_sha}; {gh_msg}"
    return 0, f"REL-02: tagged {plan.tag} on {head_sha} ({plan.reason})"
