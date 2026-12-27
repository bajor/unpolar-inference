import DecisionContract
import Foundation
import LlamaRuntime

/// Monotonic deadline used by `llama_model_params.progress_callback` (`069` / `072a`).
public struct MonotonicDeadline: Equatable, Hashable, Sendable {
    public let deadlineNanoseconds: UInt64

    public init(deadlineNanoseconds: UInt64) {
        self.deadlineNanoseconds = deadlineNanoseconds
    }

    public static func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    public static func after(
        milliseconds: UInt64,
        now: UInt64 = MonotonicDeadline.nowNanoseconds()
    ) -> MonotonicDeadline {
        let (deltaNs, mulOverflow) = milliseconds.multipliedReportingOverflow(by: 1_000_000)
        if mulOverflow {
            return MonotonicDeadline(deadlineNanoseconds: UInt64.max)
        }
        let (targetNs, addOverflow) = now.addingReportingOverflow(deltaNs)
        return MonotonicDeadline(deadlineNanoseconds: addOverflow ? UInt64.max : targetNs)
    }

    public func isExpired(now: UInt64 = MonotonicDeadline.nowNanoseconds()) -> Bool {
        now >= deadlineNanoseconds
    }
}

/// Errors emitted while inspecting backends or loading a model through `BasalRuntime` (`PERF-08`).
public enum RuntimeLoadError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidSettings(RuntimeSettingsViolation)
    case backendViolation(BackendRegistrationViolation)
    case missingMetalDeviceOnMacOS([RegisteredBackendInfo])
    case modelLoadFailed(path: String, cancelledByDeadline: Bool)

    public var description: String {
        switch self {
        case .invalidSettings(let violation):
            return violation.description
        case .backendViolation(let violation):
            return violation.description
        case .missingMetalDeviceOnMacOS(let backends):
            let names = backends.map(\.name).joined(separator: ", ")
            return "PERF-08: refusing macos-decision load without a Metal GPU device "
                + "(registered: [\(names)])"
        case .modelLoadFailed(let path, let cancelled):
            let suffix = cancelled ? " (cancelled by monotonic deadline)" : ""
            return "BasalRuntime: failed to load model at '\(path)'\(suffix)"
        }
    }
}

/// Opaque handle representing a loaded native model owned by a `LlamaBackendBoundary`.
public struct LoadedModelHandle: @unchecked Sendable {
    public let rawPointer: OpaquePointer

    public init(rawPointer: OpaquePointer) {
        self.rawPointer = rawPointer
    }
}

/// Injectable boundary wrapping the C `LlamaRuntime` backend so `PERF-08` refusal paths are testable.
public protocol LlamaBackendBoundary: Sendable {
    func registeredBackends() -> [RegisteredBackendInfo]
    func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws -> LoadedModelHandle
    func freeModel(_ handle: LoadedModelHandle)
}

/// Production boundary invoking the pinned `LlamaRuntime` XCFramework (`llama.cpp b12110`).
public final class LiveLlamaBackendBoundary: LlamaExecutionBoundary, @unchecked Sendable {
    private static let loadBackendsOnce: Void = {
        ggml_backend_load_all()
    }()

    public init() {}

    public static func ensureBackendsLoaded() {
        _ = loadBackendsOnce
    }

    public func registeredBackends() -> [RegisteredBackendInfo] {
        Self.ensureBackendsLoaded()
        let count = ggml_backend_dev_count()
        var results: [RegisteredBackendInfo] = []
        results.reserveCapacity(count)
        for index in 0..<count {
            guard let dev = ggml_backend_dev_get(index) else { continue }
            let name = ggml_backend_dev_name(dev).map { String(cString: $0) } ?? ""
            let desc = ggml_backend_dev_description(dev).map { String(cString: $0) } ?? ""
            let devType = mapDeviceType(ggml_backend_dev_type(dev))
            results.append(
                RegisteredBackendInfo(name: name, description: desc, deviceType: devType)
            )
        }
        return results
    }

