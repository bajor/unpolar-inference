# Inference Metrics History (`HIST-01`)

Append-only runnability and performance metrics history for
`github.com/bajor/unpolar-inference` (`069a`, `ADR-0064`, `P01a`).

## Rules

1. **One JSON file per run (append-only):**
   `YYYY-MM-DD-HHMMSSZ-<device_or_host>-<sha7>.json` (second runs in the same
   second append `-2`, `-3`, ...). Never overwrite or delete an earlier entry.
2. **Runnability and performance only (`HIST-01`):**
   Record `decisions check` fixture readouts (`readout_all_finite`,
   `state_reuse_delta`, `reference_delta`, `trim_divergence`),
   `contract/profiles.yaml` `envelope_snapshot` with exact `BUDGET-03` citations,
   and `bench/` metrics for touched measured paths. Never record model quality
   scores or comparisons between models.
3. **Host or device class only (`A1`):**
   Use logical classes (`floor-mac`, `floor-mobile`, `host-mac`, etc.). Never
   store device UUIDs, UDIDs, serial numbers, hostnames, emails, or `/Users/`
   paths.
4. **Noise band (`threshold_pct`):**
   `0` for exact/deterministic values (sizes, fixture readouts); for timing and
   memory values, the largest percent difference between the median of at least
   3 runs on one commit and any single run (re-measured when host class, OS, or
   tool versions change); or `"none"` with an explicit `threshold_reason`.
5. **Unavailable devices (`B5`):**
   Never invent a number. Record `status: "blocked"`, `outcome: "blocked"`,
   `value: null`, and `blocked_reason`, then stop.
6. **Gates:**
   - Host-safe schema check (runs in `make check-fast` and `make check`):
     `make check-metrics-history`
   - Deterministic chart render and `HIST-02` parity check (runs in `make check-fast`):
     `make perf-charts` and `make check-perf-charts`
   - Commit-freshness `HIST-01` + floor-device `PERF-11` gate (for perf-gated pushes):
     `make check-device-perf`
