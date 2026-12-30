# Inference Performance Charts (`HIST-02`)

Generated deterministically from `docs/measurements/history/` by `make perf-charts` (`ADR-0052` decision 3, task `078a`). Do not hand-edit.

## Measured Commits

| Short SHA | Commit | Release Tags | Devices / Builds |
|---|---|---|---|
| `8f86d5a` | `8f86d5a7758bf7010a259885e260d9d09621c9d5` | — | floor-mac |

## Profile: `ios-decision`

| Metric | Unit | Latest Median | Declared Limit | Chart |
|---|---|---:|---|---|
| `state_reuse_delta` | `prob` | 0.001008 | — | [state_reuse_delta.svg](ios-decision/state_reuse_delta.svg) |
| `trim_divergence` | `prob` | 0 | — | [trim_divergence.svg](ios-decision/trim_divergence.svg) |

## Profile: `macos-decision`

| Metric | Unit | Latest Median | Declared Limit | Chart |
|---|---|---:|---|---|
| `reference_delta` | `prob` | 0.000187 | — | [reference_delta.svg](macos-decision/reference_delta.svg) |
| `state_reuse_delta` | `prob` | 0 | — | [state_reuse_delta.svg](macos-decision/state_reuse_delta.svg) |
