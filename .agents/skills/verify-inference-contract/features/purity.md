# Core purity (`PURE-01`)

## Sub-features

- **Import allowlist:** `Sources/DecisionContract/**/*.swift` allows zero
  imports; `Sources/ModelAdmission/**/*.swift` allows only `DecisionContract`.
  Any `import Foundation`, `import llama`, `import LlamaRuntime`, `import Metal`,
  or platform module fails with file, line, and `PURE-01`.
- **Impure API ban:** strips Swift comments and non-interpolated string text
  (fail-closed on unclosed comments/strings) and rejects clocks (`Date()`,
  `Date.now`, `Foundation.Date`, `ContinuousClock`, `CFAbsoluteTimeGetCurrent`),
  randomness (`UUID()`, `.random`, `arc4random`), IO (`FileManager`, `FileHandle`,
  `URLSession`, `Process()`, `contentsOf:`, `fopen`), and C/GPU FFI calls
  (`llama_*`, `MTLCreateSystemDefaultDevice`, `@_silgen_name`).
- **SwiftPM target dependency check:** confirms `DecisionContract` declares
  `dependencies: []` and `ModelAdmission` declares only `"DecisionContract"` in
  `Package.swift`.

## How to get to it (user POV)

Whenever editing `Sources/DecisionContract/**`, `Sources/ModelAdmission/**`, or
`Package.swift`, run `verify_inference_contract.py purity` to verify the pure
core remains safe for `model-management` Domain import.

## Driving it with `verify_inference_contract.py`

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py purity
```

Expected passing output: `[purity] OK (errors=0)`. On an impure import or API
in `DecisionContract` / `ModelAdmission`, exits `1` with
`ERROR: PURE-01: <path>:<line>: ...`.

## Gotchas

- **Doc comments vs live code:** mentioning `Date()` or `Metal` inside Swift
  doc comments or plain string literals does not trigger false positives, while
  code inside string interpolations `\(Date())` is scanned and rejected.
- **Unclosed delimiters fail closed:** malformed Swift comments or string
  literals produce an explicit `PURE-01` error rather than skipping the file.
