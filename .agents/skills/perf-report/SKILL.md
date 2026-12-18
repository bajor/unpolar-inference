---
name: perf-report
description: Use on an advisory/weekly cadence or after optimization pushes in github.com/bajor/unpolar-inference to record a PERF-12 performance report in github.com/bajor/unpolar-performance using its shared helpers with --repo unpolar-inference. Cites every value of every docs/measurements/history/ entry (failing runs included), lists every commit under Changes, explains regressions and improvements from recorded cause fields with reproducible commands, names budget-cited records from contract/profiles.yaml in Path, verifies with make check-perf-reports, and pushes to unpolar-performance only after unpolar-inference's push succeeds. Never runs benchmarks and carries no copy of unpolar-performance helpers.
---

# perf-report

Advisory post-push performance reporting skill for `github.com/bajor/unpolar-inference`
(gate `PERF-12`, architecture `ADR-0064` decision 16, task `P01a`, and task `066g`).

Reports land in `github.com/bajor/unpolar-performance` under
`reports/unpolar-inference/` and `reports/metrics/unpolar-inference.csv` and are
listed at <https://bajor.github.io/unpolar-performance/raporty.html>. This skill
runs on a manual or weekly advisory cadence: `make check-perf-reports` never runs
in `.githooks/pre-push` or GitHub Actions PR builds.

## Launch

Resolve `PERF_REPO` from `UNPOLAR_PERFORMANCE_REPO` or the single sibling
checkout beside the main repository (using `git rev-parse --git-common-dir` so
linked worktrees never clone a duplicate copy), cloning once if absent:

```sh
if [ -n "${UNPOLAR_PERFORMANCE_REPO:-}" ]; then
  PERF_REPO="$UNPOLAR_PERFORMANCE_REPO"
else
  COMMON_DIR="$(git rev-parse --path-format=absolute --git-common-dir)"
  PERF_REPO="$(dirname "$(dirname "$COMMON_DIR")")/unpolar-performance"
fi
if [ ! -d "$PERF_REPO/.git" ] && [ ! -f "$PERF_REPO/.git" ]; then
  git clone https://github.com/bajor/unpolar-performance.git "$PERF_REPO"
fi
```

Before writing anything, fetch `origin` and stop immediately if `"$PERF_REPO"`
is not on `main` or has uncommitted/untracked changes or unpushed local commits
this skill did not make:

```sh
git -C "$PERF_REPO" fetch origin
if [ "$(git -C "$PERF_REPO" rev-parse --abbrev-ref HEAD)" != "main" ]; then
  echo "PERF-12: STOP — $PERF_REPO is not checked out on main" >&2
  exit 1
fi
if [ -n "$(git -C "$PERF_REPO" status --porcelain)" ]; then
  echo "PERF-12: STOP — $PERF_REPO has uncommitted or untracked changes" >&2
  exit 1
fi
if [ "$(git -C "$PERF_REPO" rev-list --count origin/main..HEAD)" -gt 0 ]; then
  echo "PERF-12: STOP — $PERF_REPO has unpushed local commits ahead of origin/main" >&2
  exit 1
fi
```

Execute the exact Drive sequence below using `unpolar-performance`'s own helpers
with `--repo unpolar-inference` (this repository carries no copy of those
helpers). Commit in `"$PERF_REPO"` and push/merge that commit **only after
`unpolar-inference`'s own push to `origin` succeeds**, so a published report
never names a commit the remote lacks.

## Doctor

Run these read-only checks before recording a report:

