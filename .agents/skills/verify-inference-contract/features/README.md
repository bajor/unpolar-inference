# Verification features: verify-inference-contract

Feature map for [`verify-inference-contract`](../SKILL.md). Each file documents
one local guardrail family enforced before pushing `github.com/bajor/unpolar-inference`.

## Feature index

| Feature | Command | Covers |
|---|---|---|
| [contract-version.md](contract-version.md) | `verify_inference_contract.py contract-version` | `MODEL-08` / `REL-02`: `contract/VERSION` increment on `contract/**` or `BasalRuntime` format-2 diffs (graceful `not-yet-initialized` pre-`066a`) |
| [ios-no-metal.md](ios-no-metal.md) | `verify_inference_contract.py ios-no-metal` | `PERF-08`: zero `GGML_METAL=ON`, `Metal` linkage, or `.metallib` on iOS/iPadOS slices and build scripts |
| [purity.md](purity.md) | `verify_inference_contract.py purity` | `PURE-01`: `DecisionContract` and `ModelAdmission` stay free of `llama`, `Metal`, `Foundation`, clocks, randomness, and IO |
| [envelope.md](envelope.md) | `verify_inference_contract.py envelope` | `MODEL-03` / `PERF-08`: 5-field `PreparationStamp` (no OS/app build) and `RuntimeSettings` rejecting `use_extra_bufts`, repacking, `mlock`, and multi-sequence `llama_decode` |
| [isolation.md](isolation.md) | `verify_inference_contract.py isolation` | `ADR-0052` / `ADR-0067` / `HYG-01` / `LINT-01`: zero consumer coupling, zero `.gguf` weights, zero R1 HF uploads, and zero suppressions |
