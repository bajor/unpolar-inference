"""Model import contract version (MODEL-08) and package integrity checks."""

from __future__ import annotations

import importlib
import importlib.util
import json
import re
import subprocess
from pathlib import Path
from typing import Any

from .git_utils import run_git

MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
MEASUREMENT_RECORD_RE = re.compile(
    r"(?:M-\d{4}-\d{2}-\d{2}|docs/measurements/[^\s]+|https?://[^\s]+measurements[^\s]+)"
)
LOCAL_MEASUREMENT_PATH_RE = re.compile(r"(?<![A-Za-z0-9_./:-])(docs/measurements/[A-Za-z0-9_./-]+)")
MIB_BYTES = 1_048_576
FORMAT2_NAME_TOKENS = (
    "format2",
    "format_2",
    "prompt",
    "readout",
    "option",
    "template",
    "neutraliz",
    "calibrat",
    "chat",
    "render",
)
FORMAT2_CONTENT_RE = re.compile(
    r"(?:format_?2|option_?codes?|chat_?template|system_?message|neutraliz\w*|"
    r"zero_?width|calibrat\w*|noul|readout|max_?state_?tokens|basal_?prompt)",
    re.IGNORECASE,
)
REQUIRED_CONTRACT_FILES = (
    "contract/VERSION",
    "contract/profiles.yaml",
    "contract/release.schema.json",
    "contract/basal-register.json",
    "contract/allowed-derivations.json",
    "contract/format-2-conformance.json",
)
REQUIRED_PROFILES = ("ios-decision", "macos-decision")


def _read_git_blob_text(root: Path, ref: str, rel_path: str) -> str | None:
    proc = run_git(root, ["show", f"{ref}:{rel_path}"], check=False)
    if proc.returncode != 0 or b"\x00" in proc.stdout:
        return None
    return proc.stdout.decode("utf-8", errors="replace")


def _read_staged_text(root: Path, rel_path: str) -> str | None:
    proc = run_git(root, ["show", f":{rel_path}"], check=False)
    if proc.returncode != 0 or b"\x00" in proc.stdout:
        return None
    return proc.stdout.decode("utf-8", errors="replace")


def _resolve_base_ref(root: Path, explicit_base: str | None) -> tuple[str | None, str | None]:
    if explicit_base:
        if run_git(root, ["rev-parse", "--verify", f"{explicit_base}^{{commit}}"], check=False).returncode != 0:
            return None, f"MODEL-08: base ref '{explicit_base}' could not be resolved"
        return explicit_base, None
    if run_git(root, ["rev-parse", "--verify", "origin/main^{commit}"], check=False).returncode == 0:
        return "origin/main", None
    if run_git(root, ["remote", "get-url", "origin"], check=False).returncode == 0:
        return None, "MODEL-08: 'origin/main' not found locally; run 'git fetch origin'"
    branch = run_git(root, ["rev-parse", "--abbrev-ref", "HEAD"], check=False).stdout.decode(
        "utf-8", errors="replace"
    ).strip()
    if branch != "main" and run_git(root, ["rev-parse", "--verify", "main^{commit}"], check=False).returncode == 0:
        return "main", None
    if run_git(root, ["rev-parse", "--verify", "HEAD^{commit}"], check=False).returncode == 0:
        return "HEAD", None
    return None, "MODEL-08: repository has no commits to compare against"


def _is_format2_change(
    root: Path,
    base_ref: str,
    rel: str,
    *,
    target_ref: str | None = None,
    staged: bool = False,
) -> bool:
    """Detect format-2 rule edits under Sources/BasalRuntime/ across commits, staging, or worktree."""
    if not rel.startswith("Sources/BasalRuntime/"):
        return False
    if any(tok in Path(rel).name.lower() for tok in FORMAT2_NAME_TOKENS):
        return True
    if staged:
        diff_args = (
            ["diff", "--cached", "--no-renames", base_ref, "--", rel]
            if base_ref
            else ["diff", "--cached", "--no-renames", "--", rel]
        )
    elif target_ref is not None:
        diff_args = ["diff", "--no-renames", f"{base_ref}..{target_ref}", "--", rel]
    else:
        diff_args = ["diff", "--no-renames", base_ref, "--", rel]
    diff = run_git(root, diff_args, check=False)
    if diff.returncode == 0 and diff.stdout.strip():
        delta = "\n".join(
            ln[1:]
            for ln in diff.stdout.decode("utf-8", errors="replace").splitlines()
            if ln.startswith(("+", "-")) and not ln.startswith(("+++", "---"))
        )
        return bool(FORMAT2_CONTENT_RE.search(delta))
    if staged:
        text = _read_staged_text(root, rel)
    elif target_ref is not None:
        text = _read_git_blob_text(root, target_ref, rel)
    else:
        path = root / rel
        text = path.read_text(encoding="utf-8", errors="replace") if path.is_file() else None
    return bool(text and FORMAT2_CONTENT_RE.search(text))


