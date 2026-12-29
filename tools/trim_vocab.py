#!/usr/bin/env python3
"""Deterministic, corpus-free, BPE-merge-closed EN/PL vocabulary trim for pico-t (071, ADR-0064).

Implements section 8.10 of the architecture without training or external corpora:
- Keeps all 256 GPT-2 byte tokens, all control/user-defined tokens, and all 255 format-2 codes.
- Reserves a deterministic Polish-diacritic EN/PL quota (ADR-0053) closed under BPE merges,
  preventing foreign-language diacritics from crowding out EN/PL ASCII subwords.
- Fills the remaining token budget (40,000 for pico-t) in merge-rank order with EN/PL ASCII/Latin
  subwords and parent BPE merge closure, slicing `token_embd.weight` byte-exactly (Q8_0/F32/F16).
- Runs a deterministic quota sweep checked locally against 33.7 EN+PL prompt fit, Polish token
  inflation, and Polish UTF-8 byte-fallback. Under Option A (2026-12-19), never falls back
  automatically to global-rank pico-t: if no sweep point passes, writes the full sweep table
  and exits with code 3.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from lib.fetch_model import sha256_file
from lib.gguf_rw import (
    GGUF_TYPE_ARRAY,
    GGUF_TYPE_INT32,
    GGUF_TYPE_STRING,
    GGUFFile,
    GGUFKVEntry,
    read_gguf,
    write_trimmed_gguf,
)
from lib.tok01_fixtures import FORMAT2_CODES, gpt2_bytes_to_unicode
from lib.trim_sweep import evaluate_quota_sweep

RECIPE_VERSION = "en-pl-balanced-merge-closed-v1"
ALPHABET_POLICY = "en-pl-latin-strict-adr-0053"
DEFAULT_TARGET_TOKENS = 40_000
DEFAULT_QUOTA_SWEEP = (4_000, 6_000, 8_000, 10_000)
DEFAULT_MAX_ARTIFACT_BYTES = 572 * 1_048_576
DEFAULT_N_CTX = 1_024
DEFAULT_MAX_POST_TOKENS = 600
DEFAULT_MAX_EMPTY_STATE_TOKENS = 424
DEFAULT_MAX_PL_INFLATION = 1.25
DEFAULT_MAX_PL_BYTE_FALLBACK = 0.01
STOP_EXIT_CODE = 3

PL_DIACRITICS = frozenset("ąćęłńóśźżĄĆĘŁŃÓŚŹŻ")
EN_PL_LETTERS = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") | PL_DIACRITICS
ASCII_DIGITS = frozenset("0123456789")
EMOJI_RE = re.compile(
    "[\U0001F000-\U0001FAFF\u2600-\u27BF\u2B00-\u2BFF\uFE0F\u200D\U0001F1E6-\U0001F1FF]"
)

FORBIDDEN_TRAINING_KEYS = frozenset(
    {
        "dataset",
        "dataset_path",
        "dataset_sha256",
        "training_dataset",
        "training_dataset_path",
        "training_dataset_sha256",
        "training_data",
        "gold_answer",
        "gold_answers",
        "gold_labels",
        "labels",
        "labels_path",
    }
)

BYTE_ENCODER = gpt2_bytes_to_unicode()
BYTE_DECODER = {ch: code for code, ch in BYTE_ENCODER.items()}


@dataclass(frozen=True)
class VocabIndex:
    """Indexed source GGUF tokenizer vocabulary and merge tree."""

    tokens: tuple[str, ...]
    types: tuple[int, ...]
    merges: tuple[str, ...]
    index_of: dict[str, int]
    produced_rank: dict[str, int]
    merge_parts: dict[str, tuple[str, str]]
    byte_tokens: frozenset[str]
    special_tokens: frozenset[str]
    option_code_tokens: frozenset[str]
    always_kept: frozenset[str]
    pl_candidates: tuple[tuple[int, str], ...]
    ascii_candidates: tuple[tuple[int, str], ...]


@dataclass(frozen=True)
class TrimSelection:
    """Exact deterministic token/merge subset selected for one Polish quota."""

    polish_quota: int
    kept_ids: tuple[int, ...]
    new_tokens: tuple[str, ...]
    new_types: tuple[int, ...]
    new_merges: tuple[str, ...]
    cutoff_merge_rank: int
    polish_diacritic_tokens_kept: int
    ascii_tokens_kept: int
    fits_target: bool


def canonical_json_str(obj: Any) -> str:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def canonical_sha256(obj: Any) -> str:
    return hashlib.sha256(canonical_json_str(obj).encode("utf-8")).hexdigest()


def decode_gpt2_piece(piece: str) -> str | None:
    try:
        raw = bytes(BYTE_DECODER[ch] for ch in piece)
    except KeyError:
        return None
    try:
        decoded = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None
    return decoded if decoded else None


def is_en_pl_only(decoded: str) -> bool:
    for ch in decoded:
        if ch.isspace() or ch in ASCII_DIGITS or EMOJI_RE.match(ch):
            continue
        cat = unicodedata.category(ch)
        if cat.startswith(("P", "S")):
            continue
        if ch in EN_PL_LETTERS:
            continue
        return False
    return True


def has_pl_diacritic(decoded: str) -> bool:
    return any(ch in PL_DIACRITICS for ch in decoded)


def build_vocab_index(gguf: GGUFFile) -> VocabIndex:
    kv = gguf.kv_map()
    tokens = tuple(str(t) for t in kv["tokenizer.ggml.tokens"].value)
    types = tuple(int(k) for k in kv["tokenizer.ggml.token_type"].value)
    merges = tuple(str(m) for m in kv["tokenizer.ggml.merges"].value)

    index_of = {t: i for i, t in enumerate(tokens)}
    produced_rank: dict[str, int] = {}
    merge_parts: dict[str, tuple[str, str]] = {}
    for rank, merge in enumerate(merges):
        left, _, right = merge.partition(" ")
        joined = left + right
        if joined not in produced_rank:
            produced_rank[joined] = rank
            merge_parts[joined] = (left, right)

    byte_tokens = frozenset(t for t in tokens if len(t) == 1 and t in BYTE_DECODER)
    special_tokens = frozenset(tokens[i] for i, kind in enumerate(types) if kind in (3, 4))
    codes_set: set[str] = set()
    for code in FORMAT2_CODES:
        enc = "".join(BYTE_ENCODER[b] for b in code.encode("utf-8"))
        if enc in index_of:
            codes_set.add(enc)
    option_code_tokens = frozenset(codes_set)
    always_kept = byte_tokens | special_tokens | option_code_tokens

    pl_candidates: list[tuple[int, str]] = []
    ascii_candidates: list[tuple[int, str]] = []
    for tok in tokens:
        if tok in always_kept:
            continue
        decoded = decode_gpt2_piece(tok)
        if decoded is None or not is_en_pl_only(decoded):
            continue
        rank = produced_rank.get(tok, -1)
        if has_pl_diacritic(decoded):
            pl_candidates.append((rank, tok))
        else:
            ascii_candidates.append((rank, tok))

    pl_candidates.sort(key=lambda pair: (pair[0], index_of[pair[1]]))
    ascii_candidates.sort(key=lambda pair: (pair[0], index_of[pair[1]]))

    return VocabIndex(
        tokens=tokens,
        types=types,
        merges=merges,
        index_of=index_of,
        produced_rank=produced_rank,
        merge_parts=merge_parts,
        byte_tokens=byte_tokens,
        special_tokens=special_tokens,
        option_code_tokens=option_code_tokens,
        always_kept=always_kept,
        pl_candidates=tuple(pl_candidates),
        ascii_candidates=tuple(ascii_candidates),
    )


def close_merges(vocab: VocabIndex, initial: set[str]) -> set[str]:
    kept = set(initial)
    stack = list(kept)
    while stack:
        tok = stack.pop()
        parts = vocab.merge_parts.get(tok)
        if parts is None:
            continue
        for part in parts:
            if part not in kept and part in vocab.index_of:
                kept.add(part)
                stack.append(part)
    return kept


def select_balanced_vocab(vocab: VocabIndex, target_tokens: int, polish_quota: int) -> TrimSelection:
    """Apply section 8.10 corpus-free EN/PL balanced merge-closed selection."""
    if polish_quota < 0:
        raise ValueError(f"polish_quota must be non-negative, got {polish_quota}")
    pl_selected = {tok for _, tok in vocab.pl_candidates[:polish_quota]}
    base_kept = close_merges(vocab, set(vocab.always_kept) | pl_selected)

    if len(base_kept) > target_tokens:
        return TrimSelection(
            polish_quota=polish_quota,
            kept_ids=(),
            new_tokens=(),
            new_types=(),
            new_merges=(),
            cutoff_merge_rank=0,
            polish_diacritic_tokens_kept=0,
            ascii_tokens_kept=0,
            fits_target=False,
        )

    def build_with_ascii(count: int) -> set[str]:
        extra = {tok for _, tok in vocab.ascii_candidates[:count]}
        return close_merges(vocab, base_kept | extra)

    lo, hi = 0, len(vocab.ascii_candidates)
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if len(build_with_ascii(mid)) <= target_tokens:
            lo = mid
        else:
            hi = mid - 1
    kept = build_with_ascii(lo)

    probe_limit = min(len(vocab.ascii_candidates), lo + 64)
    extra_added: set[str] = set()
    for idx in range(lo, probe_limit):
        if len(kept) >= target_tokens:
            break
        cand = vocab.ascii_candidates[idx][1]
        if cand in kept:
            continue
        trial = close_merges(vocab, kept | {cand})
        if len(trial) <= target_tokens:
            kept = trial
            extra_added.add(cand)

    kept_ids = tuple(sorted(vocab.index_of[t] for t in kept))
    new_tokens = tuple(vocab.tokens[old] for old in kept_ids)
    new_types = tuple(vocab.types[old] for old in kept_ids)
    new_index = {t: i for i, t in enumerate(new_tokens)}
    new_merges = tuple(
        m
        for m in vocab.merges
        if (lambda p: p[0] in new_index and p[2] in new_index and (p[0] + p[2]) in new_index)(
            m.partition(" ")
        )
    )

    ascii_ranks = [
        vocab.produced_rank.get(tok, 0)
        for _, tok in vocab.ascii_candidates[:lo]
        if tok in kept
    ] + [vocab.produced_rank.get(tok, 0) for tok in extra_added]
    cutoff_rank = max(ascii_ranks, default=0)

    pl_kept = sum(
        1
        for tok in kept
        if tok not in vocab.always_kept
        and (dec := decode_gpt2_piece(tok)) is not None
        and has_pl_diacritic(dec)
    )
    ascii_kept = len(kept) - len(vocab.always_kept) - pl_kept
    return TrimSelection(
        polish_quota=polish_quota,
        kept_ids=kept_ids,
        new_tokens=new_tokens,
        new_types=new_types,
        new_merges=new_merges,
        cutoff_merge_rank=cutoff_rank,
        polish_diacritic_tokens_kept=pl_kept,
        ascii_tokens_kept=max(0, ascii_kept),
        fits_target=len(kept_ids) <= target_tokens,
    )


def build_trimmed_tokenizer_json(
    reference_tokenizer: dict[str, Any],
    selection: TrimSelection,
) -> dict[str, Any]:
    trimmed = json.loads(json.dumps(reference_tokenizer))
    new_index = {tok: idx for idx, tok in enumerate(selection.new_tokens)}
    model = trimmed["model"]
    model["vocab"] = new_index
    existing_merges = model.get("merges") or []
    if existing_merges and isinstance(existing_merges[0], list):
        model["merges"] = [m.split(" ", 1) for m in selection.new_merges]
    else:
        model["merges"] = list(selection.new_merges)

    kept_set = set(selection.new_tokens)
    kept_added: list[dict[str, Any]] = []
    for entry in trimmed.get("added_tokens", []):
        content = entry["content"]
        enc = "".join(BYTE_ENCODER[b] for b in content.encode("utf-8"))
        if content in kept_set:
            entry["id"] = new_index[content]
            kept_added.append(entry)
        elif enc in kept_set:
            entry["id"] = new_index[enc]
            kept_added.append(entry)
    trimmed["added_tokens"] = kept_added
    return trimmed


def _build_trimmed_kv_entries(
    source: GGUFFile,
    vocab: VocabIndex,
    selection: TrimSelection,
) -> list[GGUFKVEntry]:
    replaced = {
        "tokenizer.ggml.tokens",
        "tokenizer.ggml.token_type",
        "tokenizer.ggml.merges",
        "tokenizer.ggml.scores",
        "general.name",
    }
    remapped = {
        "tokenizer.ggml.eos_token_id",
        "tokenizer.ggml.padding_token_id",
        "tokenizer.ggml.bos_token_id",
        "tokenizer.ggml.unknown_token_id",
        "tokenizer.ggml.separator_token_id",
    }
    new_index = {t: i for i, t in enumerate(selection.new_tokens)}
    out: list[GGUFKVEntry] = []
    for entry in source.kv_entries:
        if entry.key in replaced:
            continue
        if entry.key in remapped:
            old_id = int(entry.value)
            if old_id < len(vocab.tokens) and vocab.tokens[old_id] in new_index:
                out.append(
                    GGUFKVEntry(
                        key=entry.key,
                        value_type=entry.value_type,
                        value=new_index[vocab.tokens[old_id]],
                    )
                )
            continue
        out.append(entry)

    out.extend(
        [
            GGUFKVEntry(
                key="general.name",
                value_type=GGUF_TYPE_STRING,
                value=f"basal-omni-pico-t-balanced-pl{selection.polish_quota}",
            ),
            GGUFKVEntry(
                key="tokenizer.ggml.tokens",
                value_type=GGUF_TYPE_ARRAY,
                value=list(selection.new_tokens),
                array_elem_type=GGUF_TYPE_STRING,
            ),
            GGUFKVEntry(
                key="tokenizer.ggml.token_type",
                value_type=GGUF_TYPE_ARRAY,
                value=list(selection.new_types),
                array_elem_type=GGUF_TYPE_INT32,
            ),
            GGUFKVEntry(
                key="tokenizer.ggml.merges",
                value_type=GGUF_TYPE_ARRAY,
                value=list(selection.new_merges),
                array_elem_type=GGUF_TYPE_STRING,
            ),
        ]
    )
    return out


def _copy_canonical_bundle(
    reference_dir: Path,
    out_dir: Path,
) -> tuple[dict[str, str], tuple[int, str]]:
    stock_digests: dict[str, str] = {}
    for fname in (
        "basal.json",
        "CALIBRATION.json",
        "chat_template.jinja",
        "config.json",
        "tokenizer_config.json",
        "tokenizer.json",
    ):
        src = reference_dir / fname
        if src.is_file():
            _, digest = sha256_file(src)
            stock_digests[fname] = digest
            if fname != "tokenizer.json":
                shutil.copy2(src, out_dir / fname)

    cal_gguf_src = reference_dir / "CALIBRATION.gguf.json"
    if not cal_gguf_src.is_file():
        cal_gguf_src = reference_dir / "pico-CALIBRATION.gguf.json"
    if cal_gguf_src.is_file():
        cal_bytes, cal_sha = sha256_file(cal_gguf_src)
        shutil.copy2(cal_gguf_src, out_dir / "CALIBRATION.gguf.json")
        stock_digests["CALIBRATION.gguf.json"] = cal_sha
        return stock_digests, (cal_bytes, cal_sha)

    cal_json_src = reference_dir / "CALIBRATION.json"
    if cal_json_src.is_file():
        return stock_digests, sha256_file(cal_json_src)
    raise ValueError(f"Missing CALIBRATION.gguf.json or CALIBRATION.json in '{reference_dir}'")


def _check_input_json_for_forbidden_keys(input_json_path: Path) -> None:
    obj = json.loads(input_json_path.read_text(encoding="utf-8"))

    def scan(node: Any) -> None:
        if isinstance(node, dict):
            for key, val in node.items():
                if str(key).lower() in FORBIDDEN_TRAINING_KEYS:
                    raise ValueError(
                        f"MODEL-04 (A2): forbidden training/dataset field '{key}' in derivation input"
                    )
                scan(val)
        elif isinstance(node, list):
            for item in node:
                scan(item)

    scan(obj)


def _is_inside_repo(path: Path, repo_root: Path) -> bool:
    try:
        path.resolve().relative_to(repo_root.resolve())
        return True
    except ValueError:
        return False


def _parse_quota_list(raw: str) -> list[int]:
    parts = [p.strip() for p in raw.split(",") if p.strip()]
    if not parts:
        raise ValueError("--pl-quota-sweep must contain at least one integer quota")
    return [int(p) for p in parts]


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Corpus-free EN/PL balanced pico-t vocabulary trim (071)")
    parser.add_argument("--source", type=Path, required=True, help="Source parent GGUF file")
    parser.add_argument("--reference-dir", type=Path, required=True, help="Parent metadata & tokenizer.json dir")
    parser.add_argument("--out-dir", type=Path, required=True, help="Output directory (outside git repo)")
    parser.add_argument("--out-gguf", type=Path, default=None, help="Output GGUF path")
    parser.add_argument("--parent-model-id", default="basal-omni-pico-q8_0")
    parser.add_argument("--target-tokens", type=int, default=DEFAULT_TARGET_TOKENS)
    parser.add_argument(
        "--pl-quota-sweep",
        default=",".join(str(q) for q in DEFAULT_QUOTA_SWEEP),
        help="Comma-separated Polish diacritic quotas to sweep deterministically",
    )
    parser.add_argument("--decisions-bin", type=Path, default=None)
    parser.add_argument("--max-artifact-bytes", type=int, default=DEFAULT_MAX_ARTIFACT_BYTES)
    parser.add_argument("--n-ctx", type=int, default=DEFAULT_N_CTX)
    parser.add_argument("--max-post-tokens", type=int, default=DEFAULT_MAX_POST_TOKENS)
    parser.add_argument("--max-empty-state-tokens", type=int, default=DEFAULT_MAX_EMPTY_STATE_TOKENS)
    parser.add_argument("--max-pl-inflation", type=float, default=DEFAULT_MAX_PL_INFLATION)
    parser.add_argument("--max-pl-byte-fallback", type=float, default=DEFAULT_MAX_PL_BYTE_FALLBACK)
    parser.add_argument("--input-json", type=Path, default=None)
    parser.add_argument("--repo-root", type=Path, default=SCRIPT_DIR.parent)
    parser.add_argument("--force-quota", type=int, default=None)
    return parser


def _compute_derivation_closure_sha256() -> str:
    """Hash the full derivation script closure (trim_vocab.py + helper libs) for MODEL-04 reproducibility."""
    closure_files = (
        Path(__file__).resolve(),
        SCRIPT_DIR / "lib" / "trim_sweep.py",
        SCRIPT_DIR / "lib" / "gguf_rw.py",
        SCRIPT_DIR / "lib" / "tok01_fixtures.py",
        SCRIPT_DIR / "lib" / "fetch_model.py",
    )
    digests = {path.name: sha256_file(path)[1] for path in closure_files}
    return canonical_sha256(digests)


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args, unknown = parser.parse_known_args(argv)
    if unknown:
        for flag in unknown:
            cleaned = flag.lstrip("-").split("=", 1)[0].replace("-", "_").lower()
            if cleaned in FORBIDDEN_TRAINING_KEYS:
                print(
                    f"MODEL-04 (A2): forbidden training/dataset argument '{flag}' rejected; "
                    "R1 derivation is strictly corpus-free",
                    file=sys.stderr,
                )
                return 2
        print(f"trim_vocab.py: unrecognized arguments: {' '.join(unknown)}", file=sys.stderr)
        return 2

    if args.input_json is not None:
        try:
            _check_input_json_for_forbidden_keys(args.input_json)
        except (OSError, json.JSONDecodeError, ValueError) as exc:
            print(str(exc), file=sys.stderr)
            return 2

    out_dir = args.out_dir.resolve()
    out_gguf = (args.out_gguf or (out_dir / "pico-t-Q8_0.gguf")).resolve()
    if _is_inside_repo(out_dir, args.repo_root) or _is_inside_repo(out_gguf, args.repo_root):
        print(
            f"HYG-01: refusing to write derived weights inside repository root '{args.repo_root}'",
            file=sys.stderr,
        )
        return 1

    out_dir.mkdir(parents=True, exist_ok=True)
    source_gguf = read_gguf(args.source)
    vocab = build_vocab_index(source_gguf)
    ref_tok_path = args.reference_dir / "tokenizer.json"
    reference_tokenizer = json.loads(ref_tok_path.read_text(encoding="utf-8"))
    sweep_path = out_dir / "pico-t-sweep-table.json"

    if args.force_quota is not None:
        winner = select_balanced_vocab(
            vocab, target_tokens=args.target_tokens, polish_quota=args.force_quota
        )
        if not winner.fits_target:
            print(
                f"trim_vocab.py: forced quota {args.force_quota} does not fit "
                f"target_tokens={args.target_tokens}",
                file=sys.stderr,
            )
            return STOP_EXIT_CODE
    else:
        quotas = _parse_quota_list(args.pl_quota_sweep)
        gates = {
            "n_ctx": args.n_ctx,
            "max_post_tokens": args.max_post_tokens,
            "max_empty_state_tokens": args.max_empty_state_tokens,
            "max_pl_inflation": args.max_pl_inflation,
            "max_pl_byte_fallback": args.max_pl_byte_fallback,
        }
        target_count = args.target_tokens

        def _select_for_quota(quota: int) -> TrimSelection:
            return select_balanced_vocab(vocab, target_tokens=target_count, polish_quota=quota)

        sweep_rows, winner = evaluate_quota_sweep(
            select_fn=_select_for_quota,
            build_tok_fn=lambda sel: build_trimmed_tokenizer_json(reference_tokenizer, sel),
            reference_tokenizer=reference_tokenizer,
            reference_tokenizer_path=ref_tok_path,
            quotas=quotas,
            decisions_bin=args.decisions_bin,
            gates=gates,
        )
        sweep_payload = {
            "schema": 1,
            "recipe_version": RECIPE_VERSION,
            "alphabet_policy": ALPHABET_POLICY,
            "target_tokens": args.target_tokens,
            "gates": gates,
            "global_rank_fallback_allowed": False,
            "selected_polish_quota": winner.polish_quota if winner is not None else None,
            "rows": sweep_rows,
        }
        sweep_path.write_text(
            json.dumps(sweep_payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )

        if winner is None:
            print(
                f"STOP (Option A, B7): no quota in {quotas} satisfied 33.7 EN+PL fit and "
                f"PL inflation <= {args.max_pl_inflation} / "
                f"byte-fallback <= {args.max_pl_byte_fallback}. "
                f"Automatic fallback to global-rank pico-t is forbidden. "
                f"Full sweep table: {sweep_path}",
                file=sys.stderr,
            )
            return STOP_EXIT_CODE

    kv_entries = _build_trimmed_kv_entries(source_gguf, vocab, winner)
    tmp_gguf = out_gguf.with_suffix(".gguf.tmp")
    embd_before, embd_after = write_trimmed_gguf(
        source=source_gguf,
        out_path=tmp_gguf,
        kv_entries=kv_entries,
        kept_token_ids=list(winner.kept_ids),
    )
    os.replace(tmp_gguf, out_gguf)

    artifact_bytes, artifact_sha = sha256_file(out_gguf)
    if artifact_bytes > args.max_artifact_bytes:
        out_gguf.unlink(missing_ok=True)
        print(
            f"MODEL-01: derived artifact {artifact_bytes} B exceeds cap {args.max_artifact_bytes} B",
            file=sys.stderr,
        )
        return 1

    stock_digests, (cal_bytes, cal_sha) = _copy_canonical_bundle(args.reference_dir, out_dir)
    trimmed_tok_obj = build_trimmed_tokenizer_json(reference_tokenizer, winner)
    trimmed_tok_text = json.dumps(trimmed_tok_obj, ensure_ascii=False) + "\n"
    (out_dir / "tokenizer.json").write_text(trimmed_tok_text, encoding="utf-8")
    tok_named_path = out_dir / "pico-t-tokenizer.json"
    tok_named_path.write_text(trimmed_tok_text, encoding="utf-8")
    tok_bytes, tok_sha = sha256_file(tok_named_path)

    script_sha = _compute_derivation_closure_sha256()
    _, source_sha = sha256_file(args.source)
    protected_sha = canonical_sha256(sorted(vocab.always_kept))
    recipe_obj = {
        "en_pl_quota_params": {
            "alphabet_policy": ALPHABET_POLICY,
            "polish_diacritic_quota": winner.polish_quota,
            "target_tokens": args.target_tokens,
        },
        "protected_tokens_sha256": protected_sha,
        "recipe_version": RECIPE_VERSION,
        "script_sha256": script_sha,
    }
    recipe_sha = canonical_sha256(recipe_obj)
    arch = str(source_gguf.kv_map()["general.architecture"].value)

    record = {
        "artifact_bytes": artifact_bytes,
        "artifact_sha256": artifact_sha,
        "ascii_tokens_kept": winner.ascii_tokens_kept,
        "byte_tokens_kept": len(vocab.byte_tokens),
        "calibration_bytes": cal_bytes,
        "calibration_sha256": cal_sha,
        "control_tokens_kept": len(vocab.special_tokens),
        "cutoff_merge_rank": winner.cutoff_merge_rank,
        "derivation": "trim",
        "derived_architecture": arch,
        "kept_merges": len(winner.new_merges),
        "kept_tokens": len(winner.kept_ids),
        "kind": "derivation-record",
        "option_codes_kept": len(vocab.option_code_tokens),
        "parent_architecture": arch,
        "parent_base_sha256": source_sha,
        "parent_model_id": args.parent_model_id,
        "parent_stock_digests": stock_digests,
        "parent_tuple_sha256": None,
        "polish_diacritic_tokens_kept": winner.polish_diacritic_tokens_kept,
        "recipe": recipe_obj,
        "recipe_sha256": recipe_sha,
        "schema": 1,
        "source_merges": len(vocab.merges),
        "source_tokens": len(vocab.tokens),
        "stage": "pre-qualification",
        "token_embd_bytes_after": embd_after,
        "token_embd_bytes_before": embd_before,
        "tokenizer_bytes": tok_bytes,
        "tokenizer_sha256": tok_sha,
    }
    record_path = out_dir / "pico-t-derivation-record.prequal.json"
    record_path.write_text(canonical_json_str(record) + "\n", encoding="utf-8")
    _, record_sha = sha256_file(record_path)

    print(
        canonical_json_str(
            {
                "status": "ok",
                "out_gguf": str(out_gguf),
                "out_tokenizer": str(tok_named_path),
                "derivation_record": str(record_path),
                "derivation_record_sha256": record_sha,
                "sweep_table": str(sweep_path),
                "selected_polish_quota": winner.polish_quota,
                "kept_tokens": len(winner.kept_ids),
                "kept_merges": len(winner.new_merges),
                "artifact_bytes": artifact_bytes,
                "artifact_sha256": artifact_sha,
                "tokenizer_sha256": tok_sha,
                "recipe_sha256": recipe_sha,
            }
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
