"""REL-02 DecisionKit release pipeline and monotonic tag enforcement (078b)."""

from __future__ import annotations

import subprocess
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .contract_checks import check_contract_package
from .format2_golden import check_format2_golden
from .git_utils import match_glob, run_git
from .perf11_gate import check_perf11, check_perf_charts_portable
from .policy_and_release import CI_TAGGER_EMAIL, CI_TAGGER_NAME, _is_shallow_repo
from .release_info import (
    BinaryTargetRecord,
    build_release_info,
    format_canonical_json,
    parse_package_binary_targets,
    parse_release_tag,
    read_contract_version,
    verify_binary_targets_at_ref,
    write_perf11_evidence,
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

__all__ = [
    "BinaryTargetRecord",
    "ReleaseTagRecord",
    "build_release_info",
    "check_rel02",
    "check_release_tag_invariants",
    "determine_next_release",
    "format_canonical_json",
    "is_shipped_path",
    "list_release_tags",
    "parse_package_binary_targets",
    "parse_release_tag",
    "run_release_publish",
    "verify_binary_targets_at_ref",
    "write_perf11_evidence",
]


@dataclass(frozen=True)
class ReleaseTagRecord:
    tag: str
    major: int
    minor: int
    commit: str
    contract_version: int | None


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


def _resolve_main_commit(root: Path, explicit_main: str | None) -> tuple[str | None, str | None]:
    candidates = (explicit_main,) if explicit_main else ("refs/heads/main", "refs/remotes/origin/main")
    for ref in candidates:
        if not ref:
            continue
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
) -> list[str]:
    """Validate REL-02 tag invariants: on-main, monotonic, contract-consistent, never moved/deleted."""
    errors: list[str] = []
    tags = list_release_tags(root)
    if tags and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return [unshallow_err]
        tags = list_release_tags(root)
    local_by_tag = {rec.tag: rec.commit for rec in tags}

    main_sha: str | None = None
    if tags:
        main_sha, main_err = _resolve_main_commit(root, main_ref)
        if main_err is not None:
            errors.append(main_err)

    for rec in tags:
        if main_sha is not None and not _is_ancestor(root, rec.commit, main_sha):
            errors.append(
                f"REL-02: release tag '{rec.tag}' points to commit {rec.commit[:12]} outside main"
            )
        if rec.contract_version is None:
            errors.append(f"REL-02: release tag '{rec.tag}' missing valid contract/VERSION")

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

    baseline: dict[str, str] = {}
    if check_remote_tags:
        remote_tags, rem_err = list_remote_release_tags(root)
        if rem_err is not None:
            errors.append(rem_err)
        baseline.update(remote_tags)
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
    return errors


def _changed_files_in_range(root: Path, prev_commit: str | None, head_sha: str) -> list[str]:
    if prev_commit is None:
        proc = run_git(root, ["ls-tree", "-r", "--name-only", "-z", head_sha])
    else:
        proc = run_git(root, ["diff", "--name-only", "-z", f"{prev_commit}..{head_sha}"])
    return sorted(p.decode("utf-8", errors="replace") for p in proc.stdout.split(b"\x00") if p)


def determine_next_release(
    root: Path,
    *,
    head_sha: str,
    base: str | None = None,
) -> tuple[str | None, str, str | None]:
    """Return (next_tag_or_None, reason_message, error_or_None) for head_sha."""
    head_ver, ver_err = read_contract_version(root, head_sha)
    if ver_err is not None or head_ver is None:
        return None, "", ver_err or "REL-02: missing contract/VERSION"

    tags = list_release_tags(root)
    reachable_tags = [rec for rec in tags if _is_ancestor(root, rec.commit, head_sha)]
    prev_tag = reachable_tags[-1] if reachable_tags else None

    if prev_tag is None and _is_shallow_repo(root):
        unshallow_err = _ensure_unshallowed_for_release(root)
        if unshallow_err is not None:
            return None, "", unshallow_err
        tags = list_release_tags(root)
        reachable_tags = [rec for rec in tags if _is_ancestor(root, rec.commit, head_sha)]
        prev_tag = reachable_tags[-1] if reachable_tags else None

    if prev_tag is not None and prev_tag.commit == head_sha:
        return None, f"REL-02: {head_sha[:12]} is already tagged {prev_tag.tag}; tagging nothing.", None

    if prev_tag is not None:
        changed = _changed_files_in_range(root, prev_tag.commit, head_sha)
    elif base and run_git(root, ["rev-parse", "--verify", f"{base}^{{commit}}"], check=False).returncode == 0:
        base_sha = run_git(root, ["rev-parse", f"{base}^{{commit}}"]).stdout.decode("utf-8").strip()
        changed = _changed_files_in_range(root, base_sha, head_sha)
    else:
        changed = _changed_files_in_range(root, None, head_sha)

    shipped_changed = [path for path in changed if is_shipped_path(path)]
    if not shipped_changed:
        since = prev_tag.tag if prev_tag else (base or "initial commit")
        return None, f"REL-02: no shipped path changed since {since}; tagging nothing.", None

    if prev_tag is None:
        return f"v{head_ver}.0.0", f"initial MAJOR release v{head_ver}.0.0", None

    if prev_tag.contract_version is None:
        return None, "", f"REL-02: previous release tag '{prev_tag.tag}' lacks valid contract/VERSION"
    if head_ver < prev_tag.contract_version:
        return (
            None,
            "",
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
            None,
            "",
            f"REL-02: release tag '{next_tag}' already exists on {existing_sha[:12]}; never reuse or move tags",
        )
    return next_tag, reason, None


