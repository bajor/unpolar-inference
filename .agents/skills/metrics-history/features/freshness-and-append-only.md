# Commit Freshness and Append-Only History

## Sub-features

- Host-safe `make check` / `make check-metrics-history`: validates schema, `A1`,
  and `A2` of all existing entries without failing feature PRs on missing fresh
  entries (`B1`).
- Commit-freshness `make check-device-perf`: enforces `HIST-01` freshness for
  perf-gated runs (`main`, `perf/*`, `bump/*`, nightly, release, `device-lab`)
  (`B1`–`B4`).
- Evidence-only commits (`docs/measurements/history/**`, `docs/measurements/charts/**`)
  keep the newest entry valid (`B3`).
- Multiple runs on the same commit append distinct files and remain valid (`B4`).

## How to get to it (user POV)

On ordinary feature branches, `make check` and `.githooks/pre-push` stay fast and
host-safe. On perf-gated runs, `make check-device-perf` fails if no fresh entry
names the current measured commit, if the newest entry names another/parent commit,
or if a measured path changed after the newest entry.

## Driving it with `tools/inference`

```sh
make check-metrics-history
make check-device-perf
```

## Gotchas

- Commit the appended `docs/measurements/history/*.json` file in its own
  evidence-only commit after the measured commit; committing a history entry inside
  a commit that also modifies `Sources/**` or `contract/**` makes that commit
  itself the new measured commit and fails freshness (`B2`).
- Never overwrite an earlier file when running a second measurement on the same
  commit; `record-metrics-history` automatically allocates a unique filename.
