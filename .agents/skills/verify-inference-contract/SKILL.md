---
name: verify-inference-contract
description: Verify before pushing github.com/bajor/unpolar-inference that contract/VERSION parity (MODEL-08), Metal-free iOS slices (PERF-08), DecisionContract/ModelAdmission core purity (PURE-01), 5-field PreparationStamp and MMAP RuntimeSettings invariants (MODEL-03, PERF-08), and consumer/weight/HF/suppression isolation (ADR-0052, ADR-0067, HYG-01, LINT-01) hold. Use before every push, PR, or Entire trail change in github.com/bajor/unpolar-inference.
---

# Verify inference contract (`github.com/bajor/unpolar-inference`)

Mandatory pre-push verification skill for `github.com/bajor/unpolar-inference` (`066k`).
Enforces every rule under `## Hard Inference Guardrails (NEVER VIOLATE)` in root
`AGENTS.md` before changes leave the local checkout:

- `contract-version` (`MODEL-08`, `REL-02`): any diff under `contract/**` or
  `BasalRuntime` format-2 rules vs `origin/main` increments `contract/VERSION`
  (pre-`066a` checkouts without `contract/VERSION` on `origin/main` report
  `not-yet-initialized` and exit `0`).
- `ios-no-metal` (`PERF-08`): iOS/iPadOS build scripts, `Package.swift`,
  `contract/profiles.yaml`, and XCFramework slices never set `GGML_METAL=ON`,
  link `Metal`, or embed `.metallib`.
- `purity` (`PURE-01`): `DecisionContract` and `ModelAdmission` never import
  `llama`, `Metal`, `Foundation`, clocks, randomness, or file/network IO.
- `envelope` (`MODEL-03`, `PERF-08`): `PreparationStamp` binds at most the 5
  `ADR-0064` fields (never `OS build` or `app build number`), and
  `RuntimeSettings` / `contract/profiles.yaml` reject `use_extra_bufts`, weight
  repacking, `mlock`, non-MMAP loads, and multi-sequence `llama_decode`.
- `isolation` (`ADR-0052`, `ADR-0067`, `HYG-01`, `LINT-01`): zero consumer
  references (`github.com/bajor/unpolar`, `unpolar-training`, `unpolar-premium`),
  zero committed `.gguf` weights, zero R1 Hugging Face upload commands, and zero
  inline lint/type suppressions or git bypass flags.

## Launch

Run from the root of `github.com/bajor/unpolar-inference`:

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py all \
  --evidence-dir /tmp/verify-inference-contract-proof
```

Run the 1:1 `AGENTS.md` guardrail self-test against positive and negative
disposable fixtures (without mutating repository state):

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py --self-test
```

Individual subcommands: `doctor`, `contract-version`, `ios-no-metal`, `purity`,
`envelope`, `isolation`, or `all`. Optional flags: `--repo-root <path>`,
`--base <git-ref>` (default `origin/main`), `--evidence-dir <path>`.

## Doctor

Verify `git`, working tree health, `Package.swift`, pure-core target
directories, and root `AGENTS.md` hard-guardrails presence:

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py doctor
```

Expected: `[doctor] OK (errors=0)`. Pre-`066a` checkouts log
`not-yet-initialized` notes for absent `contract/VERSION` and
`contract/profiles.yaml` while exiting `0`.

## Drive

Follow the feature map under [features/README.md](features/README.md):

1. **Contract version parity (`MODEL-08`):**
   [features/contract-version.md](features/contract-version.md) ->
   `verify_inference_contract.py contract-version`
2. **iOS Metal-free guard (`PERF-08`):**
   [features/ios-no-metal.md](features/ios-no-metal.md) ->
   `verify_inference_contract.py ios-no-metal`
3. **Core purity (`PURE-01`):**
   [features/purity.md](features/purity.md) ->
   `verify_inference_contract.py purity`
4. **PreparationStamp & RuntimeSettings envelope (`MODEL-03`, `PERF-08`):**
   [features/envelope.md](features/envelope.md) ->
   `verify_inference_contract.py envelope`
5. **Consumer, weights, HF upload, and suppression isolation (`ADR-0052`, `ADR-0067`, `HYG-01`, `LINT-01`):**
   [features/isolation.md](features/isolation.md) ->
   `verify_inference_contract.py isolation`

## Evidence

Pass `--evidence-dir /tmp/verify-inference-contract-proof` to `all` after your
final edit (`.githooks/pre-push` honors `UNPOLAR_PROOF_DIR`, or isolates git
worktrees under `/tmp/unpolar-proof-<worktree>/verify-inference-contract-proof`).
Recorded stdout and `<dir>/report.json` / `<dir>/summary.md` must show:

- `[doctor] OK (errors=0)`
- `[contract-version] OK (errors=0)`
- `[ios-no-metal] OK (errors=0)`
- `[purity] OK (errors=0)`
- `[envelope] OK (errors=0)`
- `[isolation] OK (errors=0)`
- `Overall: PASS (total_errors=0)`

Record the command, checked commit SHA, and pass summary (plus `--self-test`
result when editing contract checks) in the Entire trail or PR body.

## Cleanup

All subcommands and `--self-test` are strictly read-only on the repository
working tree (`--self-test` runs inside an auto-cleaned `TemporaryDirectory`).
If you created manual disposable negative copies (for example under
`/tmp/verify-contract-neg-*`), remove only those temporary copies while
preserving `/tmp/verify-inference-contract-proof`:

```sh
rm -rf /tmp/verify-contract-neg-*
```

## Helpers

- [`scripts/verify_inference_contract.py`](scripts/verify_inference_contract.py):
  stdlib-only executable verifier supporting `doctor`, `contract-version`,
  `ios-no-metal`, `purity`, `envelope`, `isolation`, `all`, and `--self-test`.
- [`scripts/contract_rules.py`](scripts/contract_rules.py):
  stdlib-only rule patterns and dual `HEAD` + working-tree git snapshot helpers
  reusing `tools/lib/source_checks.py` and `tools/lib/git_utils.py`.
- [`features/README.md`](features/README.md): index of all verified inference
  contract invariants.
