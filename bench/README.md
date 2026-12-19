# bench

Decision-runtime device benchmark harness skeleton for `DecisionKit`.

- `bench/Sources/` holds the initial SwiftPM executable target skeleton (`066c`).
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
