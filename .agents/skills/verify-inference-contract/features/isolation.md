# Isolation and hygiene (`ADR-0052`, `ADR-0067`, `HYG-01`, `LINT-01`)

## Sub-features

- **Consumer isolation (`ADR-0052`):** scans manifests, sources, scripts,
  contract files, and workflows to reject references to `github.com/bajor/unpolar`,
  `unpolar-training`, `unpolar-premium`, or `import unpolar`.
- **No committed `.gguf` weights or R1 HF uploads (`HYG-01`, `ADR-0067`):**
  rejects any `.gguf` file in git or the working tree and rejects `hf upload`,
  `huggingface-cli upload`, `huggingface_hub` write APIs, `git push` to
  `huggingface.co`, and write `curl` uploads to `huggingface.co` while allowing
  read-only model fetches and `licenses.yaml` source URLs.
- **Zero inline suppressions (`LINT-01`):** rejects inline lint/type suppression
  directives (`swiftlint` disable, `eslint` disable, `noqa`, `type` ignore,
  `pyright` ignore, `swift-format` ignore) and git hook bypass flags across all
  non-vendored source files, scripts, `Makefile`, and workflows.

## How to get to it (user POV)

Before pushing any change in `github.com/bajor/unpolar-inference`, run
`verify_inference_contract.py isolation` (or `all`) to verify the engine stays
consumer-independent, weight-free, GitHub-only in R1, and suppression-free.

## Driving it with `verify_inference_contract.py`

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py isolation
```

Expected passing output: `[isolation] OK (errors=0)`. On a consumer reference,
`.gguf` file, R1 HF upload, or suppression/bypass, exits `1` with
`ERROR: ADR-0052|HYG-01|ADR-0067|LINT-01: <path>: ...`.

## Gotchas

- **Read-only Hugging Face links:** `licenses.yaml` entries pointing to upstream
  Hugging Face model repositories and read-only `fetch-model` GET downloads are
  permitted; only upload/write commands fail.
- **Sibling unpolar repos vs product app:** `github.com/bajor/unpolar-inference`,
  `unpolar-architecture`, and `unpolar-performance` are distinct names and are
  not flagged as consumer app references (`github.com/bajor/unpolar`).