def _check_target_version(
    root: Path,
    *,
    mb_ver: int | None,
    required_bump_base: int,
    base_ref: str,
    cur_raw: str | None,
    changed: set[str],
    target_ref: str | None,
    staged: bool,
    scope: str,
) -> list[str]:
    triggers = [
        rel
        for rel in sorted(changed)
        if (rel.startswith("contract/") and rel != "contract/VERSION")
        or _is_format2_change(root, base_ref, rel, target_ref=target_ref, staged=staged)
    ]
    if mb_ver is None:
        if cur_raw is not None:
            stripped = cur_raw.strip()
            if not MAJOR_VERSION_RE.match(stripped):
                return [
                    f"MODEL-08: contract/VERSION invalid '{stripped}' in {scope} "
                    "(expected positive integer)"
                ]
            if triggers and required_bump_base > 0 and int(stripped) <= required_bump_base:
                return [
                    f"MODEL-08: contract/VERSION in {scope} must be bumped above "
                    f"{required_bump_base} (currently {stripped}) for: {', '.join(triggers)}"
                ]
        elif triggers and required_bump_base > 0:
            return [
                f"MODEL-08: contract/VERSION missing in {scope}; rebase and bump above "
                f"{required_bump_base} for: {', '.join(triggers)}"
            ]
        return []
    if cur_raw is None:
        return [f"MODEL-08: contract/VERSION was deleted in {scope}; never remove contract/VERSION"]
    stripped = cur_raw.strip()
    if not MAJOR_VERSION_RE.match(stripped):
        return [
            f"MODEL-08: contract/VERSION invalid '{stripped}' in {scope} "
            "(expected positive integer)"
        ]
    cur_ver = int(stripped)
    if cur_ver < mb_ver:
        return [f"MODEL-08: contract/VERSION decreased in {scope} ({mb_ver} -> {cur_ver})"]
    if triggers and cur_ver <= required_bump_base:
        return [
            f"MODEL-08: contract/VERSION in {scope} must be bumped above "
            f"{required_bump_base} (currently {cur_ver}) for: {', '.join(triggers)}"
        ]
    return []


def _collect_null_separated(root: Path, git_args: list[str]) -> set[str]:
    proc = run_git(root, git_args, check=False)
    if proc.returncode != 0:
        return set()
    return {item.decode("utf-8", errors="replace") for item in proc.stdout.split(b"\x00") if item}


def _resolve_staged_base(root: Path) -> tuple[str | None, int | None, int, str | None]:
    """Resolve merge-base against upstream main for staged checks, falling back to HEAD."""
    if run_git(root, ["rev-parse", "--verify", "HEAD^{commit}"], check=False).returncode != 0:
        return None, None, 0, None
    resolved_base, _ = _resolve_base_ref(root, None)
    base_ref = "HEAD"
    tip_ref = "HEAD"
    if resolved_base is not None:
        mb_proc = run_git(root, ["merge-base", resolved_base, "HEAD"], check=False)
        mb = mb_proc.stdout.decode("utf-8", errors="replace").strip()
        if mb_proc.returncode == 0 and mb:
            base_ref = mb
            tip_ref = resolved_base
    mb_raw = _read_git_blob_text(root, base_ref, "contract/VERSION")
    tip_raw = _read_git_blob_text(root, tip_ref, "contract/VERSION")
    mb_ver: int | None = None
    if mb_raw is not None:
        if not MAJOR_VERSION_RE.match(mb_raw.strip()):
            return None, None, 0, f"MODEL-08: invalid base contract/VERSION '{mb_raw.strip()}'"
        mb_ver = int(mb_raw.strip())
    tip_ver = 0
    if tip_raw is not None:
        if not MAJOR_VERSION_RE.match(tip_raw.strip()):
            return (
                None,
                None,
                0,
                f"MODEL-08: invalid base contract/VERSION '{tip_raw.strip()}' at {tip_ref}",
            )
        tip_ver = int(tip_raw.strip())
    return base_ref, mb_ver, max(mb_ver or 0, tip_ver), None


