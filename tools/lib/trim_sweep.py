"""Local 33.7 EN+PL prompt-fit, Polish inflation, and byte-fallback sweep helpers for trim_vocab.py (071)."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unicodedata
from collections.abc import Callable
from pathlib import Path
from typing import Any

from .tok01_fixtures import (
    FORMAT2_CODES,
    TEMPLATE_SPECIAL_NAMES,
    build_tok01_corpus_prompts,
    gpt2_bytes_to_unicode,
    render_format2_prompt,
)

BYTE_ENCODER = gpt2_bytes_to_unicode()
NON_ASCII_BYTE_TOKENS = frozenset(BYTE_ENCODER[b] for b in range(0x80, 0x100))

# Built-in Apache-2.0 EN+PL evaluation posts for local 33.7 and Polish inflation screening (zero external corpus).
PL_POST_BASE = (
    "Użytkownik opisał szczegółową relację z codziennej podróży pociągiem regionalnym przez "
    "Łódź, Kraków, Gdańsk i Poznań: opóźnienia na trasie były krótkie, obsługa udzieliła "
    "rzetelnej informacji pasażerom, a bilety kupione wcześniej działały bez żadnego błędu. "
    "W komentarzach pojawiły się spokojne pytania o rozkład jazdy, przesiadki i dostępność "
    "miejsc siedzących w godzinach szczytu dla osób dojeżdżających codziennie do pracy i szkoły. "
)
PL_INFLATION_POSTS: tuple[str, ...] = (
    (PL_POST_BASE * 5)[:1200],
    "Żółć i gęśla jaźń: klient zgłosił pęknięty ekran oraz żąda zwrotu pieniędzy za zamówienie.",
    "Czy spółka ogłosiła już raport kwartalny, czy wciąż czekamy na oficjalny komunikat zarządu?",
    "Świetny artykuł o źródłach energii odnawialnej i magazynach ciepła w polskich miastach.",
    "Wątek pełen złośliwych docinków i obraźliwych wyzwisk zamiast rzeczowej dyskusji o faktach.",
    "Promocja tylko dziś: użyj kodu rabatowego i odbierz zniżkę na płatny kurs inwestowania!",
)
EN_POST_BASE = (
    "Breaking local update: municipal transit schedules shift by ten minutes on weekday mornings "
    "while track maintenance completes across central stations, and commuters can check updated "
    "departure boards before heading out to work or university classes across the metropolitan area. "
)
EN_INFLATION_POSTS: tuple[str, ...] = (
    (EN_POST_BASE * 6)[:1200],
    "New open-source release adds strict contract verification and reproducible builds on macOS.",
    "Limited-time flash sale: click our affiliate link for 50% off this coaching bundle today!",
    "Neutral summary of the municipal library hours and weekend community workshops this month.",
)


def _tokenize_via_decisions(
    decisions_bin: Path,
    tokenizer_path: Path,
    texts: list[str],
    check_option_codes: bool,
) -> tuple[list[list[int]], bool]:
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8") as tf:
        json.dump(texts, tf, ensure_ascii=False)
        input_path = Path(tf.name)
    try:
        cmd = [
            str(decisions_bin),
            "tokenize-swift",
            "--tokenizer",
            str(tokenizer_path),
            "--input",
            str(input_path),
        ]
        if check_option_codes:
            cmd.append("--check-option-codes")
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            return [], False
        parsed = json.loads(proc.stdout)
        batch = parsed.get("batch", [])
        codes_ok = (not check_option_codes) or (len(parsed.get("code_ids", [])) == len(FORMAT2_CODES))
        return batch, codes_ok
    finally:
        input_path.unlink(missing_ok=True)


def _tokenize_via_hf(tokenizer_path: Path, texts: list[str]) -> tuple[list[list[int]], bool] | None:
    try:
        import tokenizers as hf_tokenizers
    except ImportError:
        return None
    tok = hf_tokenizers.Tokenizer.from_file(str(tokenizer_path))
    batch = [list(tok.encode(t, add_special_tokens=False).ids) for t in texts]
    probe = render_format2_prompt(
        state="Hello",
        question="Test?",
        options=["Yes", "No"],
        lang="en",
        special_names=TEMPLATE_SPECIAL_NAMES,
    )
    base = list(tok.encode(probe, add_special_tokens=False).ids)
    seen: set[int] = set()
    for code in FORMAT2_CODES:
        full = list(tok.encode(probe + code, add_special_tokens=False).ids)
        if len(full) != len(base) + 1 or full[: len(base)] != base or full[-1] in seen:
            return batch, False
        seen.add(full[-1])
    return batch, True


def _tokenize_pure_bpe(
    tok_obj: dict[str, Any],
    texts: list[str],
) -> tuple[list[list[int]], bool]:
    """Minimal fallback BPE encoder when neither decisions CLI nor HF tokenizers is supplied."""
    vocab: dict[str, int] = tok_obj["model"]["vocab"]
    raw_merges = tok_obj["model"]["merges"]
    ranks: dict[tuple[str, str], int] = {}
    for idx, item in enumerate(raw_merges):
        pair = (item[0], item[1]) if isinstance(item, list) else tuple(item.split(" ", 1))
        ranks[(pair[0], pair[1])] = idx
    added = {e["content"]: int(e["id"]) for e in tok_obj.get("added_tokens", [])}
    added_ordered = sorted(added.keys(), key=lambda s: (-len(s), s))
    added_re = re.compile("|".join(re.escape(s) for s in added_ordered)) if added_ordered else None
    word_re = re.compile(r"[A-Za-ząćęłńóśźżĄĆĘŁŃÓŚŹŻ]+|[0-9]|\s+|[^\sA-Za-z0-9ąćęłńóśźżĄĆĘŁŃÓŚŹŻ]+")

    def bpe_word(chunk: str) -> list[int]:
        symbols = [BYTE_ENCODER[b] for b in chunk.encode("utf-8")]
        while len(symbols) > 1:
            best_pos = -1
            best_rank = len(ranks) + 1
            for i in range(len(symbols) - 1):
                r = ranks.get((symbols[i], symbols[i + 1]))
                if r is not None and r < best_rank:
                    best_rank = r
                    best_pos = i
            if best_pos < 0:
                break
            symbols[best_pos : best_pos + 2] = [symbols[best_pos] + symbols[best_pos + 1]]
        return [vocab[s] for s in symbols if s in vocab]

    def encode_one(text: str) -> list[int]:
        text = unicodedata.normalize("NFC", text)
        ids: list[int] = []
        pos = 0
        matches = list(added_re.finditer(text)) if added_re else []
        for m in matches:
            if m.start() > pos:
                for chunk in word_re.findall(text[pos : m.start()]):
                    ids.extend(bpe_word(chunk))
            ids.append(added[m.group(0)])
            pos = m.end()
        if pos < len(text):
            for chunk in word_re.findall(text[pos:]):
                ids.extend(bpe_word(chunk))
        return ids

    batch = [encode_one(t) for t in texts]
    codes_ok = all(
        "".join(BYTE_ENCODER[b] for b in code.encode("utf-8")) in vocab for code in FORMAT2_CODES
    )
    return batch, codes_ok


def tokenize_batch(
    tokenizer_path: Path,
    tok_obj: dict[str, Any],
    texts: list[str],
    decisions_bin: Path | None,
) -> tuple[list[list[int]], bool]:
    if decisions_bin is not None and decisions_bin.is_file():
        return _tokenize_via_decisions(decisions_bin, tokenizer_path, texts, True)
    hf_res = _tokenize_via_hf(tokenizer_path, texts)
    if hf_res is not None:
        return hf_res
    return _tokenize_pure_bpe(tok_obj, texts)


def build_337_eval_texts() -> dict[str, Any]:
    """Construct canonical 33.7 EN/PL fit prompts and PL/EN inflation text lists."""
    corpus_rows = build_tok01_corpus_prompts(TEMPLATE_SPECIAL_NAMES)
    longest_pl_filter = next(r for r in corpus_rows if r["id"] == "tok01-longest-filter-pl")
    longest_en_filter = next(r for r in corpus_rows if r["id"] == "tok01-longest-filter-en")

    return {
        "pl_full_337": render_format2_prompt(
            state=PL_INFLATION_POSTS[0],
            question=longest_pl_filter["question"],
            options=longest_pl_filter["options"],
            lang="pl",
            special_names=TEMPLATE_SPECIAL_NAMES,
        ),
        "en_full_337": render_format2_prompt(
            state=EN_INFLATION_POSTS[0],
            question=longest_en_filter["question"],
            options=longest_en_filter["options"],
            lang="en",
            special_names=TEMPLATE_SPECIAL_NAMES,
        ),
        "pl_empty_337": render_format2_prompt(
            state="",
            question=longest_pl_filter["question"],
            options=longest_pl_filter["options"],
            lang="pl",
            special_names=TEMPLATE_SPECIAL_NAMES,
        ),
        "en_empty_337": render_format2_prompt(
            state="",
            question=longest_en_filter["question"],
            options=longest_en_filter["options"],
            lang="en",
            special_names=TEMPLATE_SPECIAL_NAMES,
        ),
        "pl_posts": list(PL_INFLATION_POSTS),
        "en_posts": list(EN_INFLATION_POSTS),
    }


def evaluate_quota_sweep(
    *,
    select_fn: Callable[[int], Any],
    build_tok_fn: Callable[[Any], dict[str, Any]],
    reference_tokenizer: dict[str, Any],
    reference_tokenizer_path: Path,
    quotas: list[int],
    decisions_bin: Path | None,
    gates: dict[str, Any],
) -> tuple[list[dict[str, Any]], Any | None]:
    """Run local 33.7 + Polish inflation / byte-fallback sweep across deterministic quotas."""
    eval_bundle = build_337_eval_texts()
    ordered_texts = [
        eval_bundle["pl_full_337"],
        eval_bundle["en_full_337"],
        eval_bundle["pl_empty_337"],
        eval_bundle["en_empty_337"],
        *eval_bundle["pl_posts"],
        *eval_bundle["en_posts"],
    ]
    n_pl = len(eval_bundle["pl_posts"])
    ref_batch, _ = tokenize_batch(
        reference_tokenizer_path, reference_tokenizer, ordered_texts, decisions_bin
    )
    ref_pl_total = sum(len(seq) for seq in ref_batch[4 : 4 + n_pl])
    ref_en_total = sum(len(seq) for seq in ref_batch[4 + n_pl :])

    sweep_rows: list[dict[str, Any]] = []
    passing: list[tuple[tuple[float, int, int, int], Any, int]] = []

    with tempfile.TemporaryDirectory(prefix="trim-vocab-sweep-") as tmp:
        tmp_dir = Path(tmp)
        for quota in quotas:
            sel = select_fn(quota)
            if not sel.fits_target:
                sweep_rows.append(
                    {
                        "polish_quota": quota,
                        "fits_target": False,
                        "kept_tokens": 0,
                        "kept_merges": 0,
                        "cutoff_merge_rank": 0,
                        "polish_diacritic_tokens_kept": 0,
                        "ascii_tokens_kept": 0,
                        "fits_337": False,
                        "option_codes_single_token": False,
                        "passed": False,
                        "selected": False,
                    }
                )
                continue

            cand_tok_obj = build_tok_fn(sel)
            cand_tok_path = tmp_dir / f"tok-pl{quota}.json"
            cand_tok_path.write_text(
                json.dumps(cand_tok_obj, ensure_ascii=False), encoding="utf-8"
            )
            cand_batch, codes_ok = tokenize_batch(
                cand_tok_path, cand_tok_obj, ordered_texts, decisions_bin
            )
            if not cand_batch:
                sweep_rows.append(
                    {
                        "polish_quota": quota,
                        "fits_target": True,
                        "kept_tokens": len(sel.kept_ids),
                        "kept_merges": len(sel.new_merges),
                        "cutoff_merge_rank": sel.cutoff_merge_rank,
                        "polish_diacritic_tokens_kept": sel.polish_diacritic_tokens_kept,
                        "ascii_tokens_kept": sel.ascii_tokens_kept,
                        "fits_337": False,
                        "option_codes_single_token": False,
                        "passed": False,
                        "selected": False,
                    }
                )
                continue

            pl_full_n, en_full_n, pl_empty_n, en_empty_n = (len(cand_batch[i]) for i in range(4))
            pl_seqs = cand_batch[4 : 4 + n_pl]
            en_seqs = cand_batch[4 + n_pl :]
            pl_post_n, en_post_n = len(pl_seqs[0]), len(en_seqs[0])
            cand_pl_total = sum(len(seq) for seq in pl_seqs)
            cand_en_total = sum(len(seq) for seq in en_seqs)

            byte_fallback_ids = {
                idx for idx, tok in enumerate(sel.new_tokens) if tok in NON_ASCII_BYTE_TOKENS
            }
            pl_byte_fallback_count = sum(
                1 for seq in pl_seqs for tid in seq if tid in byte_fallback_ids
            )
            pl_inflation = cand_pl_total / max(1, ref_pl_total)
            en_inflation = cand_en_total / max(1, ref_en_total)
            pl_byte_rate = pl_byte_fallback_count / max(1, cand_pl_total)

            fits_337 = (
                pl_full_n <= gates["n_ctx"]
                and en_full_n <= gates["n_ctx"]
                and pl_empty_n <= gates["max_empty_state_tokens"]
                and en_empty_n <= gates["max_empty_state_tokens"]
                and pl_post_n <= gates["max_post_tokens"]
                and en_post_n <= gates["max_post_tokens"]
            )
            passed = (
                fits_337
                and codes_ok
                and pl_inflation <= gates["max_pl_inflation"]
                and pl_byte_rate <= gates["max_pl_byte_fallback"]
            )
            row_idx = len(sweep_rows)
            sweep_rows.append(
                {
                    "polish_quota": quota,
                    "fits_target": True,
                    "kept_tokens": len(sel.kept_ids),
                    "kept_merges": len(sel.new_merges),
                    "cutoff_merge_rank": sel.cutoff_merge_rank,
                    "polish_diacritic_tokens_kept": sel.polish_diacritic_tokens_kept,
                    "ascii_tokens_kept": sel.ascii_tokens_kept,
                    "pl_337_total_tokens": pl_full_n,
                    "en_337_total_tokens": en_full_n,
                    "pl_337_empty_state_tokens": pl_empty_n,
                    "en_337_empty_state_tokens": en_empty_n,
                    "pl_337_post_tokens": pl_post_n,
                    "en_337_post_tokens": en_post_n,
                    "fits_337": fits_337,
                    "pl_token_inflation_ratio": round(pl_inflation, 6),
                    "en_token_inflation_ratio": round(en_inflation, 6),
                    "pl_byte_fallback_tokens": pl_byte_fallback_count,
                    "pl_byte_fallback_rate": round(pl_byte_rate, 6),
                    "option_codes_single_token": codes_ok,
                    "passed": passed,
                    "selected": False,
                }
            )
            if passed:
                passing.append(((round(pl_inflation, 4), pl_full_n, en_full_n, quota), sel, row_idx))

    if not passing:
        return sweep_rows, None
    passing.sort(key=lambda item: item[0])
    _, winner, winner_idx = passing[0]
    sweep_rows[winner_idx]["selected"] = True
    return sweep_rows, winner