    public func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws -> LoadedModelHandle {
        Self.ensureBackendsLoaded()
        var params = llama_model_default_params()
        params.load_mode = LLAMA_LOAD_MODE_MMAP
        params.lazy_mode = LLAMA_LAZY_MODE_OFF
        params.use_extra_bufts = false
        params.vocab_only = false

        let deadlineBox = deadline.map {
            LoadDeadlineBox(deadlineNanoseconds: $0.deadlineNanoseconds)
        }
        installDeadlineCallback(on: &params, deadlineBox: deadlineBox)

        let loadedModel = try loadNativeModel(
            at: path,
            params: &params,
            gpuOffload: settings.gpuOffload,
            deadlineBox: deadlineBox
        )

        guard let loadedModel else {
            throw RuntimeLoadError.modelLoadFailed(
                path: path,
                cancelledByDeadline: deadlineBox?.cancelled ?? false
            )
        }
        return LoadedModelHandle(rawPointer: loadedModel)
    }

    private func installDeadlineCallback(
        on params: inout llama_model_params,
        deadlineBox: LoadDeadlineBox?
    ) {
        guard let deadlineBox else { return }
        params.progress_callback_user_data = Unmanaged.passUnretained(deadlineBox).toOpaque()
        params.progress_callback = { _, userData in
            guard let userData else { return true }
            let box = Unmanaged<LoadDeadlineBox>.fromOpaque(userData).takeUnretainedValue()
            if MonotonicDeadline.nowNanoseconds() >= box.deadlineNanoseconds {
                box.cancelled = true
                return false
            }
            return true
        }
    }

    private func loadNativeModel(
        at path: String,
        params: inout llama_model_params,
        gpuOffload: ValidatedGPUOffload?,
        deadlineBox: LoadDeadlineBox?
    ) throws -> OpaquePointer? {
        if let gpuOffload {
            guard let metalDevice = findMetalGPUDevice() else {
                throw RuntimeLoadError.missingMetalDeviceOnMacOS(registeredBackends())
            }
            params.n_gpu_layers = Int32(gpuOffload.nGPULayers)
            params.split_mode = LLAMA_SPLIT_MODE_NONE
            params.main_gpu = Int32(gpuOffload.mainGPU)
            var explicitDevices: [ggml_backend_dev_t?] = [metalDevice, nil]
            return withExtendedLifetime(deadlineBox) {
                explicitDevices.withUnsafeMutableBufferPointer { buffer in
                    params.devices = buffer.baseAddress
                    return path.withCString { cPath in
                        llama_model_load_from_file(cPath, params)
                    }
                }
            }
        }
        params.n_gpu_layers = 0
        params.devices = nil
        return withExtendedLifetime(deadlineBox) {
            path.withCString { cPath in
                llama_model_load_from_file(cPath, params)
            }
        }
    }

    public func freeModel(_ handle: LoadedModelHandle) {
        llama_model_free(handle.rawPointer)
    }

    public func createContext(
        model: LoadedModelHandle,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?
    ) throws(BasalRuntimeError) -> any LlamaContextSession {
        let ctxParams = Self.makeContextParams(from: settings, placementProbe: placementProbe)
        guard let ctx = llama_init_from_model(model.rawPointer, ctxParams) else {
            throw .contextCreationFailed
        }
        return LiveLlamaContextSession(
            modelPointer: model.rawPointer,
            contextPointer: ctx,
            stateReuse: settings.stateReuse,
            nSeqMax: settings.nSeqMax
        )
    }

    public func reportFootprintBytes() -> (currentBytes: UInt64, peakBytes: UInt64) {
        DarwinFootprintReader.readFootprintBytes()
    }

    /// Construct `llama_context_params` exclusively from validated `RuntimeSettings` (`PERF-08`).
    public static func makeContextParams(
        from settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe? = nil
    ) -> llama_context_params {
        var ctx = llama_context_default_params()
        ctx.n_ctx = UInt32(settings.nCtx)
        ctx.n_batch = UInt32(settings.nBatch)
        ctx.n_ubatch = UInt32(settings.nUbatch)
        ctx.n_seq_max = UInt32(settings.nSeqMax)
        ctx.n_outputs_max = UInt32(settings.nOutputsMax)
        ctx.n_rs_seq = UInt32(settings.nRsSeq)
        ctx.n_threads = Int32(settings.nThreads)
        ctx.n_threads_batch = Int32(settings.nThreads)
        ctx.kv_unified = settings.kvUnified
        ctx.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
        if let offload = settings.gpuOffload {
            ctx.offload_kqv = offload.offloadKQV
            ctx.op_offload = offload.opOffload
        } else {
            ctx.offload_kqv = false
            ctx.op_offload = false
        }
        if let placementProbe {
            ctx.cb_eval = PlacementEvalProbe.evalCallback
            ctx.cb_eval_user_data = placementProbe.userDataPointer
        }
        return ctx
    }

