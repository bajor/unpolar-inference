# Sandboxed macOS XPC / `.appex` Metal Probe (`069p`)

Isolated macOS probe harness measuring `MTLResidencySet` wired pages
(`host_statistics64`), `TASK_POWER_INFO_V2` vs. `MTLCommandBuffer.GPUStartTime`
/ `GPUEndTime` (`PERF-08`), `NSXPCConnection` App Sandbox wiring,
`newLibraryWithSource:` cold/warm shader latency, and `devices = [metal, NULL]`
vs. `devices = NULL` placement on Qwen3.5 Gated DeltaNet (`basal-omni-pico-Q8_0`)
before freezing the `macos-arm64` XCFramework in task `069`.

All build outputs, `llama.cpp b12110` checkouts, and model weights stay strictly
outside this git repository under external `apple-dev` storage (`HYG-01`).

## Reproduction Steps on `floor-mac` (`Mac16,12`)

1. Stage the digest-pinned stock `pico` bundle outside the repository:
   ```sh
   BUILD_ROOT="$(apple-dev paths | python3 -c 'import json,sys; print(json.load(sys.stdin)["APPLE_DEV_BUILD_ROOT"])')"
   python3 tools/inference fetch-model \
     --dest "$BUILD_ROOT/069p-probe/models/basal-omni-pico-q8_0"
   ```
2. Build both `llama.cpp b12110` probe variants (`default` and `no-residency`):
   ```sh
   bench/macos-metal-probe/build_llama_probe.sh \
     --variant default --out-dir "$BUILD_ROOT/069p-probe/llama"
   bench/macos-metal-probe/build_llama_probe.sh \
     --variant no-residency --out-dir "$BUILD_ROOT/069p-probe/llama"
   ```
3. Build and sign both sandboxed `MacOSMetalProbe.app` variants:
   ```sh
   MODEL_PATH="$BUILD_ROOT/069p-probe/models/basal-omni-pico-q8_0/basal-omni-pico-Q8_0.gguf"
   bench/macos-metal-probe/build_probe_app.sh \
     --variant default --llama-dir "$BUILD_ROOT/069p-probe/llama" \
     --model-path "$MODEL_PATH" --out-dir "$BUILD_ROOT/069p-probe/xcode"
   bench/macos-metal-probe/build_probe_app.sh \
     --variant no-residency --llama-dir "$BUILD_ROOT/069p-probe/llama" \
     --model-path "$MODEL_PATH" --out-dir "$BUILD_ROOT/069p-probe/xcode"
   ```
4. One-time manual Safari setup on `floor-mac` (`017a` / `069p` prerequisite):
   - Register the single active copy at `$BUILD_ROOT/069p-probe/xcode/active/MacOSMetalProbe.app`.
   - Open **Safari -> Settings -> Extensions**, enable **MacOS Metal Probe (069p)**,
     and allow website access for `127.0.0.1` (`Always Allow`).
5. Execute the full sandboxed Safari `.appex` -> `.xpc` measurement suite:
   ```sh
   python3 bench/macos-metal-probe/run_069p_suite.py \
     --xcode-dir "$BUILD_ROOT/069p-probe/xcode" \
     --raw-out-dir "$BUILD_ROOT/069p-probe/raw" \
     --report-out docs/measurements/2026-12-27-macos-appex-metal-probe/report.json
   ```
