"""TOK-01 tokenizer digest binding and 3-way parity verifier (068, B1-B5, A1-A2)."""

from __future__ import annotations

import importlib
import json
import subprocess
import tempfile
import unicodedata
from collections.abc import Callable
from pathlib import Path
from typing import Any

from .fetch_model import STOCK_PICO_SPEC, sha256_file
from .tok01_fixtures import (
    FORMAT2_CODES,
    REQUIRED_FIXTURE_CLASSES,
    TEMPLATE_SPECIAL_NAMES,
    build_synthetic_fixture_tokenizer,
    build_tok01_corpus_prompts,
    render_format2_prompt,
)

_PROBE_PROMPT = render_format2_prompt(
    state="Hello",
    question="Test?",
    options=["Yes", "No"],
    lang="en",
    special_names=TEMPLATE_SPECIAL_NAMES,
)


def _load_hf_tokenizer(tokenizer_json_path: Path) -> Any:
    try:
        tokenizers_mod = importlib.import_module("tokenizers")
    except ImportError as exc:
        raise RuntimeError(
            "TOK-01: Python 'tokenizers' library is required for Hugging Face parity checks"
        ) from exc
    return tokenizers_mod.Tokenizer.from_file(str(tokenizer_json_path))


def _hf_encode(hf_tok: Any, text: str) -> list[int]:
    return list(hf_tok.encode(text, add_special_tokens=False).ids)


def _hf_option_code_ids(hf_tok: Any) -> tuple[list[int], list[str]]:
    base_ids = _hf_encode(hf_tok, _PROBE_PROMPT)
    code_ids: list[int] = []
    seen: set[int] = set()
    errors: list[str] = []
    for code in FORMAT2_CODES:
        full_ids = _hf_encode(hf_tok, _PROBE_PROMPT + code)
        if len(full_ids) != len(base_ids) + 1 or full_ids[: len(base_ids)] != base_ids:
            errors.append(
                f"TOK-01 (B4): option code '{code}' is not a single token at answer position"
            )
            continue
        cid = full_ids[-1]
        if cid in seen:
            errors.append(f"TOK-01 (B4): option code '{code}' shares duplicate token ID {cid}")
            continue
        seen.add(cid)
        code_ids.append(cid)
    return code_ids, errors


