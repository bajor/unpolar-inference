# Envelope Values and `BUDGET-03` Citations

## Sub-features

- `envelope_snapshot.contract_version` matching `contract/profiles.yaml`.
- Per-profile (`ios-decision`, `macos-decision`) cited values: `engine_peak_mib`,
  `engine_load_increment_bytes`, `model`, `envelope.build`, `n_seq_max`, `n_ctx`,
  `n_batch`, `n_ubatch`, `n_outputs_max`, `n_threads`, and `state_reuse`.
- Exact `source` equality against each field's `cites` path in `contract/profiles.yaml`.

## How to get to it (user POV)

Every entry in `docs/measurements/history/` records the active contract envelope
alongside measured values so later readers know the exact runtime configuration
and measurement record (`BUDGET-03`) under which the run took place.

## Driving it with `tools/inference`

```sh
python3 tools/inference check-contract-package
python3 tools/inference check-metrics-history
```

`tools/inference record-metrics-history` populates `envelope_snapshot` directly
from `contract/profiles.yaml` at `--measured-commit`. `check-metrics-history`
verifies every `source` matches `contract/profiles.yaml` at that commit and every
cited `docs/measurements/...` record exists.

## Gotchas

- Envelope settings belong in `envelope_snapshot`, never inside `values[]`
  (`perf-report` / `P01a` excludes settings from `reports/metrics/*.csv`).
- Editing an entry's `envelope_snapshot.*.source` to diverge from
  `contract/profiles.yaml` fails `BUDGET-03` (`A2`).
