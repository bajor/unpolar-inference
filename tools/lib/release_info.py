"""Canonical DecisionKit release.json builder and Package.swift .binaryTarget verification (078b)."""

from __future__ import annotations

import hashlib
import json
import re
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .contract_checks import _load_yaml_text
from .git_utils import run_git
from .metrics_history_git import (
    HISTORY_DIR_REL,
    compute_code_tree_hash,
    resolve_effective_measured_commit,
    resolve_entry_commit,
)
from .perf11_gate import CHARTS_DIR_REL, check_perf11

RELEASE_TAG_RE = re.compile(r"^v([1-9][0-9]*)\.([0-9]+)\.0$")
MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
LLAMACPP_ASSET_URL_RE = re.compile(
    r"^https://github\.com/bajor/unpolar-inference/releases/download/"
    r"(llamacpp-[A-Za-z0-9._-]+-[0-9a-f]{8,})/([A-Za-z0-9._-]+\.xcframework\.zip)$"
)
REQUIRED_BINARY_TARGETS: tuple[str, ...] = ("LlamaRuntime", "LlamaReference")


@dataclass(frozen=True)
class BinaryTargetRecord:
    name: str
    url: str
    checksum: str
    release_tag: str
    asset_name: str


def parse_release_tag(tag: str) -> tuple[int, int] | None:
    """Parse a vMAJOR.MINOR.0 SwiftPM release tag; return None for asset or non-release tags."""
    match = RELEASE_TAG_RE.match(tag.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def read_git_bytes(root: Path, ref: str, rel_path: str) -> bytes | None:
    proc = run_git(root, ["show", f"{ref}:{rel_path}"], check=False)
    return proc.stdout if proc.returncode == 0 else None


def read_git_text(root: Path, ref: str, rel_path: str) -> str | None:
    raw = read_git_bytes(root, ref, rel_path)
    return raw.decode("utf-8", errors="replace") if raw is not None else None


def read_contract_version(root: Path, ref: str) -> tuple[int | None, str | None]:
    raw = read_git_text(root, ref, "contract/VERSION")
    if raw is None:
        return None, f"REL-02: contract/VERSION missing at {ref}"
    stripped = raw.strip()
    if not MAJOR_VERSION_RE.match(stripped):
        return None, f"REL-02: invalid contract/VERSION '{stripped}' at {ref}"
    return int(stripped), None


def _strip_swift_comments(text: str) -> str:
    """Remove // line comments and /* ... */ block comments while preserving string literals."""
    out: list[str] = []
    idx = 0
    length = len(text)
    in_string = False
    while idx < length:
        ch = text[idx]
        nxt = text[idx + 1] if idx + 1 < length else ""
        if in_string:
            out.append(ch)
            if ch == "\\" and idx + 1 < length:
                out.append(nxt)
                idx += 2
                continue
            if ch == '"':
                in_string = False
            idx += 1
        elif ch == '"':
            in_string = True
            out.append(ch)
            idx += 1
        elif ch == "/" and nxt == "/":
            idx += 2
            while idx < length and text[idx] != "\n":
                idx += 1
        elif ch == "/" and nxt == "*":
            idx += 2
            while idx + 1 < length and not (text[idx] == "*" and text[idx + 1] == "/"):
                idx += 1
            idx += 2
        else:
            out.append(ch)
            idx += 1
    return "".join(out)


def _extract_balanced_call(text: str, open_paren_idx: int) -> str | None:
    depth = 0
    in_string = False
    idx = open_paren_idx
    while idx < len(text):
        ch = text[idx]
        if in_string:
            if ch == "\\" and idx + 1 < len(text):
                idx += 2
                continue
            if ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_idx + 1 : idx]
        idx += 1
    return None


def _parse_swift_string_concat(expr: str) -> str | None:
    tokens = re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"', expr)
    if not tokens:
        return None
    remainder = re.sub(r'"([^"\\]*(?:\\.[^"\\]*)*)"', "", expr)
    if remainder.replace("+", "").strip():
        return None
    return "".join(tokens)


