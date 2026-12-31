# `bench/` Metrics, Noise Bands, and Unavailable Devices

## Sub-features

- Recording `bench/` physical measurements (`--ios-real-load-report` or `--values-json`)
  with >= 3-run noise-band `threshold_pct` (largest percent deviation from median)
  or `"none"` with `threshold_reason`.
- Recording unavailable devices as `blocked` (`status: "blocked"`, `outcome: "blocked"`,
  `value: null`, `blocked_reason: "<reason>"`) and stopping immediately (`B5`).
- Enforcing logical host/device classes (`floor-mobile`, `floor-mac`, etc.) with
  zero raw device identifiers (`A1`).

## How to get to it (user POV)

When a change touches a measured engine or harness path, the operator runs the
device harness (`bench/scripts/run-ios-real-load-qualification.sh`,
`bench/qualification/ios/run_ios_qualification.py`, or
`bench/qualification/macos/run_macos_qualification.py`) and appends the results.
When the target device is unavailable during a required run, the operator records
a blocked entry and stops.

## Driving it with `tools/inference`

Record a fresh `floor-mobile` real-load report as its own entry (bound to
`source_commit == MEASURED_COMMIT` and `device_class == floor-mobile`):

```sh
python3 tools/inference record-metrics-history \
  --measured-commit "$(git rev-parse HEAD)" \
  --device-or-host floor-mobile \
  --ios-real-load-report /tmp/metrics-history/ios-real-load/report.json
```

Record a blocked device and exit with code `3`:

```sh
python3 tools/inference record-metrics-history \
  --measured-commit "$(git rev-parse HEAD)" \
  --device-or-host floor-mobile \
  --hardware-model iPhone18,4 \
  --blocked-device "floor-mobile (iPhone Air and iPad Air M3) offline" \
  --stop-on-blocked
```

Validate schema on the blocked entry:

```sh
make check-metrics-history
```

## Gotchas

- Never substitute an iOS Simulator for physical `floor-mobile` (`iPhone Air`
  first, `iPad Air M3` fallback per `ADR-0099`) measurements.
- A blocked entry with a non-null `value` fails `HIST-01` immediately.
- Putting a CoreDevice UUID or Apple UDID anywhere in the entry fails `A1`.
