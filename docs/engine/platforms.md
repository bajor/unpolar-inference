---
type: Engine Design
status: Draft — R2; the owner approves it in card PE-01 of unpolar-architecture
---
# Thin platform layers: one host contract for every OS and browser (R2)

**[user requirement, 2026-12-16 UTC; design choice where marked]** The
engine is reached from several kinds of programs: Safari and the app on
Apple devices now, and later Chrome, Edge and Firefox on Windows, Linux
and macOS, an Android app, or an extension's own worker. The owner asked
for a clear modular split with one thin layer per platform, only the Apple
layer built, and the split enforced so that the next platform is a new
module and never a change to the engine. This document is that split. Its
twin below the engine is [`backends.md`](backends.md); the decision is
[ED-20](decisions.md#ed-20-thin-platform-layers-behind-one-host-contract).

## 1. Words

- **Host.** The program that asks for a decision: Safari's extension
  handler, a desktop browser's native messaging host, an Android app, an
  extension's own WebAssembly worker.
- **Platform layer.** The code that connects one host to the engine. It
  translates the host's messages into engine calls and the results back,
  and does nothing else: no decision rule, no model logic, no limit.
- **Host contract.** The engine's request and result types (the host
  message schema under `contract/engine/`, design §8) and the six calls of
  the crate `host` that serve them: open a model with a profile, prefill an
  item's state, read the option probabilities for one question, cancel,
  close, report statistics. None of them generates text: the engine runs
  decision models only (ED-03).

## 2. The whole engine in three layers

![Platform layers on top, the engine in the middle, backends below, two contracts between them](diagrams/engine-layers.svg)

*Platform layers on top, the engine in the middle, backends below, two contracts between them.*

Each layer depends only on the contract below it. A platform layer knows
the host contract and nothing of the engine's inside; a backend knows the
backend contract and nothing of the engine's inside. So a new platform and
a new compute API are each one new module, and they never touch each
other.

## 3. Platform layers and where they live

**[design choice; the browser and OS facts of the outline rows are
assumptions until design §10 step 2 measures them]** The full repository
tree is in [design §3](design.md#3-repository-layout).

| Platform layer | Host | Language | Path | Reaches the engine through | Status |
|---|---|---|---|---|---|
| Apple | Safari's handler and the app on iOS/iPadOS and macOS | Swift: DecisionKit's `RustRuntime`, over a Rust C ABI | `Sources/RustRuntime/` and `engine/crates/adapters/ffi/` | The C ABI | R2 ships (PE-09) |
| Desktop browsers | Chrome, Edge and Firefox on Windows, Linux and macOS | A Rust executable that reads length-prefixed JSON on stdin | `engine/crates/adapters/native-messaging/` | The `host` crate directly | Outline |
| Android | An Android app | Kotlin over JNI exports written in Rust | `platforms/android/` and `engine/crates/adapters/android-jni/` | JNI | Outline |
| Web | An extension's own script or worker | Rust compiled to WebAssembly with generated TypeScript declarations | `engine/crates/adapters/wasm/` | The `host` crate directly | Outline |

1. **The Apple layer stays at the repository root.** DecisionKit is the
   Swift package that the app and the Safari handler pin by URL, and
   SwiftPM reads `Package.swift` only at a repository's root
   **[assumption; PE-01 confirms]**. So its Swift side stays in
   `Sources/RustRuntime/`, beside the R1 targets, and only its Rust side
   lives with the other adapters.
2. **Windows and Linux share one layer.** A desktop browser starts the
   same native messaging executable on each OS, built per target
   (design §6); only how the browser finds it differs, which is
   packaging, not a layer **[assumption]**.
3. **Outline layers have no directory.** Nothing is created for Android,
   desktop browsers or the web in R2: no folder, no placeholder crate, no
   code. The first card for that platform creates its directory
   **[user requirement, 2026-12-16 UTC]**.

## 4. The rules that keep the layers thin

**[design choice]** Each rule is mechanical, so a wrong change fails a
check before the owner reads it.

1. **An adapter sees only the host contract.** A crate under
   `engine/crates/adapters/` depends on `host` and on its platform's
   binding (C, JNI, `wasm-bindgen`), and on nothing else of the engine: not
   `core`, `profile`, `decision-contract`, `backend-contract`, a backend
   or another adapter. It cannot hold model, profile or backend logic,
   because it cannot reach any (ENG-01, PEG-02).
2. **No engine crate depends on an adapter.** `host`, `core` and the
   backends never name a platform layer.
3. **Host-language code calls only its adapter.** The Swift side calls
   only the C header generated from `ffi`; a later Kotlin side calls only
   its JNI class.
4. **One implementation of every rule.** A rule every platform needs (the
   decision contract, model admission, the readout) lives once in Rust.
   A platform layer never re-implements it; the R1 Swift `DecisionContract`
   and `ModelAdmission` become facades over the `decision-contract` crate
   (PE-15).
5. **Platform limits are data.** A platform's limits (process lifetime,
   memory kill limit, allowed backends) live in the profile's OS, host and
   device layers (design §5), never as constants in an adapter.
6. **Operating-system code stays out of the pure crates.** `cfg(target_os)`
   and OS APIs appear only in adapters, backends, `host` and
   `backend-registry`; the pure crates compile for every target the
   engine names (PE-13).
7. **Every layer behaves the same.** The crate `host-conformance` holds
   request and result fixtures under `contract/engine/fixtures/`, recorded
   from the engine itself. Every platform layer replays them through its
   own host and must return equal results; the Swift layer replays them in
   DecisionKit's tests (PE-09).

## 5. Adding a platform layer

**[design choice]** This is step 6 of
[design §10](design.md#10-adding-an-os-or-a-browser), after the owner
chose the platform and its limits were measured:

| Step | Who | Action | Result | Fails when |
|---|---|---|---|---|
| 1 | Agent | Creates `engine/crates/adapters/<name>/`, depending only on `host` and the platform's binding | A crate that builds | The dependency check finds another engine dependency |
| 2 | Agent | Writes the translation between the host's messages and the host contract, and nothing else | The host reaches the engine | It needs a widened layer or an engine change |
| 3 | Agent | Adds host-language code, when the host needs any, under `platforms/<name>/` | The host's own package | It calls anything but its adapter |
| 4 | Agent | Replays the host conformance fixtures through the new host | Equal results | Any fixture differs |
| 5 | Agent | Adds the platform's OS, host and device layers, each value citing its record | A resolved profile | A value has no record (rule 5 of design §9) |
| 6 | Owner | Approves the pull request | Merged | POL-02 |

Not touched: `core`, `profile`, the backends, the other platform layers
and the host contract, unless the platform needs a call the contract
lacks, which is then its own reviewed contract change first.

## 6. Costs and rejected alternatives

- **Cost.** Each platform still needs its own adapter, packaging and
  floor-device measurement. The split keeps that work out of the engine;
  it does not remove it.
- **Rejected: an engine API per host.** Each would need its own parity
  tests and would drift (ED-11).
- **Rejected: decision logic in each platform's language.** It would be
  written and tested once per platform and drift between them (rule 4).
- **Rejected: placeholder crates for the outline platforms now.** Empty
  modules would need maintenance and gates before any platform is chosen;
  the owner asked for the split, not the layers.
- **Rejected: moving DecisionKit into a `platforms/apple/` folder.** It
  would break the URL pin of the app and the Safari handler (§3 item 1).