def parse_package_binary_targets(
    package_text: str,
) -> tuple[dict[str, BinaryTargetRecord], list[str]]:
    """Parse every URL-backed .binaryTarget(name:url:checksum:) entry in Package.swift."""
    clean = _strip_swift_comments(package_text)
    targets: dict[str, BinaryTargetRecord] = {}
    errors: list[str] = []
    for match in re.finditer(r"\.binaryTarget\s*\(", clean):
        body = _extract_balanced_call(clean, match.end() - 1)
        if body is None:
            errors.append("REL-02: unclosed .binaryTarget(...) block in Package.swift")
            continue
        if "url:" not in body and "checksum:" not in body:
            continue
        name_m = re.search(r'\bname\s*:\s*"([^"]+)"', body)
        url_m = re.search(r"\burl\s*:\s*(.*?),\s*checksum\s*:", body, re.DOTALL)
        checksum_m = re.search(r'\bchecksum\s*:\s*"([^"]+)"', body)
        if not name_m or not url_m or not checksum_m:
            errors.append("REL-02: malformed .binaryTarget(name:url:checksum:) in Package.swift")
            continue
        name = name_m.group(1).strip()
        url = _parse_swift_string_concat(url_m.group(1).strip())
        checksum = checksum_m.group(1).strip().lower()
        if not url:
            errors.append(f"REL-02: .binaryTarget '{name}' has unparseable url expression")
            continue
        url_match = LLAMACPP_ASSET_URL_RE.match(url)
        if not url_match:
            errors.append(
                f"REL-02: .binaryTarget '{name}' url '{url}' must point to an immutable "
                "llamacpp-* XCFramework asset on github.com/bajor/unpolar-inference Releases"
            )
            continue
        if not SHA256_RE.match(checksum):
            errors.append(
                f"REL-02: .binaryTarget '{name}' checksum '{checksum}' is not a valid SHA-256"
            )
            continue
        targets[name] = BinaryTargetRecord(
            name=name,
            url=url,
            checksum=checksum,
            release_tag=url_match.group(1),
            asset_name=url_match.group(2),
        )
    return targets, errors


def _default_check_remote_asset(url: str) -> tuple[bool, str]:
    req = urllib.request.Request(
        url,
        method="HEAD",
        headers={"User-Agent": "unpolar-inference-rel02"},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            status = getattr(resp, "status", 200)
            return (200 <= status < 300), f"HTTP {status}"
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}"
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return False, str(exc)


def _extract_profiles_binary_facts(
    profiles: dict[str, Any],
) -> tuple[dict[str, str], dict[str, dict[str, str]], dict[str, tuple[str, str]], list[str]]:
    errors: list[str] = []
    ios_prof = profiles.get("ios-decision") or {}
    mac_prof = profiles.get("macos-decision") or {}
    ios_build = (ios_prof.get("envelope") or {}).get("build") or {}
    mac_env = mac_prof.get("envelope") or {}
    mac_build = mac_env.get("build") or {}
    mac_ref = mac_env.get("reference_build") or {}

    raw_slices = {
        "ios-arm64": (ios_build.get("binary_sha256") or {}).get("ios-arm64"),
        "ios-arm64-simulator": (ios_build.get("binary_sha256") or {}).get("ios-arm64-simulator"),
        "macos-arm64": (mac_build.get("binary_sha256") or {}).get("macos-arm64"),
        "reference-macos-arm64": (mac_ref.get("binary_sha256") or {}).get("macos-arm64"),
    }
    slices: dict[str, str] = {}
    for key, val in raw_slices.items():
        if not isinstance(val, str) or not SHA256_RE.match(val):
            errors.append(f"REL-02: contract/profiles.yaml missing valid binary_sha256 '{key}'")
        else:
            slices[key] = val

    models: dict[str, dict[str, str]] = {}
    for prof_name, prof_doc in (("ios-decision", ios_prof), ("macos-decision", mac_prof)):
        model_node = prof_doc.get("model") or {}
        m_val = str(model_node.get("value") or "").strip()
        m_sha = str(model_node.get("sha256") or "").strip().lower()
        if not m_val or not SHA256_RE.match(m_sha):
            errors.append(
                f"REL-02: contract/profiles.yaml missing model value/sha256 for '{prof_name}'"
            )
        else:
            models[prof_name] = {"model": m_val, "sha256": m_sha}

    ios_tag = str(ios_build.get("xcframework_release_tag") or "").strip()
    ios_zip = str(ios_build.get("xcframework_zip_sha256") or "").strip().lower()
    mac_tag = str(mac_build.get("xcframework_release_tag") or "").strip()
    mac_zip = str(mac_build.get("xcframework_zip_sha256") or "").strip().lower()
    ref_tag = str(mac_ref.get("xcframework_release_tag") or "").strip()
    ref_zip = str(mac_ref.get("xcframework_zip_sha256") or "").strip().lower()
    xcf_expected: dict[str, tuple[str, str]] = {"LlamaReference": (ref_tag, ref_zip)}
    if ios_tag != mac_tag or ios_zip != mac_zip:
        errors.append("REL-02: ios-decision and macos-decision LlamaRuntime xcframework metadata differ")
    else:
        xcf_expected["LlamaRuntime"] = (ios_tag, ios_zip)
    return slices, models, xcf_expected, errors