def write_tok01_parity_fixtures(repo_root: Path, pico_dir: Path) -> dict[str, Any]:
    """Generate contract/tok01-parity/{fixture-tokenizer.json,corpus.jsonl,manifest.json}."""
    pico_tok_path = pico_dir / "tokenizer.json"
    if not pico_tok_path.is_file():
        raise RuntimeError(f"TOK-01: missing stock pico tokenizer.json at '{pico_tok_path}'")

    pico_meta = json.loads(
        (repo_root / "contract" / "basal-format2" / "pico-tokenizer-metadata.json").read_text(
            encoding="utf-8"
        )
    )
    pico_specials = tuple(pico_meta["special_names"])

    parity_dir = repo_root / "contract" / "tok01-parity"
    parity_dir.mkdir(parents=True, exist_ok=True)

    fixture_tok_obj = build_synthetic_fixture_tokenizer()
    fixture_tok_text = json.dumps(fixture_tok_obj, ensure_ascii=False, separators=(",", ":")) + "\n"
    fixture_tok_path = parity_dir / "fixture-tokenizer.json"
    fixture_tok_path.write_text(fixture_tok_text, encoding="utf-8")

    hf_fixture = _load_hf_tokenizer(fixture_tok_path)
    hf_pico = _load_hf_tokenizer(pico_tok_path)

    fixture_code_ids, fix_code_errs = _hf_option_code_ids(hf_fixture)
    if fix_code_errs:
        raise RuntimeError("; ".join(fix_code_errs))
    pico_code_ids, pico_code_errs = _hf_option_code_ids(hf_pico)
    if pico_code_errs:
        raise RuntimeError("; ".join(pico_code_errs))
    if pico_code_ids != pico_meta["code_ids"]:
        raise RuntimeError("TOK-01: stock pico option code IDs mismatch pico-tokenizer-metadata.json")

    rows = build_tok01_corpus_prompts(pico_specials)
    for row in rows:
        row["fixture_hf_input_ids"] = _hf_encode(hf_fixture, row["prompt"])
        row["pico_hf_input_ids"] = _hf_encode(hf_pico, row["prompt"])

    corpus_text = (
        "\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows) + "\n"
    )
    corpus_path = parity_dir / "corpus.jsonl"
    corpus_path.write_text(corpus_text, encoding="utf-8")

    pico_bytes, pico_sha = sha256_file(pico_tok_path)
    fixture_bytes, fixture_sha = sha256_file(fixture_tok_path)
    corpus_bytes, corpus_sha = sha256_file(corpus_path)

    manifest = {
        "schema": 1,
        "contract_version": int(
            (repo_root / "contract" / "VERSION").read_text(encoding="utf-8").strip()
        ),
        "required_fixture_classes": sorted(REQUIRED_FIXTURE_CLASSES),
        "dec01_golden_file": "../basal-format2/pico-golden-prompts.jsonl",
        "corpus_file": "corpus.jsonl",
        "corpus_bytes": corpus_bytes,
        "corpus_sha256": corpus_sha,
        "case_count": len(rows),
        "fixture_tokenizer": {
            "file": "fixture-tokenizer.json",
            "bytes": fixture_bytes,
            "sha256": fixture_sha,
            "code_ids": fixture_code_ids,
        },
        "shipped_tokenizers": [
            {
                "id": STOCK_PICO_SPEC.model_id,
                "filename": "tokenizer.json",
                "bytes": pico_bytes,
                "sha256": pico_sha,
                "normalizer": "NFC",
            }
        ],
    }
    (parity_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return {
        "case_count": len(rows),
        "fixture_sha256": fixture_sha,
    }


def mutate_tokenizer_vocab_entry(tok_obj: dict[str, Any]) -> dict[str, Any]:
    """Seeded B2 mutation 1: change one vocabulary entry string."""
    mutated = json.loads(json.dumps(tok_obj))
    vocab: dict[str, int] = mutated["model"]["vocab"]
    target = "State" if "State" in vocab else next(iter(vocab))
    old_id = vocab.pop(target)
    vocab[target + "_MUTATED"] = old_id
    return mutated


def mutate_tokenizer_id(tok_obj: dict[str, Any]) -> dict[str, Any]:
    """Seeded B2 mutation 2: change one vocabulary token ID."""
    mutated = json.loads(json.dumps(tok_obj))
    vocab: dict[str, int] = mutated["model"]["vocab"]
    target = "A" if "A" in vocab else next(iter(vocab))
    vocab[target] = max(vocab.values()) + 100
    return mutated


def _run_batch_cli(
    base_cmd: list[str],
    prompts: list[str],
    label: str,
) -> tuple[dict[str, Any] | None, str | None]:
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8") as tf:
        json.dump(prompts, tf, ensure_ascii=False)
        input_path = Path(tf.name)
    try:
        proc = subprocess.run(
            [*base_cmd, "--input", str(input_path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            return None, proc.stderr.strip() or f"{label} exited {proc.returncode}"
        return json.loads(proc.stdout), None
    finally:
        input_path.unlink(missing_ok=True)


def _run_swift_tokenize_batch(
    decisions_bin: Path,
    tokenizer_path: Path,
    prompts: list[str],
    *,
    expected_sha256: str | None = None,
    expected_bytes: int | None = None,
    check_option_codes: bool = False,
) -> tuple[dict[str, Any] | None, str | None]:
    cmd = [str(decisions_bin), "tokenize-swift", "--tokenizer", str(tokenizer_path)]
    if expected_sha256 is not None:
        cmd.extend(["--expected-sha256", expected_sha256])
    if expected_bytes is not None:
        cmd.extend(["--expected-bytes", str(expected_bytes)])
    if check_option_codes:
        cmd.append("--check-option-codes")
    return _run_batch_cli(cmd, prompts, "decisions tokenize-swift")


def _run_reference_tokenize_batch(
    reference_bin: Path,
    gguf_path: Path,
    prompts: list[str],
    *,
    normalize_nfc: bool,
) -> tuple[list[list[int]] | None, str | None]:
    cmd = [str(reference_bin), "tokenize-batch", "--model", str(gguf_path)]
    if normalize_nfc:
        cmd.append("--normalize-nfc")
    out, err = _run_batch_cli(cmd, prompts, "decisions-reference")
    return (out["batch"], None) if out is not None else (None, err)


def _check_b2_mutations(
    tok_obj: dict[str, Any],
    side: str,
    check_passes: Callable[[Path], bool],
) -> list[str]:
    """Verify both vocab-entry and token-ID mutations fail parity on `side` (B2)."""
    errors: list[str] = []
    for label, mutated_obj in (
        ("vocab-entry", mutate_tokenizer_vocab_entry(tok_obj)),
        ("token-id", mutate_tokenizer_id(tok_obj)),
    ):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8") as tf:
            json.dump(mutated_obj, tf, ensure_ascii=False)
            tmp_path = Path(tf.name)
        try:
            if check_passes(tmp_path):
                errors.append(
                    f"TOK-01 (B2): {side} parity unexpectedly passed after {label} mutation"
                )
        finally:
            tmp_path.unlink(missing_ok=True)
    return errors


def _check_python_b2_mutations(
    tok_obj: dict[str, Any],
    prompts: list[str],
    expected_ids: list[list[int]],
) -> list[str]:
    def passes(path: Path) -> bool:
        try:
            tok = _load_hf_tokenizer(path)
            return [_hf_encode(tok, p) for p in prompts] == expected_ids
        except Exception:
            return False

    return _check_b2_mutations(tok_obj, "Python HF", passes)


def _check_swift_b2_mutations(
    decisions_bin: Path,
    tok_obj: dict[str, Any],
    prompts: list[str],
    expected_ids: list[list[int]],
) -> list[str]:
    def passes(path: Path) -> bool:
        out, err = _run_swift_tokenize_batch(decisions_bin, path, prompts)
        return err is None and out is not None and out.get("batch") == expected_ids

    return _check_b2_mutations(tok_obj, "Swift", passes)


def _validate_corpus_and_manifest(
    repo_root: Path,
) -> tuple[dict[str, Any] | None, list[dict[str, Any]], list[str]]:
    parity_dir = repo_root / "contract" / "tok01-parity"
    manifest_path = parity_dir / "manifest.json"
    if not manifest_path.is_file():
        return None, [], ["TOK-01: missing contract/tok01-parity/manifest.json"]
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return None, [], [f"TOK-01: invalid contract/tok01-parity/manifest.json: {exc}"]

    errors: list[str] = []
    corpus_path = parity_dir / str(manifest.get("corpus_file") or "")
    fix_info = manifest.get("fixture_tokenizer") or {}
    fixture_tok_path = parity_dir / str(fix_info.get("file") or "")
    golden_path = (parity_dir / str(manifest.get("dec01_golden_file") or "")).resolve()

    if not corpus_path.is_file():
        errors.append(f"TOK-01: missing corpus file '{corpus_path.name}'")
    if not fixture_tok_path.is_file():
        errors.append(f"TOK-01: missing fixture tokenizer '{fixture_tok_path.name}'")
    if not golden_path.is_file():
        errors.append("TOK-01 (A2): missing linked DEC-01 golden prompts file")
    if errors:
        return manifest, [], errors

    c_bytes, c_sha = sha256_file(corpus_path)
    if c_bytes != manifest.get("corpus_bytes") or c_sha != manifest.get("corpus_sha256"):
        errors.append("TOK-01: corpus.jsonl bytes/sha256 mismatch manifest.json")
    f_bytes, f_sha = sha256_file(fixture_tok_path)
    if f_bytes != fix_info.get("bytes") or f_sha != fix_info.get("sha256"):
        errors.append("TOK-01: fixture-tokenizer.json bytes/sha256 mismatch manifest.json")

    rows = [
        json.loads(line)
        for line in corpus_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if len(rows) != manifest.get("case_count"):
        errors.append(
            f"TOK-01: corpus case_count mismatch (expected {manifest.get('case_count')}, got {len(rows)})"
        )

    present_classes = {r.get("fixture_class") for r in rows}
    golden_rows = [
        json.loads(line)
        for line in golden_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    golden_prompt_count = sum(
        len(g.get("prompts", [])) for g in golden_rows if isinstance(g.get("prompts"), list)
    )
    if golden_prompt_count > 0:
        present_classes.add("dec01-golden")
    missing_classes = sorted(REQUIRED_FIXTURE_CLASSES - present_classes)
    if missing_classes:
        errors.append(
            "TOK-01 (A2): parity corpus missing required gate-catalog fixture classes: "
            + ", ".join(missing_classes)
        )

    for row in rows:
        if row.get("fixture_class") == "special-tokens":
            raw_state = str(row.get("state") or "")
            prompt = str(row.get("prompt") or "")
            if not any(tok in raw_state for tok in TEMPLATE_SPECIAL_NAMES):
                errors.append(
                    f"TOK-01 (A2): special-tokens case '{row.get('id')}' state must contain "
                    "a special-token string"
                )
            if "\u200b" not in prompt:
                errors.append(
                    f"TOK-01 (A2): special-tokens case '{row.get('id')}' missing ZWSP neutralization"
                )
        if row.get("fixture_class") == "polish-nfd":
            state = str(row.get("state") or "")
            if unicodedata.normalize("NFC", state) == state:
                errors.append(
                    f"TOK-01 (A2): polish-nfd case '{row.get('id')}' must contain NFD marks"
                )
    return manifest, rows, errors


def describe_parity_scope(
    *,
    model_dir: Path | None = None,
    decisions_bin: Path | None = None,
    decisions_reference_bin: Path | None = None,
    corpus_only: bool = False,
) -> str:
    """Return an honest label naming executed and skipped TOK-01 legs (never claims full when legs skip)."""
    if corpus_only:
        return (
            "check-tokenizer-parity (corpus-only; "
            "hf=SKIPPED, swift=SKIPPED, shipped-pico=SKIPPED, llama-tokenize=SKIPPED)"
        )
    if model_dir is not None and decisions_bin is not None and decisions_reference_bin is not None:
        return "check-tokenizer-parity (full-3way-shipped+fixture: hf+swift+llama_tokenize)"
    executed = ["fixture-hf"]
    skipped: list[str] = []
    if decisions_bin is not None:
        executed.append("fixture-swift")
    else:
        skipped.append("swift=SKIPPED(no --decisions-bin)")
    if model_dir is not None:
        executed.append("shipped-pico-hf")
        if decisions_bin is not None:
            executed.append("shipped-pico-swift")
        if decisions_reference_bin is not None:
            executed.append("llama-tokenize")
        else:
            skipped.append("llama-tokenize=SKIPPED(no --decisions-reference-bin)")
    else:
        skipped.append("shipped-pico=SKIPPED(no MODEL_DIR)")
        skipped.append("llama-tokenize=SKIPPED(no MODEL_DIR)")
    return f"check-tokenizer-parity ({'+'.join(executed)}; {', '.join(skipped)})"


def check_tokenizer_parity(
    repo_root: Path,
    *,
    model_dir: Path | None = None,
    decisions_bin: Path | None = None,
    decisions_reference_bin: Path | None = None,
    corpus_only: bool = False,
    require_shipped_3way: bool = False,
) -> list[str]:
    """Run TOK-01 parity verification. Fails closed if HF 'tokenizers' is absent unless corpus_only."""
    if require_shipped_3way:
        missing: list[str] = []
        if corpus_only:
            missing.append("incompatible --corpus-only")
        if model_dir is None:
            missing.append("--model-dir")
        if decisions_bin is None:
            missing.append("--decisions-bin")
        if decisions_reference_bin is None:
            missing.append("--decisions-reference-bin")
        if missing:
            return [
                "TOK-01 (--require-shipped-3way): refusing partial run; missing "
                + ", ".join(missing)
            ]

    manifest, rows, errors = _validate_corpus_and_manifest(repo_root)
    if errors or manifest is None:
        return errors
    if corpus_only:
        return []

    parity_dir = repo_root / "contract" / "tok01-parity"
    fix_info = manifest["fixture_tokenizer"]
    fixture_tok_path = parity_dir / fix_info["file"]
    fixture_tok_obj = json.loads(fixture_tok_path.read_text(encoding="utf-8"))
    prompts = [str(r["prompt"]) for r in rows]
    expected_fixture_ids = [list(r["fixture_hf_input_ids"]) for r in rows]

    try:
        hf_fixture = _load_hf_tokenizer(fixture_tok_path)
    except RuntimeError as exc:
        return [str(exc)]

    if [_hf_encode(hf_fixture, p) for p in prompts] != expected_fixture_ids:
        errors.append("TOK-01 (B1): Python HF fixture-tokenizer IDs differ from corpus.jsonl")
    code_ids, code_errs = _hf_option_code_ids(hf_fixture)
    errors.extend(code_errs)
    if code_ids != fix_info.get("code_ids"):
        errors.append("TOK-01 (B4): fixture-tokenizer 255 option code IDs mismatch manifest")
    errors.extend(_check_python_b2_mutations(fixture_tok_obj, prompts, expected_fixture_ids))

    if decisions_bin is not None:
        sw_out, sw_err = _run_swift_tokenize_batch(
            decisions_bin,
            fixture_tok_path,
            prompts,
            expected_sha256=str(fix_info["sha256"]),
            expected_bytes=int(fix_info["bytes"]),
            check_option_codes=True,
        )
        if sw_err is not None or sw_out is None:
            errors.append(f"TOK-01 (B1): Swift fixture tokenization failed: {sw_err}")
        else:
            if sw_out.get("batch") != expected_fixture_ids:
                errors.append("TOK-01 (B1): Swift BPE fixture IDs differ from HF corpus.jsonl")
            if sw_out.get("code_ids") != fix_info.get("code_ids"):
                errors.append("TOK-01 (B4): Swift BPE fixture 255 option codes differ from HF")
        errors.extend(
            _check_swift_b2_mutations(decisions_bin, fixture_tok_obj, prompts, expected_fixture_ids)
        )

    if model_dir is not None:
        errors.extend(
            _check_shipped_model_parity(
                repo_root=repo_root,
                manifest=manifest,
                corpus_rows=rows,
                model_dir=model_dir,
                decisions_bin=decisions_bin,
                decisions_reference_bin=decisions_reference_bin,
            )
        )
    return errors


def check_derived_tokenizer_parity(
    repo_root: Path,
    *,
    derived_dir: Path,
    derived_gguf: Path,
    decisions_bin: Path,
    decisions_reference_bin: Path,
) -> list[str]:
    """Run full 3-way TOK-01 parity (Python HF + Swift BPE + Metal-free llama_tokenize) on a derived pico-t tuple (071, B5)."""
    manifest, rows, errors = _validate_corpus_and_manifest(repo_root)
    if errors or manifest is None:
        return errors

    tok_path = derived_dir / "tokenizer.json"
    if not tok_path.is_file():
        return [f"TOK-01 (071): missing derived tokenizer.json at '{tok_path}'"]
    if not derived_gguf.is_file():
        return [f"TOK-01 (071): missing derived GGUF at '{derived_gguf}'"]

    golden_path = repo_root / "contract" / "basal-format2" / "pico-golden-prompts.jsonl"
    golden_rows = [
        json.loads(line)
        for line in golden_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    all_prompts: list[str] = []
    for g in golden_rows:
        for p in g["prompts"]:
            all_prompts.append(str(p["prompt"]))
    for row in rows:
        all_prompts.append(str(row["prompt"]))

    try:
        hf_tok = _load_hf_tokenizer(tok_path)
    except RuntimeError as exc:
        return [str(exc)]

    hf_ids = [_hf_encode(hf_tok, p) for p in all_prompts]
    hf_code_ids, hf_code_errs = _hf_option_code_ids(hf_tok)
    errors.extend(hf_code_errs)

    tok_bytes, tok_sha = sha256_file(tok_path)
    sw_out, sw_err = _run_swift_tokenize_batch(
        decisions_bin,
        tok_path,
        all_prompts,
        expected_sha256=tok_sha,
        expected_bytes=tok_bytes,
        check_option_codes=True,
    )
    if sw_err is not None or sw_out is None:
        errors.append(f"TOK-01 (071 B5): Swift derived tokenization failed: {sw_err}")
    else:
        if sw_out.get("batch") != hf_ids:
            errors.append("TOK-01 (071 B5): Swift BPE derived IDs mismatch Python HF")
        if sw_out.get("code_ids") != hf_code_ids:
            errors.append("TOK-01 (071 B5): Swift BPE derived 255 option codes mismatch Python HF")

    ref_inputs = [*all_prompts, _PROBE_PROMPT, *(_PROBE_PROMPT + c for c in FORMAT2_CODES)]
    ref_batch, ref_err = _run_reference_tokenize_batch(
        decisions_reference_bin,
        derived_gguf,
        ref_inputs,
        normalize_nfc=True,
    )
    if ref_err is not None or ref_batch is None:
        errors.append(f"TOK-01 (071 B5): decisions-reference llama_tokenize failed: {ref_err}")
    else:
        if ref_batch[: len(all_prompts)] != hf_ids:
            errors.append("TOK-01 (071 B5): llama_tokenize derived IDs mismatch Python HF")
        base_probe = ref_batch[len(all_prompts)]
        ref_code_ids: list[int] = []
        for idx, code in enumerate(FORMAT2_CODES):
            full = ref_batch[len(all_prompts) + 1 + idx]
            if len(full) != len(base_probe) + 1 or full[: len(base_probe)] != base_probe:
                errors.append(f"TOK-01 (071 B5): derived option code '{code}' is not 1 token")
            else:
                ref_code_ids.append(full[-1])
        if ref_code_ids != hf_code_ids:
            errors.append("TOK-01 (071 B5): llama_tokenize derived option codes mismatch Python HF")
    return errors


def _check_shipped_model_parity(
    *,
    repo_root: Path,
    manifest: dict[str, Any],
    corpus_rows: list[dict[str, Any]],
    model_dir: Path,
    decisions_bin: Path | None,
    decisions_reference_bin: Path | None,
) -> list[str]:
    errors: list[str] = []
    shipped = manifest["shipped_tokenizers"][0]
    tok_path = model_dir / shipped["filename"]
    if not tok_path.is_file():
        return [f"TOK-01: missing shipped tokenizer at '{tok_path}'"]

    obs_bytes, obs_sha = sha256_file(tok_path)
    if obs_bytes != shipped["bytes"] or obs_sha != shipped["sha256"]:
        return [
            f"TOK-01 (B3/B5): shipped tokenizer digest mismatch for '{tok_path.name}' "
            f"(expected {shipped['bytes']} B / {shipped['sha256']}, got {obs_bytes} B / {obs_sha})"
        ]

    golden_path = repo_root / "contract" / "basal-format2" / "pico-golden-prompts.jsonl"
    golden_rows = [
        json.loads(line)
        for line in golden_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    all_prompts: list[str] = []
    expected_pico_ids: list[list[int]] = []
    for g in golden_rows:
        for p in g["prompts"]:
            all_prompts.append(str(p["prompt"]))
            expected_pico_ids.append(list(p["input_ids"]))
    for row in corpus_rows:
        all_prompts.append(str(row["prompt"]))
        expected_pico_ids.append(list(row["pico_hf_input_ids"]))

    pico_meta = json.loads(
        (repo_root / "contract" / "basal-format2" / "pico-tokenizer-metadata.json").read_text(
            encoding="utf-8"
        )
    )
    expected_code_ids = list(pico_meta["code_ids"])

    try:
        hf_pico = _load_hf_tokenizer(tok_path)
    except RuntimeError as exc:
        return [str(exc)]

    if [_hf_encode(hf_pico, p) for p in all_prompts] != expected_pico_ids:
        errors.append("TOK-01 (B1): live Python HF pico token IDs mismatch committed vectors")
    hf_codes, hf_code_errs = _hf_option_code_ids(hf_pico)
    errors.extend(hf_code_errs)
    if hf_codes != expected_code_ids:
        errors.append("TOK-01 (B4): live Python HF pico option code IDs mismatch metadata")
    pico_tok_obj = json.loads(tok_path.read_text(encoding="utf-8"))
    errors.extend(_check_python_b2_mutations(pico_tok_obj, all_prompts[:2], expected_pico_ids[:2]))

    if decisions_bin is not None:
        sw_out, sw_err = _run_swift_tokenize_batch(
            decisions_bin,
            tok_path,
            all_prompts,
            expected_sha256=str(shipped["sha256"]),
            expected_bytes=int(shipped["bytes"]),
            check_option_codes=True,
        )
        if sw_err is not None or sw_out is None:
            errors.append(f"TOK-01 (B1): Swift BPE pico tokenization failed: {sw_err}")
        else:
            if sw_out.get("batch") != expected_pico_ids:
                errors.append("TOK-01 (B1): Swift BPE pico token IDs mismatch HF Python")
            if sw_out.get("code_ids") != expected_code_ids:
                errors.append("TOK-01 (B4): Swift BPE pico option codes mismatch HF Python")
        errors.extend(
            _check_swift_b2_mutations(
                decisions_bin, pico_tok_obj, all_prompts[:2], expected_pico_ids[:2]
            )
        )

    if decisions_reference_bin is not None:
        gguf_path = model_dir / STOCK_PICO_SPEC.gguf_filename
        if not gguf_path.is_file():
            errors.append(f"TOK-01: missing GGUF file at '{gguf_path}'")
        else:
            ref_inputs = [*all_prompts, _PROBE_PROMPT, *(_PROBE_PROMPT + c for c in FORMAT2_CODES)]
            ref_batch, ref_err = _run_reference_tokenize_batch(
                decisions_reference_bin,
                gguf_path,
                ref_inputs,
                normalize_nfc=shipped.get("normalizer") == "NFC",
            )
            if ref_err is not None or ref_batch is None:
                errors.append(f"TOK-01 (B1): decisions-reference llama_tokenize failed: {ref_err}")
            else:
                if ref_batch[: len(all_prompts)] != expected_pico_ids:
                    errors.append(
                        "TOK-01 (B1): decisions-reference llama_tokenize IDs mismatch HF Python"
                    )
                base_probe = ref_batch[len(all_prompts)]
                ref_code_ids: list[int] = []
                for idx, code in enumerate(FORMAT2_CODES):
                    full = ref_batch[len(all_prompts) + 1 + idx]
                    if len(full) != len(base_probe) + 1 or full[: len(base_probe)] != base_probe:
                        errors.append(
                            f"TOK-01 (B4): llama_tokenize option code '{code}' is not 1 token"
                        )
                    else:
                        ref_code_ids.append(full[-1])
                if ref_code_ids != expected_code_ids:
                    errors.append(
                        "TOK-01 (B4): llama_tokenize 255 option code IDs mismatch HF Python"
                    )
    return errors
