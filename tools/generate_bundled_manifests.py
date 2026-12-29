#!/usr/bin/env python3
"""Generate finalized R1 bundled manifests, provenance files, and pico-t derivation record (078).

Produces the five disjoint release assets published under `bundled-manifests-r1-c<ver>-r<rev>`:
  1. macos-decision.provenance.json
  2. macos-decision.release.json
  3. pico-t-derivation-record.json (stage="qualified", parent_tuple_sha256=<Mac tuple_sha256>)
  4. ios-decision.provenance.json
  5. ios-decision.release.json (derived_from=<Mac tuple_sha256>, derivation_record_sha256=...)

All canonical RFC 8785 digests (`input_contract_sha256`, `runtime_envelope_sha256`,
`tuple_sha256`, `derivation_record_sha256`) match `DecisionContract` bit-for-bit.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path
from typing import Any

TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

from lib.contract_checks import MIB_BYTES, _load_yaml_text

DEFAULT_MIN_APP_VERSION = "1.0.0"
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
STOCK_METADATA_SOURCE = "https://huggingface.co/Remek/basal-omni-pico"
STOCK_METADATA_REVISION = "f598459767ba6c7a1a911ba839011fe49f10957f"

MAC_REQUIRED_FILES = (
    "basal-omni-pico-Q8_0.gguf",
    "tokenizer.json",
    "tokenizer_config.json",
    "basal.json",
    "chat_template.jinja",
    "CALIBRATION.gguf.json",
)
IOS_REQUIRED_FILES = (
    "pico-t-Q8_0.gguf",
    "pico-t-tokenizer.json",
    "tokenizer_config.json",
    "basal.json",
    "chat_template.jinja",
    "CALIBRATION.gguf.json",
)


def canonical_json_bytes(value: Any) -> bytes:
    """Serialize JSON in RFC 8785 canonical compact UTF-8 form (sorted ASCII keys)."""
    return json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
        allow_nan=False,
    ).encode("utf-8")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> tuple[int, str]:
    hasher = hashlib.sha256()
    total = 0
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            hasher.update(chunk)
            total += len(chunk)
    return total, hasher.hexdigest()


def _blob_entry(rel_path: str, file_path: Path) -> dict[str, Any]:
    if not file_path.is_file():
        raise FileNotFoundError(f"Missing required artifact file: {file_path}")
    size, digest = sha256_file(file_path)
    return {"bytes": size, "path": rel_path, "sha256": digest}


def _extract_value(node: Any, label: str) -> Any:
    if isinstance(node, dict) and "value" in node:
        val = node["value"]
    else:
        val = node
    if val is None:
        raise ValueError(f"Unqualified null contract field: {label}")
    return val


def load_contract_inputs(contract_dir: Path) -> tuple[int, dict[str, Any], dict[str, Any]]:
    version_text = (contract_dir / "VERSION").read_text(encoding="utf-8").strip()
    contract_version = int(version_text)
    profiles_doc = _load_yaml_text(
        (contract_dir / "profiles.yaml").read_text(encoding="utf-8"),
        "contract/profiles.yaml",
    )
    register_doc = json.loads((contract_dir / "basal-register.json").read_text(encoding="utf-8"))
    return contract_version, profiles_doc, register_doc


def compute_input_contract_sha256(
    contract_version: int,
    profile_name: str,
    profile_doc: dict[str, Any],
) -> str:
    descriptor = {
        "answer_count_range": [2, 5],
        "contract_version": contract_version,
        "format": "gguf",
        "max_empty_state_prompt_tokens": int(profile_doc["max_empty_state_prompt_tokens"]),
        "min_post_token_allowance": int(profile_doc["min_post_token_allowance"]),
        "profile": profile_name,
        "prompt_schema_version": 2,
    }
    return sha256_bytes(canonical_json_bytes(descriptor))


def compute_runtime_envelope_sha256(profile_name: str, profile_doc: dict[str, Any]) -> str:
    env = profile_doc["envelope"]
    binary_sha = env["build"]["binary_sha256"]
    canonical_env: dict[str, Any] = {
        "backend": str(env["backend"]),
        "build": {"binary_sha256": {str(k): v for k, v in binary_sha.items()}},
        "flash_attn_type": str(env["flash_attn_type"]),
        "kv_unified": bool(env["kv_unified"]),
        "lazy_mode": str(env["lazy_mode"]),
        "load_mode": str(env["load_mode"]),
        "metal": str(env["metal"]),
        "n_batch": int(_extract_value(env["n_batch"], f"{profile_name}.envelope.n_batch")),
        "n_ctx": int(_extract_value(env["n_ctx"], f"{profile_name}.envelope.n_ctx")),
        "n_outputs_max": int(
            _extract_value(env["n_outputs_max"], f"{profile_name}.envelope.n_outputs_max")
        ),
        "n_rs_seq": int(env["n_rs_seq"]),
        "n_seq_max": int(_extract_value(env["n_seq_max"], f"{profile_name}.envelope.n_seq_max")),
        "n_threads": int(_extract_value(env["n_threads"], f"{profile_name}.envelope.n_threads")),
        "n_ubatch": int(_extract_value(env["n_ubatch"], f"{profile_name}.envelope.n_ubatch")),
        "sequences_per_decode": int(env["sequences_per_decode"]),
        "state_reuse": str(
            _extract_value(env["state_reuse"], f"{profile_name}.envelope.state_reuse")
        ),
        "use_extra_bufts": bool(env["use_extra_bufts"]),
    }
    if "gpu_offload" in env and env["gpu_offload"] is not None:
        gpu = env["gpu_offload"]
        canonical_env["gpu_offload"] = {
            "devices": list(gpu["devices"]) if gpu.get("devices") is not None else None,
            "main_gpu": int(gpu["main_gpu"]),
            "n_gpu_layers": int(gpu["n_gpu_layers"]),
            "offload_kqv": bool(gpu["offload_kqv"]),
            "op_offload": bool(gpu["op_offload"]),
            "split_mode": str(gpu["split_mode"]),
        }
    return sha256_bytes(canonical_json_bytes(canonical_env))


def compute_tuple_sha256(
    profile_without_tuple: dict[str, Any],
    referenced_blobs: list[dict[str, Any]],
) -> str:
    sorted_blobs = sorted(referenced_blobs, key=lambda item: item["path"])
    payload = [profile_without_tuple, sorted_blobs]
    return sha256_bytes(canonical_json_bytes(payload))


def _build_macos_provenance(
    *,
    contract_version: int,
    profile_doc: dict[str, Any],
    base_entry: dict[str, Any],
    blobs_by_path: dict[str, dict[str, Any]],
    measurement_rel: str,
    measurement_sha256: str,
) -> dict[str, Any]:
    build = profile_doc["envelope"]["build"]
    return {
        "calibration_source": {
            "filename": "CALIBRATION.gguf.json",
            "revision": base_entry["revision"],
            "sha256": blobs_by_path["CALIBRATION.gguf.json"]["sha256"],
            "source": base_entry["source"],
        },
        "contract_version": contract_version,
        "kind": "release-provenance",
        "metadata_source": {
            "files": {
                name: blobs_by_path[name]["sha256"]
                for name in (
                    "basal.json",
                    "chat_template.jinja",
                    "tokenizer.json",
                    "tokenizer_config.json",
                )
            },
            "revision": STOCK_METADATA_REVISION,
            "source": STOCK_METADATA_SOURCE,
        },
        "model": {
            "architecture": base_entry["architecture"],
            "bytes": blobs_by_path["basal-omni-pico-Q8_0.gguf"]["bytes"],
            "filename": "basal-omni-pico-Q8_0.gguf",
            "id": base_entry["id"],
            "license": base_entry["license"],
            "revision": base_entry["revision"],
            "sha256": blobs_by_path["basal-omni-pico-Q8_0.gguf"]["sha256"],
            "source": base_entry["source"],
        },
        "profile": "macos-decision",
        "qualification_record": {
            "path": measurement_rel,
            "sha256": measurement_sha256,
        },
        "release_kind": "bundled-default",
        "runtime": {
            "binary_sha256": dict(build["binary_sha256"]),
            "runtime": profile_doc["envelope"]["runtime"],
            "runtime_version": profile_doc["envelope"]["runtime_version"],
            "xcframework_release_tag": build["xcframework_release_tag"],
            "xcframework_zip_sha256": build["xcframework_zip_sha256"],
        },
        "schema": 1,
    }


def _build_ios_provenance(
    *,
    contract_version: int,
    profile_doc: dict[str, Any],
    base_entry: dict[str, Any],
    blobs_by_path: dict[str, dict[str, Any]],
    mac_tuple_sha256: str,
    derivation_record: dict[str, Any],
    derivation_record_sha256: str,
    picot_release_tag: str,
    measurement_rel: str,
    measurement_sha256: str,
) -> dict[str, Any]:
    build = profile_doc["envelope"]["build"]
    return {
        "calibration_source": {
            "filename": "CALIBRATION.gguf.json",
            "revision": base_entry["revision"],
            "sha256": blobs_by_path["CALIBRATION.gguf.json"]["sha256"],
            "source": base_entry["source"],
        },
        "contract_version": contract_version,
        "derivation": {
            "derivation_record_sha256": derivation_record_sha256,
            "kind": derivation_record["derivation"],
            "parent_base_sha256": derivation_record["parent_base_sha256"],
            "parent_tuple_sha256": mac_tuple_sha256,
            "recipe_sha256": derivation_record["recipe_sha256"],
            "release_tag": picot_release_tag,
        },
        "kind": "release-provenance",
        "metadata_source": {
            "files": {
                name: blobs_by_path[name]["sha256"]
                for name in ("basal.json", "chat_template.jinja", "tokenizer_config.json")
            },
            "revision": STOCK_METADATA_REVISION,
            "source": STOCK_METADATA_SOURCE,
        },
        "model": {
            "architecture": derivation_record["derived_architecture"],
            "bytes": blobs_by_path["pico-t-Q8_0.gguf"]["bytes"],
            "filename": "pico-t-Q8_0.gguf",
            "id": "pico-t-q8_0",
            "license": base_entry["license"],
            "release_tag": picot_release_tag,
            "sha256": blobs_by_path["pico-t-Q8_0.gguf"]["sha256"],
        },
        "profile": "ios-decision",
        "qualification_record": {
            "path": measurement_rel,
            "sha256": measurement_sha256,
        },
        "release_kind": "bundled-default",
        "runtime": {
            "binary_sha256": dict(build["binary_sha256"]),
            "runtime": profile_doc["envelope"]["runtime"],
            "runtime_version": profile_doc["envelope"]["runtime_version"],
            "xcframework_release_tag": build["xcframework_release_tag"],
            "xcframework_zip_sha256": build["xcframework_zip_sha256"],
        },
        "schema": 1,
        "tokenizer": {
            "bytes": blobs_by_path["pico-t-tokenizer.json"]["bytes"],
            "filename": "pico-t-tokenizer.json",
            "release_tag": picot_release_tag,
            "sha256": blobs_by_path["pico-t-tokenizer.json"]["sha256"],
        },
    }


def _finalize_derivation_record(
    prequal_record: dict[str, Any],
    *,
    mac_tuple_sha256: str,
    base_sha256: str,
    mac_blobs: dict[str, dict[str, Any]],
    ios_blobs: dict[str, dict[str, Any]],
) -> tuple[dict[str, Any], bytes, str]:
    record = dict(prequal_record)
    if record.get("parent_base_sha256") != base_sha256:
        raise ValueError("prequal derivation record parent_base_sha256 mismatches basal register")
    recipe = record.get("recipe")
    if not isinstance(recipe, dict):
        raise ValueError("prequal derivation record missing recipe object")
    expected_recipe_sha = sha256_bytes(canonical_json_bytes(recipe))
    if record.get("recipe_sha256") != expected_recipe_sha:
        raise ValueError("prequal derivation record recipe_sha256 mismatches canonical recipe")
    _check_blob_pair(record, "artifact", ios_blobs["pico-t-Q8_0.gguf"])
    _check_blob_pair(record, "tokenizer", ios_blobs["pico-t-tokenizer.json"])
    _check_blob_pair(record, "calibration", ios_blobs["CALIBRATION.gguf.json"])
    stock_digests = record.get("parent_stock_digests")
    if not isinstance(stock_digests, dict):
        raise ValueError("prequal derivation record missing parent_stock_digests")
    for name in ("basal.json", "chat_template.jinja", "CALIBRATION.gguf.json", "tokenizer_config.json"):
        expected = stock_digests.get(name)
        if expected != mac_blobs[name]["sha256"] or expected != ios_blobs[name]["sha256"]:
            raise ValueError(f"prequal derivation record parent_stock_digests[{name}] mismatch")
    if stock_digests.get("tokenizer.json") != mac_blobs["tokenizer.json"]["sha256"]:
        raise ValueError("prequal derivation record parent_stock_digests[tokenizer.json] mismatch")
    record["stage"] = "qualified"
    record["parent_tuple_sha256"] = mac_tuple_sha256
    record_bytes = canonical_json_bytes(record)
    return record, record_bytes, sha256_bytes(record_bytes)


def _check_blob_pair(record: dict[str, Any], prefix: str, blob: dict[str, Any]) -> None:
    if record.get(f"{prefix}_sha256") != blob["sha256"]:
        raise ValueError(f"prequal derivation record {prefix}_sha256 mismatches {blob['path']}")
    if record.get(f"{prefix}_bytes") != blob["bytes"]:
        raise ValueError(f"prequal derivation record {prefix}_bytes mismatches {blob['path']}")


def _assemble_release_manifest(
    *,
    profile_name: str,
    contract_version: int,
    revision: int,
    blobs: list[dict[str, Any]],
    profile_entry: dict[str, Any],
    created_at: str | None,
) -> dict[str, Any]:
    manifest: dict[str, Any] = {
        "audience": "public",
        "blobs": sorted(blobs, key=lambda item: item["path"]),
        "kind": "release",
        "profiles": [profile_entry],
        "release_id": f"r1-bundled-{profile_name}-c{contract_version}-r{revision}",
        "release_kind": "bundled-default",
        "schema": 1,
        "sequence": revision,
        "stream_id": f"r1-bundled-{profile_name}",
        "trained_filters": [],
    }
    if created_at is not None:
        manifest["created_at"] = created_at
    return manifest


def _build_profile_entry(
    *,
    profile_name: str,
    contract_version: int,
    profile_doc: dict[str, Any],
    blobs_by_path: dict[str, dict[str, Any]],
    base_sha256: str,
    measurement_sha256: str,
    min_app_version: str,
    model_path: str,
    tokenizer_path: str,
    provenance_path: str,
    derivation: str,
    min_os_versions: dict[str, str],
    derived_from: str | None = None,
    derivation_recipe_sha256: str | None = None,
    derivation_record_sha256: str | None = None,
) -> dict[str, Any]:
    load_increment = int(
        _extract_value(
            profile_doc["engine_load_increment_bytes"],
            f"{profile_name}.engine_load_increment_bytes",
        )
    )
    entry: dict[str, Any] = {
        "basal_base_sha256": base_sha256,
        "basal_json_path": "basal.json",
        "calibration_path": "CALIBRATION.gguf.json",
        "chat_template_path": "chat_template.jinja",
        "derivation": derivation,
        "format": "gguf",
        "input_contract_sha256": compute_input_contract_sha256(
            contract_version, profile_name, profile_doc
        ),
        "ledger_load_increment": load_increment,
        "measurement_record_sha256": measurement_sha256,
        "min_app_version": min_app_version,
        "min_os_versions": min_os_versions,
        "model_path": model_path,
        "profile": profile_name,
        "provenance_path": provenance_path,
        "runtime": str(profile_doc["envelope"]["runtime"]),
        "runtime_envelope_sha256": compute_runtime_envelope_sha256(profile_name, profile_doc),
        "tokenizer_path": tokenizer_path,
    }
    if derived_from is not None:
        entry["derived_from"] = derived_from
    if derivation_recipe_sha256 is not None:
        entry["derivation_recipe_sha256"] = derivation_recipe_sha256
    if derivation_record_sha256 is not None:
        entry["derivation_record_sha256"] = derivation_record_sha256

    referenced_paths = [
        model_path,
        tokenizer_path,
        "basal.json",
        "chat_template.jinja",
        "CALIBRATION.gguf.json",
        provenance_path,
    ]
    referenced_blobs = [blobs_by_path[p] for p in referenced_paths]
    entry["tuple_sha256"] = compute_tuple_sha256(entry, referenced_blobs)
    return entry


def generate_bundled_manifests(
    *,
    contract_dir: Path,
    mac_model_dir: Path,
    ios_model_dir: Path,
    prequal_record_path: Path,
    measurement_report_path: Path,
    measurement_rel: str,
    out_dir: Path,
    revision: int = 1,
    min_app_version: str = DEFAULT_MIN_APP_VERSION,
    picot_release_tag: str | None = None,
    created_at: str | None = None,
) -> dict[str, Any]:
    if revision < 1 or revision > 9007199254740991:
        raise ValueError(f"revision must be in 1..9007199254740991, got {revision}")
    if not SEMVER_RE.match(min_app_version):
        raise ValueError(f"min_app_version must match X.Y.Z, got '{min_app_version}'")

    contract_version, profiles_doc, register_doc = load_contract_inputs(contract_dir)
    if profiles_doc.get("contract_version") != contract_version:
        raise ValueError(
            f"contract/profiles.yaml contract_version ({profiles_doc.get('contract_version')}) "
            f"mismatches contract/VERSION ({contract_version})"
        )
    base_entry = register_doc["entries"][0]
    base_sha256 = str(base_entry["sha256"])
    _, measurement_sha256 = sha256_file(measurement_report_path)

    mac_blobs_by_path = {
        name: _blob_entry(name, mac_model_dir / name) for name in MAC_REQUIRED_FILES
    }
    if mac_blobs_by_path["basal-omni-pico-Q8_0.gguf"]["sha256"] != base_sha256:
        raise ValueError("macOS model GGUF digest does not match contract/basal-register.json")
    mac_prof_doc = profiles_doc["profiles"]["macos-decision"]
    mac_cap_bytes = int(mac_prof_doc["model_artifact_mib"]) * MIB_BYTES
    if mac_blobs_by_path["basal-omni-pico-Q8_0.gguf"]["bytes"] > mac_cap_bytes:
        raise ValueError("macOS model GGUF exceeds model_artifact_mib cap")
    mac_prov = _build_macos_provenance(
        contract_version=contract_version,
        profile_doc=mac_prof_doc,
        base_entry=base_entry,
        blobs_by_path=mac_blobs_by_path,
        measurement_rel=measurement_rel,
        measurement_sha256=measurement_sha256,
    )
    mac_prov_bytes = canonical_json_bytes(mac_prov)
    mac_blobs_by_path["macos-decision.provenance.json"] = {
        "bytes": len(mac_prov_bytes),
        "path": "macos-decision.provenance.json",
        "sha256": sha256_bytes(mac_prov_bytes),
    }

    mac_profile = _build_profile_entry(
        profile_name="macos-decision",
        contract_version=contract_version,
        profile_doc=mac_prof_doc,
        blobs_by_path=mac_blobs_by_path,
        base_sha256=base_sha256,
        measurement_sha256=measurement_sha256,
        min_app_version=min_app_version,
        model_path="basal-omni-pico-Q8_0.gguf",
        tokenizer_path="tokenizer.json",
        provenance_path="macos-decision.provenance.json",
        derivation="none",
        min_os_versions={"macos": "26.0"},
    )
    mac_tuple_sha256 = mac_profile["tuple_sha256"]
    mac_manifest = _assemble_release_manifest(
        profile_name="macos-decision",
        contract_version=contract_version,
        revision=revision,
        blobs=list(mac_blobs_by_path.values()),
        profile_entry=mac_profile,
        created_at=created_at,
    )
    mac_manifest_bytes = canonical_json_bytes(mac_manifest) + b"\n"

    ios_blobs_by_path = {
        name: _blob_entry(name, ios_model_dir / name) for name in IOS_REQUIRED_FILES
    }
    ios_prof_doc = profiles_doc["profiles"]["ios-decision"]
    ios_cap_bytes = int(ios_prof_doc["model_artifact_mib"]) * MIB_BYTES
    if ios_blobs_by_path["pico-t-Q8_0.gguf"]["bytes"] > ios_cap_bytes:
        raise ValueError("iOS model GGUF exceeds model_artifact_mib cap")
    expected_ios_model_sha = ios_prof_doc.get("model", {}).get("sha256")
    if expected_ios_model_sha and ios_blobs_by_path["pico-t-Q8_0.gguf"]["sha256"] != expected_ios_model_sha:
        raise ValueError(
            "iOS model GGUF digest does not match contract/profiles.yaml ios-decision.model.sha256"
        )
    prequal_record = json.loads(prequal_record_path.read_text(encoding="utf-8"))
    final_record, final_record_bytes, final_record_sha256 = _finalize_derivation_record(
        prequal_record,
        mac_tuple_sha256=mac_tuple_sha256,
        base_sha256=base_sha256,
        mac_blobs=mac_blobs_by_path,
        ios_blobs=ios_blobs_by_path,
    )
    expected_picot_prefix = f"picot-{base_entry['revision'][:8]}-{final_record['recipe_sha256'][:12]}-r"
    resolved_picot_tag = picot_release_tag or f"{expected_picot_prefix}1"
    if not resolved_picot_tag.startswith(expected_picot_prefix):
        raise ValueError(
            f"picot_release_tag '{resolved_picot_tag}' must start with '{expected_picot_prefix}'"
        )

    ios_prov = _build_ios_provenance(
        contract_version=contract_version,
        profile_doc=ios_prof_doc,
        base_entry=base_entry,
        blobs_by_path=ios_blobs_by_path,
        mac_tuple_sha256=mac_tuple_sha256,
        derivation_record=final_record,
        derivation_record_sha256=final_record_sha256,
        picot_release_tag=resolved_picot_tag,
        measurement_rel=measurement_rel,
        measurement_sha256=measurement_sha256,
    )
    ios_prov_bytes = canonical_json_bytes(ios_prov)
    ios_blobs_by_path["ios-decision.provenance.json"] = {
        "bytes": len(ios_prov_bytes),
        "path": "ios-decision.provenance.json",
        "sha256": sha256_bytes(ios_prov_bytes),
    }

    ios_profile = _build_profile_entry(
        profile_name="ios-decision",
        contract_version=contract_version,
        profile_doc=ios_prof_doc,
        blobs_by_path=ios_blobs_by_path,
        base_sha256=base_sha256,
        measurement_sha256=measurement_sha256,
        min_app_version=min_app_version,
        model_path="pico-t-Q8_0.gguf",
        tokenizer_path="pico-t-tokenizer.json",
        provenance_path="ios-decision.provenance.json",
        derivation="trim",
        min_os_versions={"ios": "26.0", "ipados": "26.0"},
        derived_from=mac_tuple_sha256,
        derivation_recipe_sha256=str(final_record["recipe_sha256"]),
        derivation_record_sha256=final_record_sha256,
    )
    ios_manifest = _assemble_release_manifest(
        profile_name="ios-decision",
        contract_version=contract_version,
        revision=revision,
        blobs=list(ios_blobs_by_path.values()),
        profile_entry=ios_profile,
        created_at=created_at,
    )
    ios_manifest_bytes = canonical_json_bytes(ios_manifest) + b"\n"

    out_dir.mkdir(parents=True, exist_ok=True)
    outputs: list[tuple[str, bytes]] = [
        ("macos-decision.provenance.json", mac_prov_bytes),
        ("macos-decision.release.json", mac_manifest_bytes),
        ("pico-t-derivation-record.json", final_record_bytes),
        ("ios-decision.provenance.json", ios_prov_bytes),
        ("ios-decision.release.json", ios_manifest_bytes),
    ]
    asset_digests: dict[str, dict[str, Any]] = {}
    for filename, payload in outputs:
        dest = out_dir / filename
        dest.write_bytes(payload)
        asset_digests[filename] = {
            "bytes": len(payload),
            "sha256": sha256_bytes(payload),
        }

    return {
        "assets": asset_digests,
        "contract_version": contract_version,
        "derivation_record_sha256": final_record_sha256,
        "ios_tuple_sha256": ios_profile["tuple_sha256"],
        "macos_tuple_sha256": mac_tuple_sha256,
        "release_tag": f"bundled-manifests-r1-c{contract_version}-r{revision}",
    }


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--contract-dir", type=Path, default=Path("contract"))
    parser.add_argument("--mac-model-dir", type=Path, required=True)
    parser.add_argument("--ios-model-dir", type=Path, required=True)
    parser.add_argument("--prequal-record", type=Path, required=True)
    parser.add_argument(
        "--measurement-report",
        type=Path,
        default=Path("docs/measurements/2026-12-29-decision-runtime-qualification/report.json"),
    )
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--revision", type=int, default=1)
    parser.add_argument("--min-app-version", default=DEFAULT_MIN_APP_VERSION)
    parser.add_argument("--picot-release-tag", default=None)
    parser.add_argument("--created-at", default=None)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    report_path = args.measurement_report
    try:
        measurement_rel = report_path.resolve().relative_to(Path.cwd().resolve()).as_posix()
    except ValueError:
        measurement_rel = report_path.as_posix()
    summary = generate_bundled_manifests(
        contract_dir=args.contract_dir,
        mac_model_dir=args.mac_model_dir,
        ios_model_dir=args.ios_model_dir,
        prequal_record_path=args.prequal_record,
        measurement_report_path=report_path,
        measurement_rel=measurement_rel,
        out_dir=args.out_dir,
        revision=args.revision,
        min_app_version=args.min_app_version,
        picot_release_tag=args.picot_release_tag,
        created_at=args.created_at,
    )
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