def verify_binary_targets_at_ref(
    root: Path,
    ref: str,
    *,
    verify_remote_assets: bool = False,
    asset_checker: Callable[[str], tuple[bool, str]] | None = None,
) -> tuple[dict[str, BinaryTargetRecord], list[str]]:
    """Verify committed .binaryTarget URLs/checksums match contract/profiles.yaml and exist."""
    pkg_text = read_git_text(root, ref, "Package.swift")
    if pkg_text is None:
        return {}, [f"REL-02: Package.swift missing at {ref}"]
    targets, errors = parse_package_binary_targets(pkg_text)
    for req in REQUIRED_BINARY_TARGETS:
        if req not in targets:
            errors.append(f"REL-02: Package.swift at {ref} missing required .binaryTarget '{req}'")

    prof_text = read_git_text(root, ref, "contract/profiles.yaml")
    if prof_text is None:
        return targets, [*errors, f"REL-02: contract/profiles.yaml missing at {ref}"]
    try:
        parsed = _load_yaml_text(prof_text, "contract/profiles.yaml")
    except ValueError as exc:
        return targets, [*errors, f"REL-02: invalid contract/profiles.yaml at {ref}: {exc}"]
    profiles = parsed.get("profiles") if isinstance(parsed, dict) else None
    if not isinstance(profiles, dict):
        return targets, [*errors, f"REL-02: contract/profiles.yaml at {ref} missing 'profiles'"]

    _, _, xcf_expected, prof_errors = _extract_profiles_binary_facts(profiles)
    errors.extend(prof_errors)
    for name, rec in sorted(targets.items()):
        if name in xcf_expected:
            exp_tag, exp_sha = xcf_expected[name]
            if exp_tag and rec.release_tag != exp_tag:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' release tag '{rec.release_tag}' != "
                    f"contract/profiles.yaml '{exp_tag}'"
                )
            if exp_sha and rec.checksum != exp_sha:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' checksum '{rec.checksum}' != "
                    f"contract/profiles.yaml '{exp_sha}'"
                )
        if verify_remote_assets:
            checker = asset_checker or _default_check_remote_asset
            ok, detail = checker(rec.url)
            if not ok:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' asset URL unreachable ({detail}): {rec.url}"
                )
    return targets, errors