def _check_staged_contract_version(root: Path) -> list[str]:
    staged_vs_head = _collect_null_separated(
        root, ["diff", "--cached", "--name-only", "--no-renames", "-z"]
    )
    if not staged_vs_head:
        return []
    base_ref, mb_ver, required_bump_base, base_err = _resolve_staged_base(root)
    if base_err is not None:
        return [base_err]
    staged_changed = (
        _collect_null_separated(
            root, ["diff", "--cached", "--name-only", "--no-renames", "-z", base_ref]
        )
        if base_ref is not None
        else staged_vs_head
    )
    staged_raw = _read_staged_text(root, "contract/VERSION")
    return _check_target_version(
        root,
        mb_ver=mb_ver,
        required_bump_base=required_bump_base,
        base_ref=base_ref or "",
        cur_raw=staged_raw,
        changed=staged_changed,
        target_ref=None,
        staged=True,
        scope="staged index",
    )


def check_contract_version(
    root: Path,
    *,
    base: str | None = None,
    head: str = "HEAD",
    staged: bool = False,
) -> list[str]:
    """MODEL-08: fail changes under contract/** or BasalRuntime format-2 rules without VERSION raise."""
    if staged:
        return _check_staged_contract_version(root)

    resolved_base, base_err = _resolve_base_ref(root, base)
    if base_err is not None or resolved_base is None:
        return [base_err or "MODEL-08: unresolved base ref"]
    mb_proc = run_git(root, ["merge-base", resolved_base, head], check=False)
    merge_base = mb_proc.stdout.decode("utf-8", errors="replace").strip()
    if mb_proc.returncode != 0 or not merge_base:
        return [f"MODEL-08: no merge-base between {resolved_base} and {head}"]

    mb_raw = _read_git_blob_text(root, merge_base, "contract/VERSION")
    tip_raw = _read_git_blob_text(root, resolved_base, "contract/VERSION")
    mb_ver: int | None = None
    if mb_raw is not None:
        if not MAJOR_VERSION_RE.match(mb_raw.strip()):
            return [f"MODEL-08: invalid merge-base contract/VERSION '{mb_raw.strip()}'"]
        mb_ver = int(mb_raw.strip())
    tip_ver = 0
    if tip_raw is not None:
        if not MAJOR_VERSION_RE.match(tip_raw.strip()):
            return [
                f"MODEL-08: invalid base contract/VERSION '{tip_raw.strip()}' at {resolved_base}"
            ]
        tip_ver = int(tip_raw.strip())
    required_bump_base = max(mb_ver or 0, tip_ver)

    head_changed = _collect_null_separated(
        root, ["diff", "--name-only", "--no-renames", "-z", f"{merge_base}..{head}"]
    )
    head_raw = _read_git_blob_text(root, head, "contract/VERSION")
    errors = _check_target_version(
        root,
        mb_ver=mb_ver,
        required_bump_base=required_bump_base,
        base_ref=merge_base,
        cur_raw=head_raw,
        changed=head_changed,
        target_ref=head,
        staged=False,
        scope=head,
    )
    if head != "HEAD":
        return errors

    wt_changed = set(head_changed)
    wt_changed.update(_collect_null_separated(root, ["diff", "--name-only", "--no-renames", "-z", merge_base]))
    wt_changed.update(
        _collect_null_separated(root, ["diff", "--cached", "--name-only", "--no-renames", "-z", merge_base])
    )
    wt_changed.update(_collect_null_separated(root, ["ls-files", "--others", "--exclude-standard", "-z"]))
    cur_path = root / "contract" / "VERSION"
    wt_raw = cur_path.read_text(encoding="utf-8", errors="replace") if cur_path.is_file() else None
    for err in _check_target_version(
        root,
        mb_ver=mb_ver,
        required_bump_base=required_bump_base,
        base_ref=merge_base,
        cur_raw=wt_raw,
        changed=wt_changed,
        target_ref=None,
        staged=False,
        scope="working tree",
    ):
        if err not in errors:
            errors.append(err)
    return errors


