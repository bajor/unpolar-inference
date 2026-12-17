# Verification features: verify-performance-sync

Feature map for [`verify-performance-sync`](../SKILL.md). Each file describes
one cross-repository sync invariant between `github.com/bajor/unpolar-inference`
and `github.com/bajor/unpolar-performance`.

## Feature index

| Feature | Command | Covers |
|---|---|---|
| [change-detection.md](change-detection.md) | `verify_performance_sync.py detect` | Detects watched inference performance diffs relative to `source_commits["unpolar-inference"]` (or `not-yet-initialized` pre-`066a`/`069a`) |
| [links-and-parity.md](links-and-parity.md) | `verify_performance_sync.py links` / `parity` | Validates GitHub links, `contract/profiles.yaml` caps and citations, and `data/progress.json` optimization/runtime parity |
| [site-and-refresh.md](site-and-refresh.md) | `verify_performance_sync.py site` | Runs `make check` in `unpolar-performance`, checks git cleanliness, and guides `refresh-limits` without blocking on `PERF-12` |