def _collect_history_entries_at_ref(
    root: Path,
    ref: str,
    source_commit: str,
) -> tuple[list[dict[str, str]], list[str]]:
    eff_sha, eff_err = resolve_effective_measured_commit(root, head=source_commit)
    if eff_err is not None or eff_sha is None:
        return [], [eff_err or f"REL-02: cannot resolve effective measured commit for {source_commit}"]
    expected_tree_hash = compute_code_tree_hash(root, ref=eff_sha)

    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", ref, "--", HISTORY_DIR_REL], check=False
    )
    if ls_proc.returncode != 0:
        return [], []
    matched: list[dict[str, str]] = []
    for raw_path in ls_proc.stdout.split(b"\x00"):
        if not raw_path:
            continue
        rel = raw_path.decode("utf-8", errors="replace")
        name = Path(rel).name
        if name == "README.md" or name.startswith(".") or Path(rel).suffix.lower() != ".json":
            continue
        blob = read_git_bytes(root, ref, rel)
        if blob is None:
            continue
        try:
            data = json.loads(blob.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            continue
        if not isinstance(data, dict):
            continue
        entry_tree = str(data.get("code_tree_hash") or "")
        resolved = resolve_entry_commit(root, rel, data, anchor_ref=source_commit)
        if resolved != eff_sha and entry_tree != expected_tree_hash:
            continue
        matched.append(
            {
                "build": str(data.get("build") or ""),
                "code_tree_hash": entry_tree,
                "device_or_host": str(data.get("device_or_host") or ""),
                "outcome": str(data.get("outcome") or ""),
                "path": rel,
                "record_id": str(data.get("record_id") or Path(rel).stem),
                "sha256": hashlib.sha256(blob).hexdigest(),
            }
        )
    matched.sort(key=lambda item: item["path"])
    return matched, []


def _collect_chart_index_at_ref(root: Path, ref: str) -> tuple[dict[str, Any] | None, str | None]:
    index_rel = f"{CHARTS_DIR_REL}/README.md"
    index_blob = read_git_bytes(root, ref, index_rel)
    if index_blob is None:
        return None, f"REL-02: missing chart index '{index_rel}' at {ref}"
    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", ref, "--", CHARTS_DIR_REL], check=False
    )
    svg_count = 0
    if ls_proc.returncode == 0:
        for raw_path in ls_proc.stdout.split(b"\x00"):
            if raw_path and raw_path.decode("utf-8", errors="replace").lower().endswith(".svg"):
                svg_count += 1
    return (
        {
            "chart_count": svg_count,
            "path": index_rel,
            "sha256": hashlib.sha256(index_blob).hexdigest(),
        },
        None,
    )