def check_rel02(
    root: Path,
    *,
    head: str = "HEAD",
    main_ref: str | None = None,
    require_main: bool = False,
    require_perf11: bool = False,
    verify_remote_assets: bool = False,
    check_remote_tags: bool = False,
    known_tags: dict[str, str] | None = None,
    asset_checker: Callable[[str], tuple[bool, str]] | None = None,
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
    )
    if require_main:
        main_sha, main_err = _resolve_main_commit(root, main_ref)
        if main_err is not None:
            errors.append(main_err)
        elif main_sha is not None and not _is_ancestor(root, head_sha, main_sha):
            errors.append(
                f"REL-02: commit {head_sha[:12]} is outside main; never release from a branch"
            )

    _, bin_errs = verify_binary_targets_at_ref(
        root,
        head_sha,
        verify_remote_assets=verify_remote_assets,
        asset_checker=asset_checker,
    )
    errors.extend(bin_errs)

    if require_perf11:
        errors.extend(check_contract_package(root))
        errors.extend(check_format2_golden(root))
        errors.extend(
            check_perf11(
                root,
                head=head_sha,
                branch="main",
                committed_only=True,
                require_floor_devices=True,
            )
        )
        errors.extend(check_perf_charts_portable(root))
    return errors


def _publish_github_release(
    root: Path,
    *,
    tag: str,
    release_json_path: Path,
    payload: dict[str, Any],
    repo_slug: str,
) -> tuple[int, str]:
    existing = subprocess.run(
        ["gh", "release", "view", tag, "--repo", repo_slug],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    if existing.returncode == 0:
        return 0, f"REL-02: GitHub Release {tag} already exists on {repo_slug}."
    notes = (
        f"DecisionKit `{tag}`\n\n"
        f"- Source commit: `{payload['source_commit']}`\n"
        f"- Contract version: `{payload['contract_version']}`\n"
        f"- Chart index: `{payload['chart_index']['path']}` "
        f"(`{payload['chart_index']['chart_count']}` charts)\n"
    )
    if "evidence_ref" in payload:
        notes += f"- CI evidence: {payload['evidence_ref']}\n"
    proc = subprocess.run(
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
        ],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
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
    out_path: Path | None = None,
    repo_slug: str = DEFAULT_GITHUB_REPO,
    known_tags: dict[str, str] | None = None,
    asset_checker: Callable[[str], tuple[bool, str]] | None = None,
) -> tuple[int, str]:
    """Execute the REL-02 release step on main: validate, tag vMAJOR.MINOR.0, emit release.json."""
    if push:
        fetch_tags = run_git(root, ["fetch", "--tags", "origin"], check=False)
        if fetch_tags.returncode != 0:
            detail = fetch_tags.stderr.decode("utf-8", errors="replace").strip()
            return 1, f"REL-02: failed to fetch remote tags from origin: {detail}"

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
        main_sha, main_err = _resolve_main_commit(root, main_ref)
        if main_err is not None:
            tag_errors.append(main_err)
        elif main_sha is not None and not _is_ancestor(root, head_sha, main_sha):
            tag_errors.append(
                f"REL-02: commit {head_sha[:12]} is outside main; never release from a branch"
            )
    if tag_errors:
        return 1, "\n".join(tag_errors)

    next_tag, reason, plan_err = determine_next_release(root, head_sha=head_sha, base=base)
    if plan_err is not None:
        return 1, plan_err
    if next_tag is None:
        return 0, reason

    _, bin_errs = verify_binary_targets_at_ref(
        root,
        head_sha,
        verify_remote_assets=verify_remote_assets,
        asset_checker=asset_checker,
    )
    gate_errors = [
        *bin_errs,
        *check_contract_package(root),
        *check_format2_golden(root),
        *check_perf11(
            root,
            head=head_sha,
            branch="main",
            committed_only=True,
            require_floor_devices=True,
        ),
        *check_perf_charts_portable(root),
    ]
    if gate_errors:
        return 1, "\n".join(gate_errors)

    if dry_run:
        return 0, f"REL-02: dry-run would tag {next_tag} on {head_sha} ({reason})"

    run_git(
        root,
        [
            *_git_identity_args(root),
            "tag",
            "-a",
            next_tag,
            "-m",
            f"DecisionKit {next_tag} ({reason})",
            head_sha,
        ],
    )
    payload, info_errs = build_release_info(
        root,
        next_tag,
        evidence_ref=evidence_ref,
        perf11_artifact=perf11_artifact,
    )
    if info_errs or payload is None:
        run_git(root, ["tag", "-d", next_tag], check=False)
        return 1, "\n".join(info_errs or ["REL-02: failed to assemble release.json"])

    canonical = format_canonical_json(payload)
    written_path: Path | None = None
    if out_path is not None:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(canonical + "\n", encoding="utf-8")
        written_path = out_path

    if push:
        run_git(root, ["push", "origin", f"refs/tags/{next_tag}"])
    if publish_github_release:
        if written_path is None:
            return 1, "REL-02: --publish-github-release requires --out <path/to/release.json>"
        gh_code, gh_msg = _publish_github_release(
            root,
            tag=next_tag,
            release_json_path=written_path,
            payload=payload,
            repo_slug=repo_slug,
        )
        if gh_code != 0:
            return gh_code, gh_msg
        return 0, f"REL-02: tagged {next_tag} on {head_sha}; {gh_msg}"
    return 0, f"REL-02: tagged {next_tag} on {head_sha} ({reason})"
