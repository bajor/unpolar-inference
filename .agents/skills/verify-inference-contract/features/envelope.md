# PreparationStamp and RuntimeSettings envelope (`MODEL-03`, `PERF-08`)

## Sub-features

- **5-field `PreparationStamp` guard (`MODEL-03`, `ADR-0064`):** inspects every
  `PreparationStamp` declaration under `Sources/**` to ensure it omits OS build
  and app build number fields (`osBuild`, `os_build`, `appBuildNumber`,
  `buildNumber`, `bundleVersion`) and binds at most 5 stored instance fields
  (`artifactDigest`, `ArtifactValidation` version, runtime binary digest,
  tokenizer digest, `n_ubatch`).
- **RuntimeSettings and llama.cpp guard (`PERF-08`):** rejects Swift assignments
  or initializer arguments enabling `use_extra_bufts` (or disabling
  `no_extra_bufts`), enabling `mlock`, disabling `use_mmap`, setting non-MMAP
  `load_mode`, enabling weight repacking (`GGML_CPU_REPACK=ON` or Swift flags),
  or configuring multi-sequence `llama_decode` (`n_seq_id[...] > 1` or
  `sequencesPerDecode > 1`).
- **Profile envelope YAML guard:** when `contract/profiles.yaml` exists, checks
  `load_mode: MMAP`, `use_extra_bufts: false`, `mlock: false`,
  `weight_repacking: false`, `flash_attn_type: disabled`, `lazy_mode: off`,
  `n_rs_seq: 0`, and `sequences_per_decode: 1` (tolerating `null` values before
  `078` qualification).

## How to get to it (user POV)

Before pushing changes to `Sources/ModelPreparation/**`,
`Sources/BasalRuntime/**`, `Sources/DecisionContract/**`, or
`contract/profiles.yaml`, run `verify_inference_contract.py envelope`.

## Driving it with `verify_inference_contract.py`

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py envelope
```

Expected passing output: `[envelope] OK (errors=0)`. On a forbidden stamp field
or runtime setting, exits `1` with `ERROR: MODEL-03: <path>:<line>: ...` or
`ERROR: PERF-08: <path>:<line>: ...`.

## Gotchas

- **Validation comparisons vs assignments:** defensive checks such as
  `if settings.useExtraBufts == true { throw ... }` use `==` and are allowed,
  whereas assignments (`= true`) or initializer calls (`useExtraBufts: true`)
  are rejected.
- **Pre-`069`/`070` checkouts:** before `RuntimeSettings` and `PreparationStamp`
  exist, `envelope` logs `not-yet-initialized` notes and exits `0`.
