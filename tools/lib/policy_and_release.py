"""Protected-path policy gate (POL-01, SKL-02) and contract/VERSION tagging (MODEL-08)."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

from .git_utils import match_glob, run_git

REQUIRED_PROTECTED_PATTERNS = frozenset({"skills.lock.json", ".agents/skills/**"})
MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
CI_TAGGER_NAME = "unpolar-ci"
CI_TAGGER_EMAIL = "ci@unpolar.invalid"


def load_protected_paths(root: Path) -> tuple[list[str], list[str]]:
    """Load protected path patterns from tools/protected-paths.yaml."""
    config_path = root / "tools" / "protected-paths.yaml"
    if not config_path.is_file():
        return [], ["POL-01: tools/protected-paths.yaml is missing"]

    patterns: list[str] = []
    for raw in config_path.read_text(encoding="utf-8").splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#") or stripped == "protected_paths:":
            continue
        if stripped.startswith("- "):
            patterns.append(stripped[2:].strip().strip("\"'"))

    errors: list[str] = []
    for req in sorted(REQUIRED_PROTECTED_PATTERNS):
        if req not in patterns:
            errors.append(
                f"POL-01/SKL-02: tools/protected-paths.yaml missing required pattern '{req}'"
            )
    return patterns, errors


def _ensure_remote_base(root: Path, base: str, strict_refresh: bool) -> tuple[bool, str | None]:
    """Ensure base exists and refresh origin/<branch> when an origin remote is configured."""
    has_local = run_git(root, ["rev-parse", "--verify", base], check=False).returncode == 0
    if not base.startswith("origin/"):
        return (True, None) if has_local else (False, f"POL-01: base ref '{base}' does not exist locally")

    has_origin = run_git(root, ["remote", "get-url", "origin"], check=False).returncode == 0
    if not has_origin:
        return (True, None) if has_local else (False, f"POL-01: remote 'origin' missing for base '{base}'")

    branch = base.split("/", 1)[1]
    remote_check = run_git(root, ["ls-remote", "--heads", "origin", branch], check=False)
    if remote_check.returncode != 0:
        if has_local and not strict_refresh:
            return True, None
        detail = remote_check.stderr.decode("utf-8", "replace").strip()
        return False, f"POL-01: failed to query origin for '{branch}': {detail}"
    if not remote_check.stdout.strip():
        return False, None

    fetch = run_git(
        root,
        ["fetch", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}"],
        check=False,
    )
    if fetch.returncode != 0:
        if has_local and not strict_refresh:
            return True, None
        detail = fetch.stderr.decode("utf-8", "replace").strip()
        return False, f"POL-01: failed to fetch {base}: {detail}"
    return True, None


def _changed_files_between(
    root: Path, base: str, head: str, strict_refresh: bool = False
) -> tuple[list[str], str | None]:
    base_ready, err = _ensure_remote_base(root, base, strict_refresh=strict_refresh)
    if err is not None:
        return [], err
    if not base_ready:
        proc = run_git(root, ["ls-tree", "-r", "--name-only", "-z", head])
        return [item.decode("utf-8") for item in proc.stdout.split(b"\x00") if item], None

    merge_base = run_git(root, ["merge-base", base, head], check=False)
    if merge_base.returncode != 0:
        if _is_shallow_repo(root):
            run_git(root, ["fetch", "--unshallow", "origin"], check=False)
            merge_base = run_git(root, ["merge-base", base, head], check=False)
        if merge_base.returncode != 0:
            return [], f"POL-01: no merge-base between '{base}' and '{head}'"

    proc = run_git(root, ["diff", "--name-only", "-z", f"{base}...{head}"])
    return [item.decode("utf-8") for item in proc.stdout.split(b"\x00") if item], None


def render_block_step_yaml(matched_files: list[str]) -> str:
    """Render a Buildkite block step YAML for protected-path maintainer approval."""
    file_summary = ", ".join(matched_files[:10])
    if len(matched_files) > 10:
        file_summary += f" (+{len(matched_files) - 10} more)"
    lines = [
        "steps:",
        '  - block: ":shield: Maintainer approval required (POL-01 / SKL-02)"',
        "    key: policy-gate-approval",
        "    blocked_state: running",
        f'    prompt: "Protected paths changed: {file_summary}"',
    ]
    teams_env = os.environ.get("POLICY_GATE_ALLOWED_TEAMS", "").strip()
    if teams_env:
        teams = [team.strip() for team in teams_env.split(",") if team.strip()]
        if teams:
            lines.append("    allowed_teams:")
            for team in teams:
                lines.append(f"      - {team}")
    return "\n".join(lines) + "\n"


def run_policy_gate(
    root: Path,
    base: str,
    head: str = "HEAD",
    upload_block: bool = False,
    print_block: bool = False,
) -> tuple[int, str]:
    """Check changed files against tools/protected-paths.yaml and optionally upload a block step."""
    patterns, errors = load_protected_paths(root)
    if errors:
        return 1, "\n".join(errors)

    if upload_block and os.environ.get("BUILDKITE_BRANCH") == "main":
        return 0, "POL-01: main branch post-merge build; protected-paths.yaml verified."

    changed, diff_err = _changed_files_between(
        root, base=base, head=head, strict_refresh=upload_block
    )
    if diff_err is not None:
        return 1, diff_err

    matched = sorted(
        path for path in changed if any(match_glob(path, pattern) for pattern in patterns)
    )
    if not matched:
        return 0, "POL-01: no protected paths changed."

    yaml_text = render_block_step_yaml(matched)
    if upload_block:
        proc = subprocess.run(
            ["buildkite-agent", "pipeline", "upload"],
            input=yaml_text,
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            return proc.returncode, f"POL-01: failed to upload block step: {proc.stderr.strip()}"
        return 0, f"POL-01: uploaded maintainer block step for {len(matched)} protected file(s)."
    if print_block:
        return 0, yaml_text
    return 2, "POL-01: protected paths changed:\n" + "\n".join(f"  - {item}" for item in matched)


def _read_git_file(root: Path, ref: str, rel_path: str) -> str | None:
    proc = run_git(root, ["show", f"{ref}:{rel_path}"], check=False)
    if proc.returncode != 0:
        return None
    return proc.stdout.decode("utf-8", errors="replace").strip()


def _parse_major_version(raw: str, label: str) -> int:
    if not MAJOR_VERSION_RE.match(raw):
        raise ValueError(
            f"MODEL-08: invalid contract/VERSION '{raw}' at {label} (expected positive integer)"
        )
    return int(raw)


def _is_shallow_repo(root: Path) -> bool:
    return (
        run_git(root, ["rev-parse", "--is-shallow-repository"], check=False)
        .stdout.decode("utf-8", "replace")
        .strip()
        == "true"
    )


def _resolve_base_commit(root: Path, base: str, head_sha: str) -> tuple[str | None, str | None]:
    """Resolve base commit, deepening shallow clones and rejecting unresolvable shallow history."""
    if run_git(root, ["rev-parse", "--verify", base], check=False).returncode == 0:
        return base, None

    if _is_shallow_repo(root):
        run_git(root, ["fetch", "--deepen=2", "--tags", "origin"], check=False)
        if run_git(root, ["rev-parse", "--verify", base], check=False).returncode == 0:
            return base, None

    parents = (
        run_git(root, ["rev-list", "--parents", "-n", "1", head_sha])
        .stdout.decode("utf-8", "replace")
        .strip()
        .split()
    )
    if len(parents) == 1 and not _is_shallow_repo(root):
        return None, None
    return None, f"MODEL-08: cannot resolve base '{base}' (shallow or missing parent history)"


def _highest_major_tag(root: Path) -> int:
    tags_raw = run_git(root, ["tag", "-l", "v*.0.0"], check=False).stdout.decode("utf-8", "replace")
    highest = 0
    for tag in tags_raw.splitlines():
        match = re.match(r"^v([1-9][0-9]*)\.0\.0$", tag.strip())
        if match:
            highest = max(highest, int(match.group(1)))
    return highest


def _git_identity_args(root: Path) -> list[str]:
    args: list[str] = []
    if run_git(root, ["config", "user.name"], check=False).returncode != 0:
        args.extend(["-c", f"user.name={CI_TAGGER_NAME}"])
    if run_git(root, ["config", "user.email"], check=False).returncode != 0:
        args.extend(["-c", f"user.email={CI_TAGGER_EMAIL}"])
    return args


def run_tag_contract_version(
    root: Path,
    base: str = "HEAD~1",
    head: str = "HEAD",
    push: bool = False,
    dry_run: bool = False,
) -> tuple[int, str]:
    """Tag vMAJOR.0.0 when a merge to main raises contract/VERSION; tag nothing otherwise."""
    head_sha = run_git(root, ["rev-parse", head]).stdout.decode("utf-8").strip()
    head_raw = _read_git_file(root, head_sha, "contract/VERSION")
    if head_raw is None:
        return 0, "MODEL-08: no contract/VERSION present; tagging nothing."

    try:
        head_ver = _parse_major_version(head_raw, head_sha)
    except ValueError as exc:
        return 1, str(exc)

    if push:
        tag_fetch = run_git(root, ["fetch", "--tags", "origin"], check=False)
        if tag_fetch.returncode != 0:
            detail = tag_fetch.stderr.decode("utf-8", "replace").strip()
            return 1, f"MODEL-08: failed to fetch remote tags from origin: {detail}"

    resolved_base, base_err = _resolve_base_commit(root, base, head_sha)
    if base_err is not None:
        return 1, base_err

    base_ver: int | None = None
    base_raw = _read_git_file(root, resolved_base, "contract/VERSION") if resolved_base else None
    if base_raw is not None:
        try:
            base_ver = _parse_major_version(base_raw, resolved_base or base)
        except ValueError as exc:
            return 1, str(exc)
        if head_ver < base_ver:
            return 1, f"MODEL-08: contract/VERSION decreased ({base_ver} -> {head_ver})"

    highest_tag = _highest_major_tag(root)
    if head_ver < highest_tag:
        return 1, f"MODEL-08: contract/VERSION ({head_ver}) is below highest release tag v{highest_tag}.0.0"

    tag_name = f"v{head_ver}.0.0"
    existing = run_git(root, ["rev-parse", "--verify", f"refs/tags/{tag_name}"], check=False)
    if existing.returncode == 0:
        existing_commit = (
            run_git(root, ["rev-list", "-n", "1", tag_name]).stdout.decode("utf-8").strip()
        )
        if existing_commit == head_sha:
            return 0, f"MODEL-08: tag {tag_name} already points to {head_sha}."
        is_ancestor = (
            run_git(root, ["merge-base", "--is-ancestor", existing_commit, head_sha], check=False).returncode
            == 0
        )
        if not is_ancestor and _is_shallow_repo(root):
            unshallow = run_git(root, ["fetch", "--unshallow", "origin"], check=False)
            if unshallow.returncode != 0:
                detail = unshallow.stderr.decode("utf-8", "replace").strip()
                return 1, f"MODEL-08: failed to unshallow history to verify {tag_name}: {detail}"
            is_ancestor = (
                run_git(root, ["merge-base", "--is-ancestor", existing_commit, head_sha], check=False).returncode
                == 0
            )
        if base_ver == head_ver and is_ancestor:
            return 0, f"MODEL-08: contract/VERSION unchanged ({head_ver}, already tagged {tag_name}); tagging nothing."
        return 1, f"MODEL-08: tag {tag_name} already exists on {existing_commit}; never move tags."

    if dry_run:
        return 0, f"MODEL-08: dry-run would tag {tag_name} on {head_sha}"

    run_git(
        root,
        [
            *_git_identity_args(root),
            "tag",
            "-a",
            tag_name,
            "-m",
            f"DecisionKit contract version {head_ver}",
            head_sha,
        ],
    )
    if push:
        run_git(root, ["push", "origin", f"refs/tags/{tag_name}"])
    return 0, f"MODEL-08: tagged {tag_name} on {head_sha}"
