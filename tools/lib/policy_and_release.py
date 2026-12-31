"""CI scope planning and protected-path gate (POL-01, SKL-02)."""

from __future__ import annotations

import os
import re
from pathlib import Path

from .git_utils import match_glob, run_git

REQUIRED_PROTECTED_PATTERNS = frozenset(
    {
        ".github/workflows/**",
        ".github/CODEOWNERS",
        "tools/**",
        "skills.lock.json",
        ".agents/skills/**",
        "contract/**",
    }
)
SWIFT_TRIGGER_PATTERNS = (
    "Sources/**",
    "Tests/**",
    "bench/**",
    "contract/**",
    "Package.swift",
    "Package.resolved",
    ".swift-format",
    ".swiftlint.yml",
    "Makefile",
    ".github/workflows/**",
)
ROOT_CONFIG_PATTERNS = (
    "Makefile",
    ".swift-format",
    ".swiftlint.yml",
    "Package.swift",
    "Package.resolved",
    ".gitattributes",
    "licenses.yaml",
    "skills.lock.json",
    ".agents/**",
    ".githooks/**",
    ".github/workflows/**",
    ".github/actionlint.yaml",
    "tools/**",
)
ACTIONLINT_TRIGGER_PATTERNS = (".github/workflows/**", ".github/actionlint.yaml")

CI_TAGGER_NAME = "unpolar-ci"
CI_TAGGER_EMAIL = "ci@unpolar.invalid"


def _write_github_outputs(path_str: str | None, values: dict[str, str]) -> None:
    if not path_str:
        return
    with Path(path_str).open("a", encoding="utf-8") as fh:
        fh.writelines(f"{key}={val}\n" for key, val in values.items())


def _append_step_summary(lines: list[str]) -> None:
    summary = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if not summary:
        return
    with Path(summary).open("a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def _matches_any(path: str, patterns: tuple[str, ...]) -> bool:
    return any(match_glob(path, pattern) for pattern in patterns)


def run_plan(
    root: Path,
    event_name: str,
    base_sha: str,
    head: str = "HEAD",
    github_output: str | None = None,
) -> tuple[int, str]:
    """Compute fail-fast and diff-scoped CI outputs for GitHub Actions."""
    normalized_base = base_sha.strip()
    changed: list[str] = []
    if event_name != "pull_request" or not normalized_base:
        outputs = {
            "base_sha": normalized_base,
            "diff_scoped": "false",
            "run_swift": "true",
            "run_actionlint": "true",
        }
    else:
        diff_proc = run_git(
            root, ["diff", "--name-only", "-z", f"{normalized_base}...{head}"], check=False
        )
        if diff_proc.returncode != 0:
            outputs = {
                "base_sha": normalized_base,
                "diff_scoped": "false",
                "run_swift": "true",
                "run_actionlint": "true",
            }
        else:
            changed = sorted(
                item.decode("utf-8") for item in diff_proc.stdout.split(b"\x00") if item
            )
            touches_root_config = any(_matches_any(p, ROOT_CONFIG_PATTERNS) for p in changed)
            run_swift = any(_matches_any(p, SWIFT_TRIGGER_PATTERNS) for p in changed)
            run_actionlint = any(_matches_any(p, ACTIONLINT_TRIGGER_PATTERNS) for p in changed)
            outputs = {
                "base_sha": normalized_base,
                "diff_scoped": "false" if touches_root_config else "true",
                "run_swift": "true" if run_swift else "false",
                "run_actionlint": "true" if run_actionlint else "false",
            }

    _write_github_outputs(github_output, outputs)
    _append_step_summary(
        [
            "## CI Change Scope",
            "",
            f"- Event: `{event_name or 'local'}`",
            f"- Changed files: `{len(changed)}`",
            *(f"- `{key}`: `{val}`" for key, val in outputs.items()),
            "",
        ]
    )
    rendered = "\n".join(f"{key}={val}" for key, val in outputs.items())
    return 0, rendered


def _parse_protected_patterns(text: str) -> list[str]:
    patterns: list[str] = []
    for raw in text.splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#") or stripped == "protected_paths:":
            continue
        if stripped.startswith("- "):
            patterns.append(stripped[2:].strip().strip("\"'"))
    return patterns


def load_protected_paths(root: Path) -> tuple[list[str], list[str]]:
    """Load protected path patterns from tools/protected-paths.yaml."""
    config_path = root / "tools" / "protected-paths.yaml"
    if not config_path.is_file():
        return [], ["POL-01: tools/protected-paths.yaml is missing"]

    patterns = _parse_protected_patterns(config_path.read_text(encoding="utf-8"))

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


def _verify_workflow_protected_environment(root: Path) -> str | None:
    """Verify .github/workflows/ci.yml keeps policy-approval on Environment protected-paths."""
    wf_path = root / ".github" / "workflows" / "ci.yml"
    if not wf_path.is_file():
        return "POL-01: .github/workflows/ci.yml is missing"
    in_approval = False
    in_env_mapping = False
    has_environment = False
    for line in wf_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":"):
            in_approval = line.strip() == "policy-approval:"
            in_env_mapping = False
            continue
        if not in_approval:
            continue
        stripped = line.rstrip()
        if stripped == "    environment: protected-paths":
            has_environment = True
            break
        if stripped == "    environment:":
            in_env_mapping = True
            continue
        if in_env_mapping:
            if stripped == "      name: protected-paths":
                has_environment = True
                break
            if stripped and not line.startswith("      "):
                in_env_mapping = False
    if not has_environment:
        return "POL-01: .github/workflows/ci.yml policy-approval must target environment: protected-paths"
    return None


