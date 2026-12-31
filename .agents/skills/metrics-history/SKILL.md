---
name: metrics-history
description: Record current inference runnability and performance metrics with UTC timestamp, full measured commit, tool/OS versions, BUDGET-03 contract/profiles.yaml envelope citations, and per-value source commands and noise-band thresholds under docs/measurements/history/ for perf-gated local pushes (main, perf/*, bump/*, release) in github.com/bajor/unpolar-inference (HIST-01, PERF-11, HIST-02, tasks 069a and 078a, ADR-0092, ADR-0099). Runs task 078 bench/ qualification locally under tools/device-lock on floor-mobile (single device: iPhone Air first, iPad Air M3 fallback) and floor-mac (Metal + CPU reference), regenerates deterministic SVGs and index under docs/measurements/charts/ via make perf-charts in the same evidence commit, and verifies commit freshness and declared contract limits via make check-device-perf while keeping host-safe make check hardware-free on feature PRs. Never records model quality or model comparisons, never writes device identifiers, and records blocked values (with null value) and stops when a required device is unavailable.
---

# metrics-history (`github.com/bajor/unpolar-inference`)

Verification skill for `HIST-01`, `PERF-11`, and `HIST-02` metrics history recording,
declared-limit verification, and deterministic SVG chart rendering
(`069a`, `078a`, `ADR-0052`, `ADR-0064`, `ADR-0065`, `ADR-0070`, `ADR-0092`, `P01a`).

Every perf-gated local push (`main`, `perf/*`, `bump/*`, and release tags `v*`
touching measured engine paths; zero self-hosted GitHub Actions runners per `ADR-0092`)
runs task `078`'s `bench/` protocol locally under `tools/device-lock` on the required
physical floor devices (`floor-mobile` = `iPhone Air` first, `iPad Air M3`
fallback, single device per `ADR-0099`, plus `floor-mac` Metal build
and CPU reference), appends one JSON entry per required device and build under:

- **Entry path:** `docs/measurements/history/YYYY-MM-DD-HHMMSSZ-<device_or_host>[-<build>]-<sha7>.json`
- **Charts path:** `docs/measurements/charts/<profile>/<metric>.svg` and `docs/measurements/charts/README.md`

Entries hold **runnability and performance numbers only** — never model answer
quality (`accuracy`, `f1`, `ece`, `brier`, `flip_rate`, etc.), never model-to-model
comparisons, and never device identifiers (UUID, UDID, serial, hostname, email, or
`/Users/`/`/home/` paths).

## Launch

Build all host decision executables (`decisions`, `decisions-reference`, `bench`)
once from the root of `github.com/bajor/unpolar-inference` and verify
`contract/profiles.yaml` and existing history entries parse cleanly:

```sh
swift build --disable-keychain -Xswiftc -warnings-as-errors
python3 tools/inference check-contract-package
python3 tools/inference check-metrics-history
```

Resolve external model directories (never commit `.gguf` weights into git, `HYG-01`):

- Stock macOS default (`basal-omni-pico-Q8_0.gguf` + `macos-decision.release.json`):
  fetch via `python3 tools/inference fetch-model --dest "$MAC_MODEL_DIR"`, download
  `macos-decision.release.json` and `macos-decision.provenance.json` from
  `bundled-manifests-r1-c<contract_version>-r<rev>` (`gh release download`), and
  remove unlisted files (`CALIBRATION.json`, `config.json`) from `$MAC_MODEL_DIR`.
- Derived iOS default (`pico-t-Q8_0.gguf` + `ios-decision.release.json` +
  `pico-t-derivation-record.json`): download `pico-t-Q8_0.gguf`,
  `pico-t-tokenizer.json`, `basal.json`, `CALIBRATION.gguf.json`, and
  `chat_template.jinja` from release `picot-f13a8cd5-e2c70b02ac52-r1` (or via
  `python3 tools/inference fetch-model --picot-manifest <picot-asset-manifest.json> --dest "$IOS_MODEL_DIR"`
  using a pico-t release asset manifest with `release_tag` and `assets`), copy
  `tokenizer_config.json`, `ios-decision.release.json`, and
  `ios-decision.provenance.json` into `$IOS_MODEL_DIR`, and keep
  `pico-t-derivation-record.json` outside `$IOS_MODEL_DIR` in `$MANIFESTS_DIR`.

## Doctor

Run this read-only check before recording a history entry:

```sh
git status --short --branch
git rev-parse HEAD
python3 tools/inference check-contract-package
python3 tools/inference check-metrics-history
xcrun devicectl list devices 2>&1 || true
```

Doctor confirms:

1. No uncommitted edits exist on measured paths (`Sources/**` excluding the offline
   `Sources/perf-charts/` chart renderer, `contract/**`,
   `bench/**`, `Package.swift`, `Package.resolved`, `tools/llama/**`,
   `tools/trim_vocab.py`, `tools/generate_bundled_manifests.py`, `Makefile`).
2. `HEAD` is the exact full 40-char commit to measure (`MEASURED_COMMIT`).
3. `contract/profiles.yaml` passes `BUDGET-03` validation (`check-contract-package: PASS`).
4. Existing `docs/measurements/history/*.json` entries pass host-safe schema checks
   (`check-metrics-history: PASS`).
5. When physical mobile runs are required, one physical `floor-mobile` device
   (`iPhone Air` `iPhone18,4` first, falling back to `iPad Air 11-inch (M3)`
   `iPad15,3` per `ADR-0099`) is paired and reachable (connected over USB or
   local network). If neither physical mobile device is online/reachable,
   proceed to Drive step 4 (record blocked and stop).

## Drive

Follow the feature map under [features/README.md](features/README.md). Every value
recorded in `values[]` carries the shared `P01a` fields (`metric`, `statistic`,
`unit`, `value`, `workload`, `command`, `threshold_pct`, optional `baseline_record`,
`baseline_value`, `outcome`, `cause`).

### 1. Run commit-bound `decisions check` fixture readouts (finiteness, state-reuse delta, reference delta, trim divergence)

Set `MEASURED_COMMIT="$(git rev-parse HEAD)"`, create the temporary report directory, and run `tools/inference run-decisions-check` (which verifies clean measured paths on `HEAD`, runs `"$BIN_DIR/decisions" check`, and stamps `source_commit` + `reproducible_command` into the report JSON so stale reports from earlier commits are rejected):

- **macOS profile (`macos-decision` — `readout_all_finite`, `state_reuse_delta`, `reference_delta`):**
  ```sh
  MEASURED_COMMIT="$(git rev-parse HEAD)"
  OUT_DIR="/tmp/metrics-history-${MEASURED_COMMIT:0:7}"
  mkdir -p "$OUT_DIR"
  python3 tools/inference run-decisions-check \
    --profile macos-decision \
    --manifest "$MAC_MODEL_DIR/macos-decision.release.json" \
    --report "$OUT_DIR/macos-check.json"
  ```
- **iOS derived profile (`ios-decision` — `readout_all_finite`, `state_reuse_delta`, `trim_divergence`):**
  ```sh
  python3 tools/inference run-decisions-check \
    --profile ios-decision \
    --manifest "$IOS_MODEL_DIR/ios-decision.release.json" \
    --derivation-record "$MANIFESTS_DIR/pico-t-derivation-record.json" \
    --parent-model "$MAC_MODEL_DIR/basal-omni-pico-Q8_0.gguf" \
    --report "$OUT_DIR/ios-check.json"
  ```

Deterministic fixture readouts use `threshold_pct: 0` (identical inputs reproduce
the exact same value).

### 2. Record `contract/profiles.yaml` envelope values with `BUDGET-03` citations

`tools/inference record-metrics-history` automatically snapshots every cited
profile and envelope field from `contract/profiles.yaml` at `MEASURED_COMMIT`
(`engine_peak_mib`, `engine_load_increment_bytes`, `model`, `envelope.build`,
`n_seq_max`, `n_ctx`, `n_batch`, `n_ubatch`, `n_outputs_max`, `n_threads`,
`state_reuse`) into `envelope_snapshot`, preserving each value's exact `cites`
measurement record path as `source` (`BUDGET-03`, verified by `A2`).

### 3. Run `bench/` under `tools/device-lock` for required floor devices (078 protocol)

For every local `main`-bound, `perf/*`, `bump/*`, or release-tag push touching measured
engine paths (skipping `docs-only` changes), run task `078`'s `bench/` protocol locally
on **both** required physical floor devices (`floor-mobile` = single device:
`iPhone Air` first, `iPad Air M3` fallback per `ADR-0099`, plus
`floor-mac` Metal build and CPU reference) serialized by `tools/device-lock` (which
shares the per-device OS `flock` under `/tmp/unpolar-device-locks/` with task `017a`):

- **iOS real-load (`floor-mobile`: `iPhone Air` first, `iPad Air M3` fallback; acquires `tools/device-lock --device floor-mobile`):**
  ```sh
  tools/device-lock acquire --device floor-mobile -- \
    bench/scripts/run-ios-real-load-qualification.sh \
    --tabs 12-15 --posts 20 --filters 3-5 \
    --model-dir "$IOS_MODEL_DIR" \
    --out-dir "$OUT_DIR/ios-real-load"
  ```
- **iOS qualification (`floor-mobile`: `iPhone Air` first, `iPad Air M3` fallback; acquires `tools/device-lock --device floor-mobile`):**
  ```sh
  bench/qualification/ios/build_ios_qualification.sh \
    --model-dir "$IOS_MODEL_DIR" \
    --out-dir "$OUT_DIR/ios-qual-build"
  tools/device-lock acquire --device floor-mobile -- \
    python3 bench/qualification/ios/run_ios_qualification.py \
    --build-dir "$OUT_DIR/ios-qual-build" \
    --raw-out-dir "$OUT_DIR/ios-qual-raw" \
    --out-json "$OUT_DIR/ios-qual-summary.json"
  ```
- **macOS Metal + CPU reference qualification (`floor-mac`; acquires `tools/device-lock --device floor-mac`):**
  ```sh
  "$BIN_DIR/bench" render-qual-prompts \
    --model-dir "$MAC_MODEL_DIR" \
    --fixtures bench/fixtures/qualification-fixtures.json \
    --out "$OUT_DIR/mac-rendered-prompts.json"
  bench/qualification/macos/build_macos_qualification.sh \
    --variant metal --model-dir "$MAC_MODEL_DIR" --out-dir "$OUT_DIR/mac-qual-build"
  bench/qualification/macos/build_macos_qualification.sh \
    --variant cpu-ref --model-dir "$MAC_MODEL_DIR" \
    --rendered-prompts "$OUT_DIR/mac-rendered-prompts.json" \
    --out-dir "$OUT_DIR/mac-qual-build"
  tools/device-lock acquire --device floor-mac -- \
    python3 bench/qualification/macos/run_macos_qualification.py \
    --build-dir "$OUT_DIR/mac-qual-build" \
    --raw-out-dir "$OUT_DIR/mac-qual-raw" \
    --out-json "$OUT_DIR/mac-qual-summary.json"
  ```
- **Assemble the commit-bound combined `078` qualification report:**
  ```sh
  python3 bench/qualification/assemble_qualification_report.py \
    --ios-summary "$OUT_DIR/ios-qual-summary.json" \
    --mac-summary "$OUT_DIR/mac-qual-summary.json" \
    --ios-tokenizer "$IOS_MODEL_DIR/pico-t-tokenizer.json" \
    --mac-tokenizer "$MAC_MODEL_DIR/tokenizer.json" \
    --fixtures-json bench/fixtures/qualification-fixtures.json \
    --bench-bin "$BIN_DIR/bench" \
    --source-commit "$MEASURED_COMMIT" \
    --out-dir "$OUT_DIR/qual-assembled"
  ```

For timing and memory metrics, compute `threshold_pct` from at least three runs on
the same commit as the largest percent difference between the median and any single
run (`compute_noise_band_pct`), recomputed whenever host class, OS, or tool
versions change; or set `"threshold_pct": "none"` with an explicit
`"threshold_reason"`.

### 4. Unavailable device handling (never invent numbers)

During an explicit `main`, `perf/*`, `bump/*`, nightly, release, or `device-lab`
run, if a required physical device (`floor-mobile` — neither `iPhone Air` nor `iPad Air M3` available — or `floor-mac`)
is offline, locked, or unreachable, set `MEASURED_COMMIT` directly and run the
matching command for that device class:

- **Unavailable `floor-mobile` (`iPhone Air` and `iPad Air M3` both unreachable):**
  ```sh
  MEASURED_COMMIT="$(git rev-parse HEAD)"
  python3 tools/inference record-metrics-history \
    --measured-commit "$MEASURED_COMMIT" \
    --device-or-host floor-mobile \
    --hardware-model iPhone18,4 \
    --blocked-device "floor-mobile (iPhone Air and iPad Air M3) unreachable via devicectl" \
    --blocked-command 'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --tabs 12-15 --posts 20 --filters 3-5' \
    --stop-on-blocked
  ```
- **Unavailable `floor-mac`:**
  ```sh
  MEASURED_COMMIT="$(git rev-parse HEAD)"
  python3 tools/inference record-metrics-history \
    --measured-commit "$MEASURED_COMMIT" \
    --device-or-host floor-mac \
    --hardware-model Mac16,12 \
    --blocked-device "floor-mac host unavailable" \
    --stop-on-blocked
  ```

This writes a valid blocked entry (`status: "blocked"`, `outcome: "blocked"`,
`value: null`, `threshold_pct: "none"`, `threshold_reason: "..."`) with **zero
invented numbers** and exits with code `3`. **Stop immediately** and report the
blocked device rather than substituting a simulator or fabricating values.

### 5. Append entries, investigate threshold crossings, regenerate charts (`HIST-02`), and verify `PERF-11`

Record each required device and build in its own appended entry (never mix
`floor-mobile` device reports into a `floor-mac` entry, and never overwrite or
edit earlier entries; two runs on the same commit append distinct valid files):

- **Physical `floor-mobile` (`ios-cpu-blas`) qualification + `078p` real-load entry:**
  ```sh
  python3 tools/inference record-metrics-history \
    --measured-commit "$MEASURED_COMMIT" \
    --device-or-host floor-mobile \
    --build ios-cpu-blas \
    --qualification-report "$OUT_DIR/qual-assembled/report.json" \
    --qualification-bundle "$OUT_DIR/qual-assembled/bundle.json" \
    --ios-real-load-report "$OUT_DIR/ios-real-load/report.json"
  ```
  (If an unavailable-device check runs first, pass `--device-probe-cmd "<probe>"`
  so an offline device automatically appends a null-value blocked entry and exits
  with code `3` before recording.)
- **Physical `floor-mac` Metal (`macos-metal`) and CPU reference (`macos-cpu-ref`) entries:**
  ```sh
  python3 tools/inference record-metrics-history \
    --measured-commit "$MEASURED_COMMIT" \
    --device-or-host floor-mac \
    --build macos-metal \
    --qualification-report "$OUT_DIR/qual-assembled/report.json" \
    --qualification-bundle "$OUT_DIR/qual-assembled/bundle.json" \
    --decisions-check-report "macos-decision=$OUT_DIR/macos-check.json" \
    --decisions-check-report "ios-decision=$OUT_DIR/ios-check.json"
  python3 tools/inference record-metrics-history \
    --measured-commit "$MEASURED_COMMIT" \
    --device-or-host floor-mac \
    --build macos-cpu-ref \
    --qualification-report "$OUT_DIR/qual-assembled/report.json" \
    --qualification-bundle "$OUT_DIR/qual-assembled/bundle.json"
  ```
- **Optional `perf/*` exploration overrides (`ExperimentalEnvelopeOverride`):**
  Exclusively on `perf/*` exploration branches, pass `--experiment` and
  `--experiment-envelope-json <path>` to record `bench/`-only experimental
  envelope shapes (`PERF-11` rejects `experiment: true` on `main`, `bump/*`,
  and release tags).
- **Threshold crossing investigation (section 29.8.1 step 4):**
  When any metric moves past its `threshold_pct` (either slowdown or speedup)
  against its newest comparable `main` baseline (same device class, build, OS,
  and tool versions; a changed OS or tool records a new baseline without
  comparison), investigate the diff and rerun/profile per section 29.8.1 step 4
  and attach a substantive `cause` via `--causes-json`.

Regenerate deterministic charts (`make perf-charts`) and commit **only**
`docs/measurements/history/` + `docs/measurements/charts/` in one evidence-only
commit, then verify `HIST-01`, `HIST-02`, and `PERF-11`:

```sh
make perf-charts
git add docs/measurements/history/ docs/measurements/charts/
git commit -m "Record HIST-01/PERF-11 metrics history and HIST-02 charts for ${MEASURED_COMMIT:0:7}"
make check-metrics-history
make check-perf-charts
make check-device-perf
```

## Evidence

- Appended history entries:
  `docs/measurements/history/YYYY-MM-DD-HHMMSSZ-<device_or_host>[-<build>]-<sha7>.json`
- Regenerated deterministic SVG charts and index:
  `docs/measurements/charts/<profile>/<metric>.svg` and `docs/measurements/charts/README.md`
- Passing outputs of:
  - `make check-metrics-history` (`check-metrics-history: PASS`)
  - `make check-perf-charts` (`perf-charts: PASS`, `HIST-02` in `make check-fast`)
  - `make check-device-perf` (`check-device-perf: PASS`, `HIST-01` + `PERF-11`)

## Cleanup

Remove temporary scratch outputs under `/tmp/metrics-history-*` after committing
the appended entry under `docs/measurements/history/`. Never delete, rewrite, or
overwrite any committed file in `docs/measurements/history/`.

```sh
rm -rf /tmp/metrics-history-*
```

## Helpers

| Command | Purpose |
|---|---|
| `python3 tools/inference check-metrics-history` | Host-safe `HIST-01` schema, `A1` identifier/quality/comparison ban, and `A2` `BUDGET-03` envelope citation check (also runs in `make check-fast-portable` / `make check`) |
| `make check-metrics-history` | Make wrapper for host-safe schema check |
| `make check-device-perf` | Commit-freshness `HIST-01` + `PERF-11` gate (floor devices `floor-mobile` + `floor-mac`, `contract/profiles.yaml` declared bounds, and noise-threshold `cause`) |
| `make perf-charts` | Render deterministic SVGs (`docs/measurements/charts/<profile>/<metric>.svg`) and `README.md` from `docs/measurements/history/` |
| `make check-perf-charts` | `HIST-02` byte-for-byte chart parity gate (runs in `make check-fast` on macOS; portable `check-perf-charts-portable` runs in `ubuntu-latest` CI) |
| `tools/device-lock acquire --device <floor-mobile\|floor-mac> -- <cmd>` | Shared per-device OS `flock` wrapper serialized with `017a` product device runs |
| `python3 tools/inference record-metrics-history ...` | Assemble, validate, attach ancestor baselines, and append a new `docs/measurements/history/*.json` entry (supports `--qualification-report`, `--build`, `--experiment`, and `--blocked-device` + `--stop-on-blocked`) |

## Stop Conditions

- **No quality metrics or model comparisons (`HIST-01`):** never record accuracy,
  F1, ECE, Brier, flip rate, perplexity, or any comparison between models.
- **No device identifiers (`A1`):** never write UDIDs, UUIDs, serial numbers,
  hostnames, emails, or `/Users/`/`/home/` paths into an entry.
- **Unavailable device (`B5`):** never invent a number or substitute a simulator;
  record the device's values as `blocked` (`value: null`) with `--stop-on-blocked`
  and stop.
- **Append-only history (`B4`):** never replace or delete an earlier entry on the
  same commit; every run appends a new file.
