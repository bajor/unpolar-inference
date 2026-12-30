# `decisions check` Fixture Readouts

## Sub-features

- `readout_all_finite` (`exact`, `boolean`, `threshold_pct: 0`) for each checked profile.
- `state_reuse_delta` (`max`, `prob`, `threshold_pct: 0`) comparing `sequence_copy` vs fresh decode.
- `reference_delta` (`max`, `prob`, `threshold_pct: 0`) comparing macOS Metal vs CPU reference.
- `trim_divergence` (`max`, `prob`, `threshold_pct: 0`) comparing derived `pico-t` exact token pieces vs parent `basal-omni-pico`.

## How to get to it (user POV)

An engineer or release operator runs `decisions check --manifest <release.json> --profile <profile> --report <out.json>`
against the pinned `macos-decision` and `ios-decision` manifests, then passes the
generated JSON reports to `tools/inference record-metrics-history`.

## Driving it with `tools/inference`

```sh
mkdir -p /tmp/metrics-history
BIN_DIR="$(swift build --disable-keychain --show-bin-path)"
"$BIN_DIR/decisions" check \
  --manifest "$MAC_MODEL_DIR/macos-decision.release.json" \
  --profile macos-decision \
  --contract-dir contract \
  --reference-bin "$BIN_DIR/decisions-reference" \
  --report /tmp/metrics-history/macos-check.json

"$BIN_DIR/decisions" check \
  --manifest "$IOS_MODEL_DIR/ios-decision.release.json" \
  --profile ios-decision \
  --contract-dir contract \
  --reference-bin "$BIN_DIR/decisions-reference" \
  --derivation-record "$MANIFESTS_DIR/pico-t-derivation-record.json" \
  --parent-model "$MAC_MODEL_DIR/basal-omni-pico-Q8_0.gguf" \
  --report /tmp/metrics-history/ios-check.json
```

Verify the resulting entry passes `make check-metrics-history` and contains each
value's reproducible `command` and `threshold_pct: 0`.

## Gotchas

- `decisions check --manifest` refuses symlinks and any unlisted files inside the
  release directory: keep `pico-t-derivation-record.json` outside `$IOS_MODEL_DIR`
  and remove any extra non-manifest files (such as `CALIBRATION.json` or
  `config.json`) from `$MAC_MODEL_DIR` before running `decisions check`.
- Never pass personal `/Users/...` paths inside `--decisions-check-command`; use
  repo-relative placeholders or release-tag commands so `A1` identifier scanning
  passes cleanly.
- Never record `decisions benchmark-quant` quality metrics (`flip_rate`, `ece`,
  `brier`) in `docs/measurements/history/`; `HIST-01` rejects them.