def run_policy_gate(
    root: Path,
    base: str,
    head: str = "HEAD",
    github_output: str | None = None,
) -> tuple[int, str]:
    """Check changed files against tools/protected-paths.yaml for GitHub Actions Environment gating."""
    patterns, errors = load_protected_paths(root)
    wf_err = _verify_workflow_protected_environment(root)
    if wf_err:
        errors.append(wf_err)
    if errors:
        return 1, "\n".join(errors)

    is_main_push = (
        os.environ.get("GITHUB_EVENT_NAME") == "push"
        and os.environ.get("GITHUB_REF") == "refs/heads/main"
    )
    if github_output and is_main_push:
        _write_github_outputs(
            github_output,
            {"needs_maintainer_approval": "false", "matched_count": "0"},
        )
        return 0, "POL-01: main branch post-merge build; protected-paths.yaml verified."

    changed, diff_err = _changed_files_between(
        root, base=base, head=head, strict_refresh=bool(github_output)
    )
    if diff_err is not None:
        return 1, diff_err

    effective_patterns = list(patterns)
    base_yaml = _read_git_file(root, base, "tools/protected-paths.yaml")
    if base_yaml is not None:
        for base_pat in _parse_protected_patterns(base_yaml):
            if base_pat not in effective_patterns:
                effective_patterns.append(base_pat)

    matched = sorted(
        path for path in changed if any(match_glob(path, pattern) for pattern in effective_patterns)
    )
    if not matched:
        _write_github_outputs(
            github_output,
            {"needs_maintainer_approval": "false", "matched_count": "0"},
        )
        return 0, "POL-01: no protected paths changed."

    if github_output:
        _write_github_outputs(
            github_output,
            {"needs_maintainer_approval": "true", "matched_count": str(len(matched))},
        )
        _append_step_summary(
            [
                "## Protected-Path Gate (POL-01 / SKL-02)",
                "",
                "Maintainer approval via GitHub Environment `protected-paths` is required:",
                "",
                *(f"- `{item}`" for item in matched),
                "",
            ]
        )
        return (
            0,
            "POL-01: protected paths changed (requires Environment 'protected-paths' approval):\n"
            + "\n".join(f"  - {item}" for item in matched),
        )
    return 2, "POL-01: protected paths changed:\n" + "\n".join(f"  - {item}" for item in matched)


def _read_git_file(root: Path, ref: str, rel_path: str) -> str | None:
    proc = run_git(root, ["show", f"{ref}:{rel_path}"], check=False)
    if proc.returncode != 0:
        return None
    return proc.stdout.decode("utf-8", errors="replace").strip()


def _is_shallow_repo(root: Path) -> bool:
    return (
        run_git(root, ["rev-parse", "--is-shallow-repository"], check=False)
        .stdout.decode("utf-8", "replace")
        .strip()
        == "true"
    )
