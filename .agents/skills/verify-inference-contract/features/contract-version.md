# Contract version parity (`MODEL-08`)

## Sub-features

- **Pre-`066a` graceful handling:** when `contract/VERSION` does not yet exist
  on the base ref (`origin/main`), reports `not-yet-initialized` and exits `0`
  (or validates the newly introduced positive integer if `contract/VERSION` is
  being added for the first time) so `066` is never blocked before `066a`.
- **Mandatory version bump on contract and format-2 diffs:** once
  `contract/VERSION` exists on `origin/main`, detects committed, staged,
  unstaged, and untracked changes under `contract/**` (excluding
  `contract/VERSION`) or `BasalRuntime` format-2 rule files/diffs and fails
  unless `contract/VERSION` is strictly greater than the base integer.
- **Monotonicity and validity:** rejects deleted, non-integer, zero, negative,
  or decremented `contract/VERSION` values.

## How to get to it (user POV)

Before pushing a branch that edits `contract/**` or `Sources/BasalRuntime/**`,
the developer or agent runs `verify_inference_contract.py contract-version` (or
`all` via `.githooks/pre-push`) to confirm `contract/VERSION` was bumped.

## Driving it with `verify_inference_contract.py`

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py contract-version
```

Pass `--base <ref>` to compare against an explicit base commit or branch instead
of `origin/main`.

Expected passing output: `[contract-version] OK (errors=0)` (with a
`not-yet-initialized` note before `066a`). On an unbumped `contract/` or
format-2 edit, exits `1` with
`ERROR: MODEL-08: contract/VERSION in ... must be bumped above ...`.

## Gotchas

- **Stale `origin/main`:** run `git fetch origin` before pushing so the local
  `origin/main` ref reflects the latest merged `contract/VERSION`.
- **Unrelated `BasalRuntime` edits:** non-format-2 adapter changes (such as
  privacy manifest metadata) do not require a `contract/VERSION` bump, whereas
  any edit touching format-2 prompt rendering, option codes, neutralization,
  calibration, or readout does.
