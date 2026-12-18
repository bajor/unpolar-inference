# iOS Metal-free guard (`PERF-08`)

## Sub-features

- **SwiftPM manifest guard (`Package.swift`):** ensures any
  `.linkedFramework("Metal"...)` or `.define("GGML_METAL"...)` is strictly
  gated to `.when(platforms: [.macOS])` and never applies to `.iOS`.
- **iOS build scripts and profile guard:** scans iOS-specific scripts,
  multi-platform build scripts (including backslash-continued commands and iOS
  blocks), and YAML profile sections (`ios-decision`, `ios-arm64`) for
  `GGML_METAL=ON`, `GGML_METAL_EMBED_LIBRARY=ON`, `ggml_metal: true`,
  `-framework Metal`, `Metal.framework`, and `.metallib`.
- **XCFramework slice and `.metallib` guard:** rejects any `.metallib` under
  iOS paths or `.xcframework/ios-*` slices, and runs `nm` on present iOS slice
  binaries to reject `ggml_backend_metal` / `MTLCreateSystemDefaultDevice`.

## How to get to it (user POV)

Before pushing changes to `Package.swift`, llama.cpp build scripts, or
`contract/profiles.yaml`, the developer or agent runs
`verify_inference_contract.py ios-no-metal` to confirm Metal never leaks into
iOS/iPadOS slices.

## Driving it with `verify_inference_contract.py`

```sh
python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py ios-no-metal
```

Expected passing output: `[ios-no-metal] OK (errors=0)`. On an iOS Metal flag,
`.metallib`, or Metal symbol in an `ios-*` slice, exits `1` with
`ERROR: PERF-08: <path>: ...`.

## Gotchas

- **macOS Metal remains permitted:** `GGML_METAL=ON` on `macos-arm64` /
  `macos-decision` and `.linkedFramework("Metal", .when(platforms: [.macOS]))`
  in `Package.swift` are allowed and pass cleanly.
- **Pre-`069` checkouts:** before `069` adds llama.cpp build scripts and
  XCFrameworks, `Package.swift` is still verified while absent iOS build scripts
  log a `not-yet-initialized` note with exit `0`.