    private func findMetalGPUDevice() -> ggml_backend_dev_t? {
        let count = ggml_backend_dev_count()
        for index in 0..<count {
            guard let dev = ggml_backend_dev_get(index) else { continue }
            let devType = ggml_backend_dev_type(dev)
            let isGPU =
                devType == GGML_BACKEND_DEVICE_TYPE_GPU
                || devType == GGML_BACKEND_DEVICE_TYPE_IGPU
            guard isGPU else { continue }
            let name = ggml_backend_dev_name(dev).map { String(cString: $0) } ?? ""
            let desc = ggml_backend_dev_description(dev).map { String(cString: $0) } ?? ""
            if name.lowercased().hasPrefix("mtl") || desc.lowercased().contains("metal") {
                return dev
            }
        }
        return nil
    }

    private func mapDeviceType(_ raw: ggml_backend_dev_type) -> RegisteredBackendDeviceType {
        switch raw {
        case GGML_BACKEND_DEVICE_TYPE_CPU:
            return .cpu
        case GGML_BACKEND_DEVICE_TYPE_GPU:
            return .gpu
        case GGML_BACKEND_DEVICE_TYPE_IGPU:
            return .integratedGPU
        case GGML_BACKEND_DEVICE_TYPE_ACCEL:
            return .accelerator
        default:
            return .unknown
        }
    }
}

private final class LoadDeadlineBox {
    let deadlineNanoseconds: UInt64
    var cancelled = false

    init(deadlineNanoseconds: UInt64) {
        self.deadlineNanoseconds = deadlineNanoseconds
    }
}

/// Start-up report emitted by `RuntimeLoader` so builds and registered backends can be audited.
public struct RuntimeStartupReport: Equatable, Hashable, Sendable {
    public let profile: ModelProfileKind
    public let slice: RuntimeSlice
    public let registeredBackends: [RegisteredBackendInfo]

    public init(
        profile: ModelProfileKind,
        slice: RuntimeSlice,
        registeredBackends: [RegisteredBackendInfo]
    ) {
        self.profile = profile
        self.slice = slice
        self.registeredBackends = registeredBackends
    }
}

/// Enforces `PERF-08` backend presence and fail-closed Metal load rules before touching llama.cpp.
public struct RuntimeLoader: Sendable {
    public let boundary: any LlamaBackendBoundary

    public init(boundary: any LlamaBackendBoundary = LiveLlamaBackendBoundary()) {
        self.boundary = boundary
    }

    public func inspectStartupBackends(
        for profile: ModelProfileKind,
        slice: RuntimeSlice
    ) throws(RuntimeLoadError) -> RuntimeStartupReport {
        let backends = boundary.registeredBackends()
        do {
            try BackendRegistrationValidator.validate(backends: backends, for: profile)
        } catch {
            if case .missingMacOSMetalBackend(let found) = error {
                throw .missingMetalDeviceOnMacOS(found)
            }
            throw .backendViolation(error)
        }
        return RuntimeStartupReport(
            profile: profile,
            slice: slice,
            registeredBackends: backends
        )
    }

    /// Fail-closed model load: refuses missing Metal on macOS or forbidden GPU on iOS before
    /// the boundary ever receives a load call (`069-bdd` B1/B7).
    public func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline? = nil
    ) throws -> LoadedModelHandle {
        _ = try inspectStartupBackends(for: settings.profile, slice: settings.slice)
        return try boundary.loadModel(at: path, settings: settings, deadline: deadline)
    }

    public func freeModel(_ handle: LoadedModelHandle) {
        boundary.freeModel(handle)
    }
}