def format_canonical_json(payload: dict[str, Any]) -> str:
    """Serialize payload identically to DecisionContract CanonicalJSONValue.canonicalString()."""
    return json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def build_release_info(
    root: Path,
    tag: str,
    *,
    evidence_ref: str | None = None,
    perf11_artifact: Path | None = None,
) -> tuple[dict[str, Any] | None, list[str]]:
    """Build deterministic canonical release.json facts strictly from a tagged git commit."""
    if parse_release_tag(tag) is None:
        return None, [f"REL-02: invalid release tag '{tag}' (expected vMAJOR.MINOR.0)"]
    rev = run_git(root, ["rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return None, [f"REL-02: tag '{tag}' does not exist in git"]
    source_commit = rev.stdout.decode("utf-8", errors="replace").strip()

    contract_ver, ver_err = read_contract_version(root, source_commit)
    if ver_err is not None or contract_ver is None:
        return None, [ver_err or f"REL-02: contract/VERSION missing at {tag}"]

    pkg_text = read_git_text(root, source_commit, "Package.swift")
    if pkg_text is None:
        return None, [f"REL-02: Package.swift missing at {tag}"]
    targets, target_errs = parse_package_binary_targets(pkg_text)
    for req in REQUIRED_BINARY_TARGETS:
        if req not in targets:
            target_errs.append(f"REL-02: Package.swift at {tag} missing required .binaryTarget '{req}'")

    prof_text = read_git_text(root, source_commit, "contract/profiles.yaml")
    if prof_text is None:
        return None, [*target_errs, f"REL-02: contract/profiles.yaml missing at {tag}"]
    try:
        parsed_prof = _load_yaml_text(prof_text, "contract/profiles.yaml")
    except ValueError as exc:
        return None, [*target_errs, f"REL-02: invalid contract/profiles.yaml at {tag}: {exc}"]
    profiles = parsed_prof.get("profiles") if isinstance(parsed_prof, dict) else None
    if not isinstance(profiles, dict):
        return None, [*target_errs, f"REL-02: contract/profiles.yaml at {tag} missing 'profiles'"]
    slices, models, xcf_expected, prof_errs = _extract_profiles_binary_facts(profiles)
    for name, rec in sorted(targets.items()):
        if name in xcf_expected:
            exp_tag, exp_sha = xcf_expected[name]
            if exp_tag and rec.release_tag != exp_tag:
                prof_errs.append(
                    f"REL-02: .binaryTarget '{name}' release tag '{rec.release_tag}' != "
                    f"contract/profiles.yaml '{exp_tag}'"
                )
            if exp_sha and rec.checksum != exp_sha:
                prof_errs.append(
                    f"REL-02: .binaryTarget '{name}' checksum '{rec.checksum}' != "
                    f"contract/profiles.yaml '{exp_sha}'"
                )
    errors = [*target_errs, *prof_errs]

    history_entries, hist_errs = _collect_history_entries_at_ref(root, source_commit, source_commit)
    errors.extend(hist_errs)

    artifact_payload: dict[str, Any] | None = None
    if perf11_artifact is not None:
        if not perf11_artifact.is_file():
            errors.append(f"REL-02: perf11 artifact not found: {perf11_artifact.name}")
        else:
            raw_art = perf11_artifact.read_bytes()
            try:
                art_doc = json.loads(raw_art.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                errors.append(f"REL-02: invalid perf11 artifact JSON: {exc}")
            else:
                if not isinstance(art_doc, dict) or art_doc.get("outcome") != "pass":
                    errors.append("REL-02: perf11 artifact must record outcome == 'pass'")
                else:
                    artifact_payload = {
                        "name": perf11_artifact.name,
                        "sha256": hashlib.sha256(raw_art).hexdigest(),
                    }

    if not history_entries and artifact_payload is None:
        errors.append(
            f"REL-02: no matching PERF-11 measurement history entry found for {tag} ({source_commit[:12]})"
        )

    chart_index, chart_err = _collect_chart_index_at_ref(root, source_commit)
    if chart_err is not None or chart_index is None:
        errors.append(chart_err or f"REL-02: missing chart index at {tag}")

    if errors:
        return None, errors

    xcf_map = {
        name: {"checksum": rec.checksum, "release_tag": rec.release_tag, "url": rec.url}
        for name, rec in sorted(targets.items())
    }
    payload: dict[str, Any] = {
        "binary_digests": {"models": models, "slices": slices, "xcframeworks": xcf_map},
        "chart_index": chart_index,
        "contract_version": contract_ver,
        "history_entries": history_entries,
        "schema": 1,
        "source_commit": source_commit,
        "tag": tag,
    }
    if evidence_ref:
        payload["evidence_ref"] = evidence_ref.strip()
    if artifact_payload is not None:
        payload["perf11_artifact"] = artifact_payload
    return payload, []


def write_perf11_evidence(root: Path, *, head: str, out_path: Path) -> tuple[int, str]:
    """Verify PERF-11 on head and write a deterministic PERF-11 evidence summary JSON."""
    rev = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return 1, f"PERF-11: cannot resolve head '{head}'"
    head_sha = rev.stdout.decode("utf-8", errors="replace").strip()
    errors = check_perf11(
        root, head=head_sha, branch="main", committed_only=True, require_floor_devices=True
    )
    if errors:
        return 1, "\n".join(errors)
    eff_sha, _ = resolve_effective_measured_commit(root, head=head_sha)
    target_sha = eff_sha or head_sha
    entries, entry_errs = _collect_history_entries_at_ref(root, head_sha, head_sha)
    if entry_errs:
        return 1, "\n".join(entry_errs)
    payload = {
        "code_tree_hash": compute_code_tree_hash(root, ref=target_sha),
        "head_commit": head_sha,
        "history_entries": entries,
        "measured_commit": target_sha,
        "outcome": "pass",
        "schema": 1,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(format_canonical_json(payload) + "\n", encoding="utf-8")
    return 0, f"PERF-11: wrote evidence artifact {out_path}"
