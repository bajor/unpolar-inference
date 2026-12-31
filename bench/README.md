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

- Qualifying tier (`078`) runs production Swift `BasalRuntime` inside the real
  iOS `SafariWebExtensionHandler` on one `floor-mobile` device (`iPhone Air`,
  `iPhone18,4` first, falling back to `iPad Air M3`, `iPad15,3` per `ADR-0099`,
  `GGML_METAL=OFF`) and sandboxed macOS `ExtXPC` on `floor-mac` (`Mac16,12`,
  Metal + CPU reference). See `bench/qualification/` and
  `docs/measurements/2026-12-29-decision-runtime-qualification/index.md`.
- **Mandatory R1 iOS Real-Load Jetsam & `mmap` Thrashing Gate (`078p`,
  `ADR-0072`, `ADR-0085`, `ADR-0099`):**
  - Target hardware: admitted `>= 8 GiB` physical `floor-mobile` device
    (`iPhone Air` `iPhone18,4` first, falling back to `iPad Air M3` `iPad15,3`,
    single device per `ADR-0065` and `ADR-0099`).
  - Background pressure: **12–15 active Mobile Safari tabs** open concurrently
    with the qualification tab.
  - Workload: **20 sequential posts x 3–5 filters** (`3` = `ADR-0066`
    production cap; `4–5` = stress margin) inside `SafariWebExtensionHandler`
    running `BasalRuntime` + `pico-t-Q8_0.gguf` (`mmap`, zero `mlock`, zero
    weight repacking, `GGML_METAL=OFF`).
  - Hard pass criteria enforced by `bench evaluate-ios-real-load` (blocking R1
    iOS release in `078b` / `079` / `064`; failing restricts R1 TestFlight beta
    to macOS-only per `ADR-0064` / `ADR-0069`):
    - **0 Jetsam kills** (`per-process-limit`, `vnode`, or `system` kill audited
      via `xcrun devicectl device info files --domain-type systemCrashLogs` pre/post
      diff and atomic in-flight marker).
    - **Peak `phys_footprint_peak_mib < 115.00 MiB`** strictly in binary MiB
      (`1 MiB = 1,048,576 B`), ensuring `cap_headroom_mib > 9.00 MiB`
      (`124.0 - peak_mib`) and `jetsam_headroom_mib > 65.00 MiB`
      (`180.0 - peak_mib`).
    - Complete per-item and session telemetry exported to JSON and Markdown:
      `phys_footprint_peak_mib`, `cap_headroom_mib`, `jetsam_headroom_mib`,
      `ru_majflt_delta`, `task_pageins_delta`, `prefill_p50_ms`,
      `prefill_p95_ms`, `per_question_p50_ms`, and `per_question_p95_ms`
      (strictly after `llama_memory_seq_cp`).
  - Reproducible run command (taking `device_lock("floor-mobile")`):
    ```sh
    bench/scripts/run-ios-real-load-qualification.sh \
      --tabs 12-15 --posts 20 --filters 3-5 \
      --model-dir <external-picot-dir>
    ```
  - Offline gate evaluation and JSON/Markdown report rendering:
    ```sh
    swift run bench evaluate-ios-real-load \
      --input <telemetry.json> \
      --out-json <report.json> \
      --out-md <index.md>
    ```
- **Tokenizer impact per language:** the chosen tokenizer for a given language
  determines how many tokens a `storage_char_limit` post consumes, directly
  driving both state prefill latency and how many characters fit inside `n_ctx`
  (see [`docs/r2-model-requirements.md`](../docs/r2-model-requirements.md#22-why-tokenizer-choice-per-language-drives-character-capacity-prefill-latency-and-answer-agreement)).
  In R2 (`PERF-R2-02`, gate `PERF-13`), `cargo xtask perf-matrix` runs and
  compares benchmarks per `(configuration × language)` (`en`, `pl`, …) against
  each profile's standalone limits (`n_ctx`, `storage_char_limit`,
  `min_post_token_allowance`, memory and latency caps).
