# metrics-history Feature Map

User- and operator-facing verification journeys for `HIST-01` inference metrics
history (`069a`) in `github.com/bajor/unpolar-inference`.

| Feature | Gate / Check | File |
|---|---|---|
| `decisions check` fixture readouts (`readout_all_finite`, `state_reuse_delta`, `reference_delta`, `trim_divergence`) | `HIST-01`, `MODEL-05`, `A3` | [decisions-check-readouts.md](decisions-check-readouts.md) |
| `contract/profiles.yaml` envelope values and `BUDGET-03` citations | `BUDGET-03`, `A2` | [envelope-budget-citations.md](envelope-budget-citations.md) |
| `bench/` device results, 3-run noise band, and unavailable-device blocking | `HIST-01`, `A1`, `B5` | [bench-and-blocked-device.md](bench-and-blocked-device.md) |
| Commit-freshness gate (`make check-device-perf`), evidence-only commits, and append-only multi-run history | `HIST-01`, `B1`–`B4` | [freshness-and-append-only.md](freshness-and-append-only.md) |
| Floor-device limits (`PERF-11`), `tools/device-lock`, and deterministic SVG charts (`make perf-charts`, `HIST-02`) | `PERF-11`, `HIST-02`, `078a` | [perf11-and-charts.md](perf11-and-charts.md) |