```sh
if [ -n "${UNPOLAR_PERFORMANCE_REPO:-}" ]; then
  PERF_REPO="$UNPOLAR_PERFORMANCE_REPO"
else
  COMMON_DIR="$(git rev-parse --path-format=absolute --git-common-dir)"
  PERF_REPO="$(dirname "$(dirname "$COMMON_DIR")")/unpolar-performance"
fi
git remote get-url origin
git -C "$PERF_REPO" remote get-url origin
git -C "$PERF_REPO" fetch origin
git -C "$PERF_REPO" status --short --branch
git -C "$PERF_REPO" rev-list --count origin/main..HEAD
git -C "$PERF_REPO" rev-list --count HEAD..origin/main
git -C "$PERF_REPO" push --dry-run origin origin/main:refs/heads/main
LAST_END="$(python3 "$PERF_REPO/scripts/check_reports.py" --last-end unpolar-inference)"
TARGET_SHA="$(git rev-parse --verify "${REPORT_COMMIT:-HEAD}^{commit}")"
echo "next range (local HEAD): ${LAST_END}..${TARGET_SHA}"
```

Doctor must verify all four items before proceeding:

1. This repository's `origin` points to `github.com/bajor/unpolar-inference`.
2. `"$PERF_REPO"` exists, is on `main`, its `origin` points to
   `github.com/bajor/unpolar-performance`, its working tree is clean, and it has
   `0` unpushed local commits ahead of `origin/main` (if behind `origin/main`,
   `Drive` step 1 fast-forwards `main` before reading the final `LAST_END`).
3. Push access to `github.com/bajor/unpolar-performance` succeeds (`--dry-run`
   against `origin/main:refs/heads/main`, so a behind local `main` does not
   cause a false non-fast-forward error).
4. Prints the next range `<last_end>..<TARGET_SHA>` (`root..<TARGET_SHA>`
   for the first report) for `unpolar-inference`.

If any check fails, stop and report the exact failure without editing either
repository.

## Drive

Follow these steps in exact order on every advisory reporting run (never run any
benchmark, CLI check, or device harness inside this skill — cite only existing
entries already committed under `docs/measurements/history/`):

1. **Run Doctor, fast-forward `"$PERF_REPO"`, and fix `TARGET_SHA`:**
   Run the Doctor commands above
   (`TARGET_SHA="$(git rev-parse --verify "${REPORT_COMMIT:-HEAD}^{commit}")"`).
   Once Doctor confirms a clean tree on `main` with `0` unpushed commits,
   fast-forward `"$PERF_REPO"` to `origin/main` before collecting facts:
   ```sh
   git -C "$PERF_REPO" checkout main
   git -C "$PERF_REPO" merge --ff-only origin/main
   ```
2. **Collect range facts (read-only):**
   ```sh
   python3 "$PERF_REPO/scripts/report_facts.py" --repo unpolar-inference --source . --to "$TARGET_SHA"
   ```
   Inspect `range_from`, `range_to`, `author_date_utc`, `commits` (oldest first,
   with subjects, messages, changed paths, and `checkpoint_id`), `added_records`
   under `docs/measurements/history/`, and `budget_cited_records` referenced by
   `contract/profiles.yaml`.
3. **Write metrics rows with the shared helper (never by hand):**
   - If `added_records` is non-empty:
     ```sh
     python3 "$PERF_REPO/scripts/report_metrics.py" --repo unpolar-inference --source . --to "$TARGET_SHA"
     ```
     This records **every value of every entry** added in the range under
     `docs/measurements/history/` (written by `metrics-history`, task `069a`),
     **failing runs included** (never a selection and never only the newest
     entry): numerical-validity fixture readouts reported by `decisions check`
     (architecture section 29.7) and `bench/` device results, each with its
     recorded `threshold_pct`, `baseline_record`, `baseline_value`, `delta_pct`,
     and `outcome`. Unmeasurable values emit `blocked: <reason>`.
   - Envelope values in `contract/profiles.yaml` are settings, not measured
     results: never turn them into CSV rows; instead, `## Path` names every
     budget-cited record (`budget_cited_records`) the range added (`BUDGET-03`).
   - If `added_records` is empty:
     ```sh
     python3 "$PERF_REPO/scripts/report_metrics.py" --repo unpolar-inference --source . --to "$TARGET_SHA" \
       --no-record-reason "no metrics history yet"
     ```
     Until task `069a` writes `docs/measurements/history/` entries, use the
     exact reason `no metrics history yet` so the range gets one row
     `no record: no metrics history yet` with verdict `none`. After `069a`, pass
     the concise factual reason (for example, `docs-only or tooling range with no history entry`).
   - Do not execute any benchmark or measurement command in this skill.