def _load_yaml_text(raw: str, label: str) -> Any:
    if importlib.util.find_spec("yaml") is not None:
        yaml_mod = importlib.import_module("yaml")
        try:
            return yaml_mod.safe_load(raw)
        except Exception as exc:
            raise ValueError(f"YAML parse error in {label}: {exc}") from exc
    proc = subprocess.run(
        [
            "ruby",
            "-ryaml",
            "-rjson",
            "-e",
            "puts JSON.generate(YAML.safe_load(STDIN.read, aliases: true))",
        ],
        input=raw,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise ValueError(f"YAML parse error in {label}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


MEASURED_PROFILE_KEYS = ("engine_peak_mib", "engine_load_increment_bytes", "model")
MEASURED_ENVELOPE_KEYS = (
    "n_seq_max",
    "n_ctx",
    "n_batch",
    "n_ubatch",
    "n_outputs_max",
    "n_threads",
    "state_reuse",
)


def _check_local_measurement_paths(root: Path, text: str, path: str, errors: list[str]) -> None:
    resolved_root = root.resolve()
    measurements_dir = (resolved_root / "docs" / "measurements").resolve()
    for match in LOCAL_MEASUREMENT_PATH_RE.finditer(text):
        rel_path = match.group(1).rstrip(".,);:")
        candidate = (resolved_root / rel_path).resolve()
        is_inside = measurements_dir in candidate.parents
        if not is_inside or not candidate.is_file():
            errors.append(
                f"BUDGET-03: contract/profiles.yaml {path} cites missing local measurement "
                f"record '{rel_path}'"
            )


def _check_cited_value_nodes(root: Path, node: Any, path: str, errors: list[str]) -> None:
    if isinstance(node, list):
        for idx, item in enumerate(node):
            _check_cited_value_nodes(root, item, f"{path}[{idx}]", errors)
        return
    if not isinstance(node, dict):
        return
    cites = node.get("cites")
    if isinstance(cites, str):
        _check_local_measurement_paths(root, cites, f"{path}.cites", errors)
    if "value" in node:
        val = node["value"]
        if val is not None:
            has_record = isinstance(cites, str) and bool(MEASUREMENT_RECORD_RE.search(cites))
            if not has_record:
                errors.append(
                    f"BUDGET-03: contract/profiles.yaml {path} sets non-null value '{val}' "
                    "without naming a measurement record in 'cites'"
                )
    for key, child in node.items():
        _check_cited_value_nodes(root, child, f"{path}.{key}" if path else key, errors)


def _check_measured_field_shapes(prof_name: str, prof: dict[str, Any], errors: list[str]) -> None:
    for key in MEASURED_PROFILE_KEYS:
        if key not in prof:
            errors.append(f"MODEL-08: contract/profiles.yaml {prof_name} missing '{key}'")
            continue
        node = prof[key]
        if node is not None and (not isinstance(node, dict) or "value" not in node):
            errors.append(
                f"BUDGET-03: contract/profiles.yaml {prof_name}.{key} must be null or a {{value, cites}} mapping"
            )
    envelope = prof.get("envelope")
    if not isinstance(envelope, dict):
        errors.append(f"MODEL-08: contract/profiles.yaml {prof_name}.envelope must be a mapping")
        return
    for key in MEASURED_ENVELOPE_KEYS:
        if key not in envelope:
            continue
        node = envelope[key]
        if node is not None and (not isinstance(node, dict) or "value" not in node):
            errors.append(
                f"BUDGET-03: contract/profiles.yaml {prof_name}.envelope.{key} must be null or a {{value, cites}} mapping"
            )


def _check_engine_ledger_bound(
    prof_name: str,
    prof: dict[str, Any],
    ledger: list[Any],
    errors: list[str],
) -> None:
    steady_bytes = 0
    max_transient_bytes = 0
    for entry in ledger:
        if not isinstance(entry, dict):
            continue
        entry_id = entry.get("id", "<unnamed>")
        max_b = entry.get("max_bytes")
        if not isinstance(max_b, int) or isinstance(max_b, bool) or max_b < 0:
            errors.append(
                f"BUDGET-03: contract/profiles.yaml {prof_name}.engine_ledger[{entry_id}] "
                f"max_bytes must be a non-negative integer, got {max_b!r}"
            )
            continue
        if entry.get("charge") == "transient":
            max_transient_bytes = max(max_transient_bytes, max_b)
        else:
            steady_bytes += max_b
    ledger_mib = (steady_bytes + max_transient_bytes) / MIB_BYTES
    peak_node = prof.get("engine_peak_mib")
    if isinstance(peak_node, dict):
        peak_val = peak_node.get("value")
        if isinstance(peak_val, (int, float)) and not isinstance(peak_val, bool):
            if ledger_mib > float(peak_val) + 0.02:
                errors.append(
                    f"BUDGET-03: contract/profiles.yaml {prof_name}.engine_ledger sum "
                    f"{ledger_mib:.2f} MiB exceeds engine_peak_mib.value {float(peak_val):.2f} MiB"
                )


def _validate_profile_entry(root: Path, prof_name: str, prof: Any, errors: list[str]) -> None:
    if not isinstance(prof, dict):
        errors.append(f"MODEL-08: contract/profiles.yaml profile '{prof_name}' must be a mapping")
        return
    cap = prof.get("model_artifact_mib")
    if not isinstance(cap, int) or isinstance(cap, bool) or cap <= 0:
        errors.append(
            f"MODEL-08: contract/profiles.yaml {prof_name}.model_artifact_mib must be a positive int"
        )
    _check_measured_field_shapes(prof_name, prof, errors)
    _check_cited_value_nodes(root, prof, prof_name, errors)
    ledger = prof.get("engine_ledger")
    if not isinstance(ledger, list) or not ledger:
        errors.append(
            f"MODEL-08: contract/profiles.yaml {prof_name}.engine_ledger must be a non-empty list"
        )
        return
    for entry in ledger:
        if not isinstance(entry, dict):
            errors.append(f"MODEL-08: {prof_name}.engine_ledger entry must be a mapping")
            continue
        entry_id = entry.get("id", "<unnamed>")
        source = entry.get("source")
        if not (isinstance(source, str) and MEASUREMENT_RECORD_RE.search(source)):
            errors.append(
                f"BUDGET-03: contract/profiles.yaml {prof_name}.engine_ledger[{entry_id}] "
                "must cite a measurement record in 'source'"
            )
        else:
            _check_local_measurement_paths(
                root, source, f"{prof_name}.engine_ledger[{entry_id}].source", errors
            )
    _check_engine_ledger_bound(prof_name, prof, ledger, errors)


def check_contract_package(root: Path) -> list[str]:
    """Verify contract/ completeness, JSON/YAML validity, MiB caps, and BUDGET-03 citations."""
    errors: list[str] = []
    for rel in REQUIRED_CONTRACT_FILES:
        if not (root / rel).is_file():
            errors.append(f"MODEL-08: missing required contract package file '{rel}'")
    if errors:
        return errors

    ver_raw = (root / "contract/VERSION").read_text(encoding="utf-8", errors="replace").strip()
    if not MAJOR_VERSION_RE.match(ver_raw):
        errors.append(f"MODEL-08: invalid contract/VERSION '{ver_raw}' (expected positive integer)")

    for json_rel in (
        "contract/release.schema.json",
        "contract/basal-register.json",
        "contract/allowed-derivations.json",
        "contract/format-2-conformance.json",
    ):
        try:
            parsed = json.loads((root / json_rel).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            errors.append(f"MODEL-08: {json_rel} is not valid JSON: {exc}")
            continue
        if not isinstance(parsed, dict):
            errors.append(f"MODEL-08: {json_rel} must be a JSON object")

    try:
        profiles_doc = _load_yaml_text(
            (root / "contract/profiles.yaml").read_text(encoding="utf-8"),
            "contract/profiles.yaml",
        )
    except (OSError, ValueError) as exc:
        errors.append(f"MODEL-08: {exc}")
        return errors

    if not isinstance(profiles_doc, dict) or not isinstance(profiles_doc.get("profiles"), dict):
        errors.append("MODEL-08: contract/profiles.yaml must be a mapping with a 'profiles' key")
        return errors
    if profiles_doc.get("memory_unit") != "MiB":
        errors.append("MODEL-08: contract/profiles.yaml must declare memory_unit: MiB")

    profiles = profiles_doc["profiles"]
    for req_name in REQUIRED_PROFILES:
        if req_name not in profiles:
            errors.append(f"MODEL-08: contract/profiles.yaml missing profile '{req_name}'")
    for prof_name, prof in profiles.items():
        _validate_profile_entry(root, str(prof_name), prof, errors)
    return errors
