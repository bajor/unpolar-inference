# Inference performance change detection

## Sub-features

- **Per-repo `source_commits["unpolar-inference"]` ancestry check:** reads
  `data/meta.json` in `unpolar-performance` and, when
  `source_commits["unpolar-inference"]` is seeded, verifies that it resolves as
  a commit and is an ancestor of current `HEAD` in
  `github.com/bajor/unpolar-inference`. Never attempts `git diff` against
  `unpolar-architecture`'s `source_commit`.
- **Pre-`066a`/`069a` and unseeded fallback:** when
  `source_commits["unpolar-inference"]` is not yet seeded, inspects uncommitted
  working-tree changes (`git status`) and optional unpushed commits
  (`origin/main..HEAD` only when `origin/main` is a valid ancestor of `HEAD`).
  Reports `not-yet-initialized` with exit `0` when no watched diffs exist and
  `contract/profiles.yaml`, `contract/VERSION`, and `docs/measurements/` do not
  exist yet; falls back to `contract/profiles.yaml` / `data/progress.json`
  value parity without deadlocking on a freshly merged `main`.
- **Watched-path scan with code exclusions:** matches changed paths against
  `PERF_WATCHED_PATHS` (`contract/profiles.yaml`, `contract/VERSION`,
  `bench/**`, `docs/measurements/**`, `licenses.yaml` only when the `llama-cpp`
  entry changes, and llama.cpp pin / build flag definitions outside `docs/`:
  `*.cmake`, `*.xcconfig`, `*.pin`, or `*.sh`/`*.json`/`*.yaml`/`*.yml`/`*.lock`
  files naming `llama` together with `pin`/`flag`/`build`/`xcframework`/`version`)
  and `ARCH_WATCHED_PATHS` (`docs/r2-engine-architecture.md`,
  `docs/r2-model-requirements.md`, `docs/diagrams/architecture.svg`), reading
  `../unpolar-performance/data/sync-manifest.json` to name the exact stale pages,
  conceptual SVG diagrams, and sync skill (`sync-engine-architecture` /
  `refresh-limits` -> `bro-visual-review` with `bro-model`).
  Explicitly excludes general `Sources/**`, `Tests/**`, `tools/tests/**`,
  `.agents/**`, `.claude/**`, and `Package.swift` so routine code PRs are not
  blocked on public `unpolar-performance` updates.

## How to get to it (user POV)

Before pushing a branch or merged `main` in `github.com/bajor/unpolar-inference`,
an agent or maintainer runs `verify_performance_sync.py detect` to learn whether
any engine profile cap, contract version, harness source, measurement record, or
llama.cpp pin/flag definition changed without syncing
`github.com/bajor/unpolar-performance`.

## Driving it with `verify_performance_sync.py`

```sh
python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py detect
```

Optional flags: `--repo-root <path>`, `--perf-root <path>`, `--branch-safe`.

- On feature branches (`HEAD != main`), `--branch-safe` still validates
  `source_commits["unpolar-inference"]` ancestry when seeded and defers
  watched-path sync until post-merge on `main` so unmerged SHAs never enter
  `unpolar-performance`.
- On `main` (or whenever `--branch-safe` is omitted), `detect` exits non-zero
  naming every unsynced watched path and the required `refresh-limits` /
  `data/progress.json` update steps.

## Gotchas

- **Do not diff against `source_commit`:** `data/meta.json`'s top-level
  `source_commit` belongs to `unpolar-architecture` and does not exist in
  `github.com/bajor/unpolar-inference`'s object database; always use
  `source_commits["unpolar-inference"]`.
- **Unrelated `licenses.yaml` edits:** `licenses.yaml` triggers `detect` only
  when the `id: llama-cpp` entry changes (such as its tag, source, or revision).
- **Routine Swift changes:** edits under `Sources/**`, `Tests/**`, and
  `Package.swift` are intentionally excluded from `detect` so ordinary engine
  PRs are not blocked until contract profiles, measurements, `bench/`, or
  llama.cpp pin/build flags change.
