# bench

Decision-runtime benchmark and qualification harness for `DecisionKit`.

- `bench/Sources/` holds the SwiftPM `bench` executable target (`report`,
  `validate-golden`).
- `bench/fixtures/picot-golden-pl-en.jsonl` is an original, author-written,
  Apache-2.0-licensed bilingual PL+EN evaluation dataset (`240` records: `120`
  Polish with full diacritics `ąćęłńóśźż`, informal phrasing/slang, and
  punctuation + `120` English across `x` and `instagram` with `2–5` answer
  filter questions; zero scraped social posts, zero private user data,
  `LIC-01`-clean, `dataset_kind: "author-apache2-200-300"`).
- `bench/fixtures/picot-golden-synthetic-pl-en.jsonl` is a compact `12`-record
  deterministic scaffold (`dataset_kind: "synthetic-scaffold"`) for fast unit
  and CI tests.
- Never commit `.gguf` model weights (`HYG-01`). Fetch stock `pico` externally
  via `python3 tools/inference fetch-model --dest <external-dir>` and derive
  `pico-t` externally via `swift run decisions derive`.

## `pico-t` Quantization and Polish Vocabulary Benchmark (`071b`, `ADR-0072`)

Validate a golden dataset fixture against `#/$defs/goldenRecord`:

```sh
swift run bench validate-golden \
  --dataset bench/fixtures/picot-golden-pl-en.jsonl \
  --require-author-range
```

Run the split-reference `decisions benchmark-quant` harness on `floor-mac`
(evaluating Reference 1 vocab-trim drift `pico-t Q8_0` 40k vs macOS
`basal-omni-pico Q8_0` 248k separately from Reference 2 pure quantization drift
`Q5_K_M`/`Q4_K_M` vs `pico-t Q8_0` 40k):

```sh
swift run decisions benchmark-quant \
  --pico-reference <external-dir>/basal-omni-pico-Q8_0.gguf \
  --picot-q8 <external-dir>/pico-t-Q8_0.gguf \
  --quant-variants Q5_K_M=<external-dir>/pico-t-Q5_K_M.gguf,Q4_K_M=<external-dir>/pico-t-Q4_K_M.gguf \
  --dataset bench/fixtures/picot-golden-pl-en.jsonl \
  --out-json <external-dir>/report.json \
  --out-md <external-dir>/report.md
```

Hard gates enforced by `decisions benchmark-quant` (non-zero exit naming the
breached gate while still writing both `--out-json` and `--out-md`):

- **Reference 1 — Vocab-trim tokenizer gates (`pico-t Q8_0` vs `pico Q8_0` 248k):**
  - `pl_token_inflation_ratio <= 1.25`
  - `pl_byte_fallback_rate <= 0.01`
  - (`drift_vs_pico_248k` calibration and flip metrics are reported for owner
    review and never pre-gated.)
- **Reference 2 — Quantization gates (`Q5_K_M`/`Q4_K_M` vs `pico-t Q8_0` 40k):**
  - `drift_vs_picot_q8.flip_rate_0_7 <= 0.02`
  - `drift_vs_picot_q8.delta_ece <= 0.02`
  - (`drift_vs_pico_248k` is diagnostic only and never gates
    `quantization_gates_passed`.)

## Device Qualification & Language Notes

- Device harness execution, Safari extension handler targets, and floor-device
  qualification arrive in task `078` (with architecture-diagram and reporting
  skills in `066d` and `066g`).
- **Tokenizer impact per language:** the chosen tokenizer for a given language
  determines how many tokens a `storage_char_limit` post consumes, directly
  driving both state prefill latency and how many characters fit inside `n_ctx`
  (see [`docs/r2-model-requirements.md`](../docs/r2-model-requirements.md#22-why-tokenizer-choice-per-language-drives-character-capacity-prefill-latency-and-answer-agreement)).
  In R2 (`PERF-R2-02`, gate `PERF-13`), `cargo xtask perf-matrix` runs and
  compares benchmarks per `(configuration × language)` (`en`, `pl`, …) against
  each profile's standalone limits (`n_ctx`, `storage_char_limit`,
  `min_post_token_allowance`, memory and latency caps).