4. **Render SVG charts with the shared helper:**
   ```sh
   python3 "$PERF_REPO/scripts/report_charts.py" --repo unpolar-inference
   ```
   Charts are black-and-white SVGs under `reports/unpolar-inference/charts/`.
   Never add screenshots, PNG/JPG images, or hand-edited charts.
5. **Write `reports/unpolar-inference/<YYYY-MM-DD>-<to7>.md` in `"$PERF_REPO"`:**
   Use the UTC author date of `range_to` (`YYYY-MM-DD`) and its first 7 hex
   characters (`<to7>`). Follow `"$PERF_REPO/reports/README.md"` strictly:
   - Header: H1 title plus **only** these two lines:
     - `- Range: unpolar-inference <from_sha_or_root>..<to_sha>`
     - `- Records: <N> records, <M> rows` (`N` = distinct cited record paths;
       `0` for a `no record` range)
   - Exact six `##` sections in exact order, and **no other section** (never add
     token usage, agent cost, commit counts, code size, gate results, or review
     findings):
     1. `## Path`: `None` or at most 8 tagged bullets in chronological order
        citing commits and row IDs, and naming every `budget_cited_records` path
        added in the range (`BUDGET-03`, `contract/profiles.yaml`).
     2. `## Changes`: every commit of the range, oldest first, with its short
        SHA, subject, optional Entire checkpoint ID, what changed and why tagged
        `**[verified]**` with the SHA, and the row IDs of records that measured
        it or `no record measured it`. Consecutive commits with one purpose may
        share a bullet that names every SHA.
     3. `## Regressions`: `None` or one `###` write-up per group of `regression`
        rows. Every `regression` row MUST appear on `- Rows:` of **exactly one**
        write-up, and `- Rows:` MUST list only `regression` rows.
     4. `## Improvements`: `None` or one `###` write-up per group of
        `improvement` rows, following the same rules.
     5. `## Failed and blocked`: `None` or every `fail` / `blocked` record and
        row (failing runs before a fix included, naming the fixing commit if in
        the range).
     6. `## Charts`: `None` or Markdown image links `![label](charts/<file>.svg)`
        for the helper-drawn SVG charts added or redrawn.
   - Each `###` write-up under `## Regressions` or `## Improvements` starts with
     exact four lines:
     - `- Rows:` row IDs explained by this write-up.
     - `- Commits:` attributed commit(s) tagged `**[verified]**` (when a cited
       record's `cause` proves it or it is the sole non-evidence commit in the
       span) or `**[interpretation]**`, or `unknown` with the baseline-measured
       and measured commits; an attributed commit from an earlier range links
       the report whose `## Changes` names it.
     - `- Why:` taken from each `docs/measurements/history/` entry's recorded
       `cause` (written by task `078a` / `PERF-11` for any change past the noise
       threshold) tagged `**[verified]**`, tagging any additional diff reading
       `**[interpretation]**`, or `unknown` with what was tried.
     - `- Reproduce:` inline commands (never a fenced block) that check out the
       baseline-measured commit, the measured commit, and each attributed commit
       (with its parent) and run each cited value's `command`.
   - Optional excerpts: fenced code block of at most 20 contiguous lines copied
     unchanged from its source named on the line immediately above it
     (`Source: git show <sha> -- <path>`, `Source: <path> at <sha>`,
     `Source: record <record_path>`, or `Source: profile <profile_path>` from a
     cited record's `cause`), with a language info string (never `text`) and
     zero identifiers (no email, `/Users/` or `/home/` path, UUID, or device
     identifier).
6. **Validate against this checkout and rebuild the site:**
   ```sh
   make check-perf-reports PERF_REPO="$PERF_REPO" REPORT_COMMIT="$TARGET_SHA"
   make -C "$PERF_REPO" build && make -C "$PERF_REPO" check
   ```
   Both commands must exit `0` with zero errors.
7. **Commit and push in `unpolar-performance` only after `unpolar-inference` is pushed:**
   Verify `git fetch origin && git branch -r --contains "$TARGET_SHA" | grep -Eq '^[[:space:]]*origin/'`,
   then commit the new report, updated `reports/metrics/unpolar-inference.csv`,
   charts, and rebuilt `site/` in `"$PERF_REPO"` and publish/merge to
   `github.com/bajor/unpolar-performance` `main`.

## Evidence

- Published report: `reports/unpolar-inference/<YYYY-MM-DD>-<to7>.md` in
  `github.com/bajor/unpolar-performance`.
- Metrics rows: `reports/metrics/unpolar-inference.csv` (19 fixed columns
  written only by `scripts/report_metrics.py`).
- Charts: `reports/unpolar-inference/charts/*.svg` (written only by
  `scripts/report_charts.py`).
- Rebuilt index: `site/raporty.html` linking the report and its charts.
- Passing outputs from `make check-perf-reports` (`PERF-12`) and
  `make -C "$PERF_REPO" check`.

## Cleanup

Leave `github.com/bajor/unpolar-inference` completely untouched (this skill
writes only inside `unpolar-performance`). Remove any temporary scratch files
outside both repositories; never rewrite or delete a published report in
`unpolar-performance`.

## Helpers

All helpers live exclusively in `github.com/bajor/unpolar-performance` (never
copied into `unpolar-inference`):

| Command | Purpose |
|---|---|
| `python3 "$PERF_REPO/scripts/check_reports.py" --last-end unpolar-inference` | Print last covered `unpolar-inference` commit SHA or `root` |
| `python3 "$PERF_REPO/scripts/report_facts.py" --repo unpolar-inference --source . --to "$TARGET_SHA"` | Extract commits, checkpoint IDs, added history entries, and budget-cited records |
| `python3 "$PERF_REPO/scripts/report_metrics.py" --repo unpolar-inference --source . --to "$TARGET_SHA"` | Idempotently write fixed-column CSV rows for every value of every added history entry |
| `python3 "$PERF_REPO/scripts/report_charts.py" --repo unpolar-inference` | Render black-and-white SVG charts from `reports/metrics/unpolar-inference.csv` |
| `make check-perf-reports` | Advisory `PERF-12` check running `scripts/check_reports.py --covers unpolar-inference <TARGET_SHA> --source .` |
| `make -C "$PERF_REPO" build && make -C "$PERF_REPO" check` | Rebuild `raporty.html` and validate all report chains, tests, and site links |

## Stop Conditions

- **Dirty or ahead `unpolar-performance` checkout:** stop immediately if
  `"$PERF_REPO"` has uncommitted/untracked changes or unpushed local commits
  this skill did not make.
- **Unpushed `unpolar-inference` commit:** never push a report to
  `unpolar-performance` before `TARGET_SHA` is pushed to
  `github.com/bajor/unpolar-inference`.
- **No measurements here:** never run `bench/`, `decisions check`, `xcodebuild`,
  or any benchmark inside `perf-report`; cite only entries already committed
  under `docs/measurements/history/`.
- **No estimates or non-performance sections:** no value a command cannot
  reproduce (`blocked: <reason>` when unmeasurable), and no commit counts, code
  size, gate results, review findings, or agent/token cost sections or columns.
- **No local helper copies and no report rewrites:** never copy
  `unpolar-performance/scripts/*` into `unpolar-inference`, and never rewrite a
  published report (corrections land as a new report).

## Report

Summarize the run with:

| Item | Value |
|---|---|
| Range | `unpolar-inference <from>..<to>` |
| Records & rows | `<N> records, <M> rows` (`no record` if 0) |
| Budget-cited records | `<list or none>` |
| Report path | `reports/unpolar-inference/<YYYY-MM-DD>-<to7>.md` |
| `make check-perf-reports` | `PASS` |
| `unpolar-performance` commit / ref | `<sha / trail-or-pr URL>` |
