# Links, engine caps, and optimization parity

## Sub-features

- **GitHub link validation:** scans `unpolar-performance/src/*.html`, rejects
  forbidden legacy pre-GitHub Entire forge links (`ADR-0070`), and
  verifies every `https://github.com/bajor/unpolar-inference/blob/main/<relpath>`
  target exists in `github.com/bajor/unpolar-inference`.
- **Engine cap and runtime parity (`contract/profiles.yaml`):** when
  `contract/profiles.yaml` exists, parses it and cross-checks:
  - every relative `cites` / `measurement` path exists in
    `github.com/bajor/unpolar-inference` (`BUDGET-03`),
  - `ios-decision` and `macos-decision` `model_artifact_mib` caps match
    `unpolar-performance/data/charts.json` (`model-file`) and `src/model.html`
    / `src/mapa.html`,
  - `envelope.runtime_version` matches `data/progress.json` and `src/*.html`,
  - `ios-decision` `n_ctx` (`envelope.n_ctx.value` or
    `envelope.feasibility.n_ctx`) matches `data/charts.json` (`context-split`),
  - declared `engine_peak_mib` (`value` or `ledger_sum_mib`) stays at or under
    the published floor cap in `data/charts.json` (`mem-budgets`).
- **Optimization progress parity (`data/progress.json`):** validates the
  `steps` array in `unpolar-performance/data/progress.json` and verifies any
  `https://github.com/bajor/unpolar-inference/blob/main/<path>` `record` URL
  resolves in `github.com/bajor/unpolar-inference` (ignoring `arch:`, `eng:`,
  `lcpp:`, and other external `record` entries owned outside this repository).

## How to get to it (user POV)

An agent verifying a merged `main` commit runs `links` and `parity` to catch
broken inference links, stale model-artifact or runtime caps, missing
measurement citations, or unsynced `data/progress.json` entries before pushing
`main`.

## Driving it with `verify_performance_sync.py`

```sh
python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py links
python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py parity
```

Pass `--branch-safe` on feature branches (`HEAD != main`) to defer until
post-merge on `main`.

## Gotchas

- **Pre-`066a` state:** before `contract/profiles.yaml` is created in
  `unpolar-inference`, `parity` logs `not-yet-initialized` and exits `0`
  (while still validating `data/progress.json` schema and inference records).
- **Polish thin spaces (`&#8239;`):** Polish pages format numbers such as
  `1&#8239;024` and `572&#8239;MiB`; parity checks accept plain, space, comma,
  and `&#8239;` variants.
- **Never invent unmeasured numbers:** when updating `data/progress.json` for
  an optimization step, leave unmeasured metrics as `null` until a real
  measurement record exists under `docs/measurements/`.
