# Site validation and refresh-limits workflow

## Sub-features

- **Site build and integrity check:** runs `make check` inside
  `unpolar-performance` (`unittest`, `scripts/check_reports.py --reports-dir`,
  `scripts/build.py --check`, `scripts/check_site.py ./site`) with repository
  `GIT_*` hook variables scrubbed so nested git invocations stay isolated.
- **Clean and pushed sibling check:** inspects `git status --porcelain` and
  commits ahead of `origin/main` (or `@{u}`) in `unpolar-performance`. Fails
  strictly on `main`; with `--branch-safe` on feature branches, logs `WARN`
  for a dirty sibling tree and `INFO` for unpushed perf commits.
- **Advisory `PERF-12` boundary:** never runs
  `check_reports.py --covers unpolar-inference <sha>` or blocks pre-push on
  `perf-report` (`reports/metrics/unpolar-inference.csv`), honoring `ADR-0064`
  decision 16, `066g`, and `P01a`.

## How to get to it (user POV)

Before pushing `main` in `github.com/bajor/unpolar-inference`, an agent
confirms that `unpolar-performance` builds cleanly, passes all site tests, and
has no unpublished local edits waiting on disk.

## Driving it with `verify_performance_sync.py`

```sh
python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py site
```

Pass `--branch-safe` on feature branches (`HEAD != main`).

## Gotchas

- **`make build` must precede `make check`:** editing `src/*.html` or `data/*`
  in `unpolar-performance` without running `make build` causes
  `scripts/build.py --check` to fail.
- **Updating `data/plan.json` requires `make pdf`:** `make check` verifies the
  SHA-256 of `src/plan-a4.pdf` against `src/plan-a4.html`.
- **Never copy `unpolar-performance` report helpers here:** report generation
  helpers live solely in `github.com/bajor/unpolar-performance/scripts/`.
