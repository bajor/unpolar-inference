# Floor-Device Limits (`PERF-11`) and Deterministic Charts (`HIST-02`)

## Sub-features

- `PERF-11` (`make check-device-perf` and local `.githooks/pre-push` on `main`,
  `perf/*`, `bump/*`, and `v*` tags touching measured engine paths; validated
  portably on `ubuntu-latest` CI with zero self-hosted runners per `ADR-0092`):
  - Requires fresh entries on `floor-mac` AND one physical `floor-mobile`
    device (`iPhone Air` first, `iPad Air M3` fallback per `ADR-0065`/`ADR-0099`;
    `floor-mobile`, `floor-ipad`, or `floor-iphone`).
  - Fails any value exceeding `contract/profiles.yaml` declared bounds
    (`engine_peak_mib`, `model_artifact_mib`, envelope shapes, binary digests)
    at the measured commit, allowing `experiment: true` exclusively on `perf/*`.
  - Fails any value moving past `threshold_pct` (either direction) without a
    substantive `cause` investigated per section 29.8.1 step 4.
  - Fails any blocked entry rather than silently skipping an unavailable device.
- `HIST-02` (`make perf-charts` and `make check-perf-charts` in `make check-fast`):
  - Renders byte-identical SVGs (`docs/measurements/charts/<profile>/<metric>.svg`)
    and `docs/measurements/charts/README.md` from `docs/measurements/history/` alone
    using the stdlib-only Swift `perf-charts` executable.
  - Draws declared bounds strictly from `contract/profiles.yaml` at the measured
    commit with zero product budgets (`124`, `115`, `180`, `730`, `5,000 ms`).

## Driving it

```sh
make perf-charts
make check-perf-charts
make check-device-perf
```

## Local `floor-mac` Safari Hygiene

When running `bench/qualification/macos/run_macos_qualification.py` locally:
- Keep Safari awake (`caffeinate -dimsu`) and close stale `127.0.0.1:41975` tabs
  between steps so macOS Safari does not suspend backgrounded WebContent tabs.
- Verify `pluginkit -m -A -D -v -i org.unpolar.MacOSMetalProbe.Extension` lists
  only the current build's `active/MacOSMetalProbe.app` before starting.
