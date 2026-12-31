"""REL-02 DecisionKit release pipeline, reconciliation, and monotonic tag enforcement (078b)."""

from __future__ import annotations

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
from .policy_and_release import _is_shallow_repo
from .release_info import (
    NONCANONICAL_RELEASE_TAG_RE,
    build_release_info,
    check_decisions_check_evidence_at_ref,
    format_canonical_json,
    parse_release_tag,
    read_contract_version,
    validate_perf11_artifact,
    verify_binary_targets_at_ref,
)
from .release_remote import (
    REMOTE_TAG_LEDGER_REF,
    RemoteReleaseSnapshot,
    checkout_clean_commit_tree,
    fetch_candidate_ci_artifact,
    fetch_remote_release_snapshot,
    git_identity_args,
    has_origin_remote,
    is_github_release_complete,
    load_git_ref_tag_ledger,
    load_git_ref_tag_ledger_metadata,
    prepare_local_ledger_entry,
    publish_github_release,
    push_tag_and_ledger_atomic,
    repo_root_commit,
    rollback_local_ledger,
    verify_origin_matches_repo_slug,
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
    actual_root = repo_root_commit(root)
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


def _scan_local_release_tags(root: Path) -> tuple[list[ReleaseTagRecord], list[str]]:
    """Return canonical vMAJOR.MINOR.0 tags and any noncanonical leading-zero v* tags."""
    proc = run_git(
        root,
        ["for-each-ref", "--format=%(objectname) %(*objectname) %(refname:short)", "refs/tags"],
        check=False,
    )
    if proc.returncode != 0:
        return [], []
    records: list[ReleaseTagRecord] = []
    noncanonical: list[str] = []
    for raw_line in proc.stdout.decode("utf-8", errors="replace").splitlines():
        parts = raw_line.split()
        if len(parts) < 2:
            continue
        tag_name = parts[-1]
        if NONCANONICAL_RELEASE_TAG_RE.match(tag_name):
            noncanonical.append(tag_name)
            continue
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
    return records, sorted(noncanonical)


def list_release_tags(root: Path) -> list[ReleaseTagRecord]:
    """Return all canonical vMAJOR.MINOR.0 tags sorted ascending by (major, minor)."""
    records, _ = _scan_local_release_tags(root)
    return records


def _resolve_main_commit(
    root: Path,
    explicit_main: str | None,
    *,
    require_origin: bool = False,
) -> tuple[str | None, str | None]:
    if explicit_main:
        candidates: tuple[str, ...] = (explicit_main,)
    elif require_origin:
        candidates = ("refs/remotes/origin/main",)
    else:
        candidates = ("refs/remotes/origin/main", "refs/heads/main")
    for ref in candidates:
        proc = run_git(root, ["rev-parse", "--verify", f"{ref}^{{commit}}"], check=False)
        if proc.returncode == 0:
            return proc.stdout.decode("utf-8", errors="replace").strip(), None
    if require_origin:
        return None, "REL-02: cannot resolve canonical refs/remotes/origin/main"
    return None, "REL-02: cannot resolve main branch reference"


def _is_ancestor(root: Path, ancestor: str, descendant: str) -> bool:
    return (
        run_git(root, ["merge-base", "--is-ancestor", ancestor, descendant], check=False).returncode
        == 0
    )


def _ensure_unshallowed_for_release(root: Path) -> str | None:
    if not _is_shallow_repo(root):
        return None
    if not has_origin_remote(root):
        return "REL-02: shallow repository without origin cannot verify release history"
    unshallow = run_git(root, ["fetch", "--unshallow", "--tags", "origin"], check=False)
    if unshallow.returncode != 0:
        detail = unshallow.stderr.decode("utf-8", errors="replace").strip()
        return f"REL-02: failed to unshallow repository history: {detail}"
    return None


def _audit_tag_transitions(
    root: Path,
    tags: list[ReleaseTagRecord],
    legacy_pre_078b: set[str],
) -> list[str]:
    errors: list[str] = []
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
    return errors


def check_release_tag_invariants(
    root: Path,
    *,
    main_ref: str | None = None,
    known_tags: dict[str, str] | None = None,
    check_remote_tags: bool = False,
    verify_post_078b_tag_perf11: bool = False,
    snapshot: RemoteReleaseSnapshot | None = None,
) -> list[str]:
    """Validate REL-02 tag invariants from a consistent local+remote snapshot."""
    errors: list[str] = []
    ledger_known, legacy_pre_078b, ledger_errs = load_release_tags_ledger(root)
    errors.extend(ledger_errs)

    snap = snapshot
    if check_remote_tags and snap is None:
        snap, snap_errs = fetch_remote_release_snapshot(root)
        errors.extend(snap_errs)
        if snap_errs:
            return errors
    elif snap is None:
        ref_ledger, ref_errs = load_git_ref_tag_ledger(root)
        errors.extend(ref_errs)
        snap = RemoteReleaseSnapshot(False, None, {}, (), ref_ledger)

    for bad_tag in snap.noncanonical_tags:
        errors.append(f"REL-02: noncanonical release tag '{bad_tag}' on origin (leading zero forbidden)")

    tags, local_noncanonical = _scan_local_release_tags(root)
    for bad_tag in local_noncanonical:
        errors.append(f"REL-02: noncanonical release tag '{bad_tag}' (leading zero forbidden)")

    if tags and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return [unshallow_err]
        tags, _ = _scan_local_release_tags(root)
    local_by_tag = {rec.tag: rec.commit for rec in tags}

    main_sha: str | None = None
    if tags:
        if snap.has_origin and snap.main_sha is not None and main_ref is None:
            main_sha = snap.main_sha
        else:
            main_sha, main_err = _resolve_main_commit(
                root, main_ref, require_origin=(check_remote_tags and snap.has_origin)
            )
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

    errors.extend(_audit_tag_transitions(root, tags, legacy_pre_078b))

    baseline: dict[str, str] = dict(ledger_known)
    baseline.update(snap.ledger_known)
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
        if check_remote_tags and snap.has_origin:
            rem_sha = snap.remote_tags.get(tag_name)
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

    if check_remote_tags and snap.has_origin:
        for r_tag, r_sha in sorted(snap.remote_tags.items()):
            l_sha = local_by_tag.get(r_tag)
            if l_sha is None:
                errors.append(
                    f"REL-02: remote release tag '{r_tag}' ({r_sha[:12]}) missing from fetched snapshot"
                )
            elif l_sha != r_sha:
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
    existing_on_head = next((rec for rec in tags if rec.commit == head_sha), None)
    if existing_on_head is not None:
        return (
            ReleasePlan(
                existing_on_head.tag,
                f"REL-02: {head_sha[:12]} is already tagged {existing_on_head.tag}; tagging nothing.",
                already_tagged=True,
            ),
            None,
        )

    reachable_tags = [rec for rec in tags if _is_ancestor(root, rec.commit, head_sha)]
    prev_tag = reachable_tags[-1] if reachable_tags else None
    if prev_tag is None and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return ReleasePlan(None, ""), unshallow_err
        tags = list_release_tags(root)
        existing_on_head = next((rec for rec in tags if rec.commit == head_sha), None)
        if existing_on_head is not None:
            return (
                ReleasePlan(
                    existing_on_head.tag,
                    f"REL-02: {head_sha[:12]} is already tagged {existing_on_head.tag}; tagging nothing.",
                    already_tagged=True,
                ),
                None,
            )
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
                        ReleasePlan(None, "REL-02: no shipped path changed in push; tagging nothing."),
                        None,
                    )
            else:
                return (
                    ReleasePlan(None, "REL-02: no shipped path changed in push; tagging nothing."),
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
        with checkout_clean_commit_tree(root, head_sha) as tree_root:
            errors.extend(check_contract_package(tree_root))
            errors.extend(check_format2_golden(tree_root))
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
            errors.extend(check_perf_charts_portable(tree_root))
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


def _publish_single_commit(
    root: Path,
    *,
    commit_sha: str,
    plan: ReleasePlan,
    push: bool,
    publish_gh: bool,
    dry_run: bool,
    verify_remote_assets: bool,
    evidence_ref: str | None,
    perf11_artifact: Path | None,
    require_perf11_artifact: bool,
    out_path: Path | None,
    repo_slug: str,
    remote_tags: dict[str, str],
    has_origin: bool,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None,
    gh_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None,
) -> tuple[int, str]:
    assert plan.tag is not None
    gate_errors = _check_release_qualification(
        root,
        commit_sha,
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
        return 0, f"REL-02: dry-run would {verb} {plan.tag} on {commit_sha} ({plan.reason})"

    created_tag = False
    if not plan.already_tagged:
        run_git(
            root,
            [
                *git_identity_args(root),
                "tag",
                "-a",
                plan.tag,
                "-m",
                f"DecisionKit {plan.tag} ({plan.reason})",
                commit_sha,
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

    prev_ledger_tip, ledger_err = prepare_local_ledger_entry(
        root, tag=plan.tag, commit_sha=commit_sha, evidence_ref=evidence_ref
    )
    if ledger_err is not None:
        if created_tag:
            run_git(root, ["tag", "-d", plan.tag], check=False)
        if out_path is not None and out_path.is_file():
            out_path.unlink(missing_ok=True)
        return 1, ledger_err

    if push:
        push_err = push_tag_and_ledger_atomic(root, tag=plan.tag)
        if push_err is not None:
            rollback_local_ledger(root, prev_ledger_tip)
            if created_tag:
                run_git(root, ["tag", "-d", plan.tag], check=False)
            if out_path is not None and out_path.is_file():
                out_path.unlink(missing_ok=True)
            return 1, push_err
        remote_tags[plan.tag] = commit_sha

    if publish_gh:
        if out_path is None:
            return 1, "REL-02: --publish-github-release requires --out <path/to/release.json>"
        if has_origin and remote_tags.get(plan.tag) != commit_sha:
            rem_sha = remote_tags.get(plan.tag) or "missing"
            out_path.unlink(missing_ok=True)
            return (
                1,
                f"REL-02: remote tag '{plan.tag}' on origin ({rem_sha[:12]}) != target commit "
                f"{commit_sha[:12]}; refusing GitHub Release publication",
            )
        gh_code, gh_msg = publish_github_release(
            root,
            tag=plan.tag,
            release_json_path=out_path,
            payload=payload,
            evidence_ref=evidence_ref,
            repo_slug=repo_slug,
            gh_runner=gh_runner,
        )
        if gh_code != 0:
            out_path.unlink(missing_ok=True)
            return gh_code, gh_msg
        return 0, f"REL-02: {plan.tag} on {commit_sha}; {gh_msg}"
    return 0, f"REL-02: tagged {plan.tag} on {commit_sha} ({plan.reason})"


def _reconcile_earlier_main_commits(
    root: Path,
    *,
    target_head_sha: str,
    push_base_sha: str | None,
    main_sha: str,
    push: bool,
    publish_gh: bool,
    dry_run: bool,
    verify_remote_assets: bool,
    require_perf11_artifact: bool,
    out_dir: Path,
    repo_slug: str,
    remote_tags: dict[str, str],
    has_origin: bool,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None,
    gh_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None,
    ci_verifier: Callable[[str], tuple[str, str | None, Path | None, str]] | None,
) -> tuple[list[str], str | None]:
    """Reconcile incomplete post-078b releases and publish eligible green main commits in order."""
    published_notes: list[str] = []
    verifier = ci_verifier or (
        lambda sha: fetch_candidate_ci_artifact(
            root, commit_sha=sha, repo_slug=repo_slug, out_dir=out_dir, gh_runner=gh_runner
        )
    )

    # 1. Resume any post-078b tag whose atomic Git push succeeded but GitHub Release did not complete.
    if publish_gh:
        ref_meta, _ = load_git_ref_tag_ledger_metadata(root)
        for tag_name, meta in sorted(
            ref_meta.items(), key=lambda kv: parse_release_tag(kv[0]) or (0, 0)
        ):
            tag_sha = meta["commit"]
            if tag_sha == target_head_sha:
                continue
            complete, check_err = is_github_release_complete(
                root, tag=tag_name, repo_slug=repo_slug, gh_runner=gh_runner
            )
            if check_err is not None:
                return published_notes, check_err
            if complete:
                continue
            orig_evidence_ref: str | None = meta.get("evidence_ref")
            orig_artifact: Path | None = None
            if require_perf11_artifact:
                ci_status, run_url, art_path, detail = verifier(tag_sha)
                if ci_status != "passed":
                    return (
                        published_notes,
                        f"REL-02: cannot resume GitHub Release {tag_name} ({tag_sha[:12]}) without "
                        f"its original green ci-gate + artifact (status={ci_status}: {detail})",
                    )
                orig_artifact = art_path
                orig_evidence_ref = orig_evidence_ref or run_url
            rel_json = out_dir / "reconciled" / tag_name / "release.json"
            resume_plan = ReleasePlan(
                tag_name, f"reconcile incomplete GitHub Release {tag_name}", already_tagged=True
            )
            code, msg = _publish_single_commit(
                root,
                commit_sha=tag_sha,
                plan=resume_plan,
                push=False,
                publish_gh=True,
                dry_run=dry_run,
                verify_remote_assets=verify_remote_assets,
                evidence_ref=orig_evidence_ref,
                perf11_artifact=orig_artifact,
                require_perf11_artifact=require_perf11_artifact,
                out_path=rel_json,
                repo_slug=repo_slug,
                remote_tags=remote_tags,
                has_origin=has_origin,
                asset_checker=asset_checker,
                gh_runner=gh_runner,
            )
            if code != 0:
                return published_notes, msg
            published_notes.append(msg)

    # 2. Walk every commit after the latest release tag up to target_head_sha in ancestry order.
    tags = list_release_tags(root)
    range_spec = f"{tags[-1].commit}..{main_sha}" if tags else main_sha
    rev_proc = run_git(
        root, ["rev-list", "--first-parent", "--reverse", range_spec], check=False
    )
    if rev_proc.returncode != 0:
        return published_notes, "REL-02: failed to enumerate main commits for reconciliation"
    commits = [
        ln.strip()
        for ln in rev_proc.stdout.decode("utf-8", errors="replace").splitlines()
        if ln.strip()
    ]
    for commit_sha in commits:
        if commit_sha == target_head_sha:
            break
        # Intermediate commits strictly inside the current multi-commit push have no independent CI run.
        if (
            push_base_sha is not None
            and commit_sha != push_base_sha
            and _is_ancestor(root, push_base_sha, commit_sha)
        ):
            continue
        parent_proc = run_git(root, ["rev-parse", "--verify", f"{commit_sha}^"], check=False)
        parent_sha = (
            parent_proc.stdout.decode("utf-8", errors="replace").strip()
            if parent_proc.returncode == 0
            else None
        )
        plan, plan_err = determine_next_release(root, head_sha=commit_sha, base=parent_sha)
        if plan_err is not None or plan.tag is None or plan.already_tagged:
            continue

        # Check definitive tree qualification FIRST so unmeasured intermediate commits skip immediately.
        tree_errs = _check_release_qualification(
            root,
            commit_sha,
            require_perf11=True,
            verify_remote_assets=False,
        )
        if tree_errs:
            continue

        # Verify candidate's own green ci-gate run + PERF-11 artifact when live CI evidence is required.
        cand_artifact: Path | None = None
        cand_evidence_ref: str | None = None
        if require_perf11_artifact:
            ci_status, run_url, art_path, detail = verifier(commit_sha)
            if ci_status in ("failed", "no_run"):
                continue
            if ci_status != "passed":
                return (
                    published_notes,
                    f"REL-02: cannot advance release sequence past {commit_sha[:12]} "
                    f"(CI status={ci_status}: {detail}); retry once complete",
                )
            cand_artifact = art_path
            cand_evidence_ref = run_url

        if verify_remote_assets:
            _, remote_errs = verify_binary_targets_at_ref(
                root, commit_sha, verify_remote_assets=True, asset_checker=asset_checker
            )
            if remote_errs:
                return (
                    published_notes,
                    f"REL-02: retryable remote asset check failed for {commit_sha[:12]}; "
                    f"stopping before advancing tag sequence: {'; '.join(remote_errs)}",
                )

        rel_json = out_dir / "reconciled" / plan.tag / "release.json"
        code, msg = _publish_single_commit(
            root,
            commit_sha=commit_sha,
            plan=plan,
            push=push,
            publish_gh=publish_gh,
            dry_run=dry_run,
            verify_remote_assets=False,
            evidence_ref=cand_evidence_ref,
            perf11_artifact=cand_artifact,
            require_perf11_artifact=require_perf11_artifact,
            out_path=rel_json,
            repo_slug=repo_slug,
            remote_tags=remote_tags,
            has_origin=has_origin,
            asset_checker=asset_checker,
            gh_runner=gh_runner,
        )
        if code != 0:
            return published_notes, msg
        published_notes.append(msg)
    return published_notes, None


def run_release_publish(
    root: Path,
    *,
    head: str = "HEAD",
    base: str | None = None,
    main_ref: str | None = None,
    require_main: bool = True,
    push: bool = False,
    publish_github_release: bool = False,
    reconcile_main: bool = False,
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
    ci_verifier: Callable[[str], tuple[str, str | None, Path | None, str]] | None = None,
) -> tuple[int, str]:
    """Execute the REL-02 release step on main: validate, reconcile, tag vMAJOR.MINOR.0, publish."""
    publishing = push or publish_github_release
    if not require_main and publishing:
        return (
            1,
            "REL-02: --allow-non-main is forbidden with --push or --publish-github-release; "
            "releases must target canonical main",
        )
    if publishing and main_ref not in (None, "refs/remotes/origin/main"):
        return (
            1,
            f"REL-02: --main-ref '{main_ref}' override is forbidden with --push or "
            "--publish-github-release; releases must target canonical origin/main",
        )

    origin_present = has_origin_remote(root)
    if publishing:
        if not origin_present:
            return (
                1,
                "REL-02: canonical 'origin' remote is required for --push or --publish-github-release",
            )
        origin_err = verify_origin_matches_repo_slug(root, repo_slug=repo_slug)
        if origin_err is not None:
            return 1, origin_err
    snapshot: RemoteReleaseSnapshot | None = None
    if publishing:
        snapshot, snap_errs = fetch_remote_release_snapshot(root)
        if snap_errs:
            return 1, "\n".join(snap_errs)
        if snapshot.main_sha is None:
            return (
                1,
                "REL-02: origin does not advertise refs/heads/main; refusing to publish from cached ref",
            )

    rev = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return 1, f"REL-02: cannot resolve ref '{head}'"
    head_sha = rev.stdout.decode("utf-8", errors="replace").strip()

    tag_errors = check_release_tag_invariants(
        root,
        main_ref=main_ref,
        known_tags=known_tags,
        check_remote_tags=publishing,
        snapshot=snapshot,
    )
    main_sha: str | None = None
    if require_main:
        if publishing and snapshot is not None and snapshot.main_sha is not None:
            main_sha = snapshot.main_sha
        else:
            main_sha, main_err = _resolve_main_commit(root, main_ref, require_origin=publishing)
            if main_err is not None:
                tag_errors.append(main_err)
        if main_sha is not None and not _is_ancestor(root, head_sha, main_sha):
            tag_errors.append(
                f"REL-02: commit {head_sha[:12]} is outside main; never release from a branch"
            )
    if tag_errors:
        return 1, "\n".join(tag_errors)

    remote_tags = dict(snapshot.remote_tags) if snapshot is not None else {}
    reconciled_notes: list[str] = []
    if reconcile_main and main_sha is not None:
        reconcile_dir = out_path.parent if out_path is not None else (root / "build/release")
        reconciled_notes, rec_err = _reconcile_earlier_main_commits(
            root,
            target_head_sha=head_sha,
            push_base_sha=_resolve_valid_base_sha(root, base),
            main_sha=main_sha,
            push=push,
            publish_gh=publish_github_release,
            dry_run=dry_run,
            verify_remote_assets=verify_remote_assets,
            require_perf11_artifact=require_perf11_artifact,
            out_dir=reconcile_dir,
            repo_slug=repo_slug,
            remote_tags=remote_tags,
            has_origin=origin_present,
            asset_checker=asset_checker,
            gh_runner=gh_runner,
            ci_verifier=ci_verifier,
        )
        if rec_err is not None:
            return 1, rec_err

    plan, plan_err = determine_next_release(root, head_sha=head_sha, base=base)
    if plan_err is not None:
        return 1, plan_err
    if plan.tag is None:
        return 0, "\n".join([*reconciled_notes, plan.reason])
    if plan.already_tagged and not publish_github_release:
        return 0, "\n".join([*reconciled_notes, plan.reason])

    code, msg = _publish_single_commit(
        root,
        commit_sha=head_sha,
        plan=plan,
        push=push,
        publish_gh=publish_github_release,
        dry_run=dry_run,
        verify_remote_assets=verify_remote_assets,
        evidence_ref=evidence_ref,
        perf11_artifact=perf11_artifact,
        require_perf11_artifact=require_perf11_artifact,
        out_path=out_path,
        repo_slug=repo_slug,
        remote_tags=remote_tags,
        has_origin=origin_present,
        asset_checker=asset_checker,
        gh_runner=gh_runner,
    )
    if reconciled_notes:
        return code, "\n".join([*reconciled_notes, msg])
    return code, msg
