import Foundation
import LlamaRuntime

/// Aggregated tensor placement counters captured by `cb_eval` during a `bench/` placement pass.
public struct PlacementSnapshot: Equatable, Hashable, Sendable {
    public let totalNodes: UInt64
    public let metalNodes: UInt64
    public let cpuNodes: UInt64
    public let otherNodes: UInt64
    public let mulMatMetal: UInt64
    public let mulMatCPU: UInt64
    public let getRowsMetal: UInt64
    public let getRowsCPU: UInt64
    public let deltaNetMetal: UInt64
    public let deltaNetCPU: UInt64

    public init(
        totalNodes: UInt64 = 0,
        metalNodes: UInt64 = 0,
        cpuNodes: UInt64 = 0,
        otherNodes: UInt64 = 0,
        mulMatMetal: UInt64 = 0,
        mulMatCPU: UInt64 = 0,
        getRowsMetal: UInt64 = 0,
        getRowsCPU: UInt64 = 0,
        deltaNetMetal: UInt64 = 0,
        deltaNetCPU: UInt64 = 0
    ) {
        self.totalNodes = totalNodes
        self.metalNodes = metalNodes
        self.cpuNodes = cpuNodes
        self.otherNodes = otherNodes
        self.mulMatMetal = mulMatMetal
        self.mulMatCPU = mulMatCPU
        self.getRowsMetal = getRowsMetal
        self.getRowsCPU = getRowsCPU
        self.deltaNetMetal = deltaNetMetal
        self.deltaNetCPU = deltaNetCPU
    }

    /// True when every weight matrix multiplication executed on `MTL*` (`section 30.4` `PERF-08`).
    public var allMulMatOnMetal: Bool {
        mulMatMetal > 0 && mulMatCPU == 0
    }
}

/// Bench-only `ggml_backend_sched_eval_callback` probe installed on `llama_context_params.cb_eval`.
///
/// Production handlers never install this callback because it synchronizes every graph node;
/// `bench/` installs it in dedicated placement passes (`section 30.4`, task `078`).
public final class PlacementEvalProbe: @unchecked Sendable {
    private var totalNodes: UInt64 = 0
    private var metalNodes: UInt64 = 0
    private var cpuNodes: UInt64 = 0
    private var otherNodes: UInt64 = 0
    private var mulMatMetal: UInt64 = 0
    private var mulMatCPU: UInt64 = 0
    private var getRowsMetal: UInt64 = 0
    private var getRowsCPU: UInt64 = 0
    private var deltaNetMetal: UInt64 = 0
    private var deltaNetCPU: UInt64 = 0

    public init() {}

    /// Unretained opaque context pointer valid for the lifetime of this `PlacementEvalProbe`.
    public var userDataPointer: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    public func reset() {
        totalNodes = 0
        metalNodes = 0
        cpuNodes = 0
        otherNodes = 0
        mulMatMetal = 0
        mulMatCPU = 0
        getRowsMetal = 0
        getRowsCPU = 0
        deltaNetMetal = 0
        deltaNetCPU = 0
    }

    public func snapshot() -> PlacementSnapshot {
        PlacementSnapshot(
            totalNodes: totalNodes,
            metalNodes: metalNodes,
            cpuNodes: cpuNodes,
            otherNodes: otherNodes,
            mulMatMetal: mulMatMetal,
            mulMatCPU: mulMatCPU,
            getRowsMetal: getRowsMetal,
            getRowsCPU: getRowsCPU,
            deltaNetMetal: deltaNetMetal,
            deltaNetCPU: deltaNetCPU
        )
    }

    /// C trampoline assigned to `llama_context_params.cb_eval`.
    public static let evalCallback: ggml_backend_sched_eval_callback = { tensor, ask, userData in
        guard !ask, let tensor, let userData else {
            return true
        }
        let probe = Unmanaged<PlacementEvalProbe>.fromOpaque(userData).takeUnretainedValue()
        let operation = tensor.pointee.op
        guard operation != GGML_OP_NONE, let buffer = tensor.pointee.buffer else {
            return true
        }
        let bufName = ggml_backend_buffer_name(buffer).map { String(cString: $0) } ?? ""
        probe.record(operation: operation, bufferName: bufName)
        return true
    }

    private func record(operation: ggml_op, bufferName: String) {
        let isMetal = bufferName.hasPrefix("MTL")
        let isCPU = bufferName.hasPrefix("CPU") || bufferName.hasPrefix("BLAS")

        totalNodes += 1
        if isMetal {
            metalNodes += 1
        } else if isCPU {
            cpuNodes += 1
        } else {
            otherNodes += 1
        }

        if operation == GGML_OP_MUL_MAT || operation == GGML_OP_MUL_MAT_ID {
            if isMetal { mulMatMetal += 1 } else { mulMatCPU += 1 }
        } else if operation == GGML_OP_GET_ROWS {
            if isMetal { getRowsMetal += 1 } else { getRowsCPU += 1 }
        } else if isDeltaNetOp(operation) {
            if isMetal { deltaNetMetal += 1 } else { deltaNetCPU += 1 }
        }
    }

    private func isDeltaNetOp(_ operation: ggml_op) -> Bool {
        operation == GGML_OP_SSM_CONV || operation == GGML_OP_SSM_SCAN
            || operation == GGML_OP_GATED_DELTA_NET || operation == GGML_OP_L2_NORM
    }
}

/// Bench-only `MTLCommandBuffer.GPUStartTime`/`GPUEndTime` signal selected by `069p` (`PERF-08`).
public enum MetalGPUExecutionStats: Sendable {
    public struct Sample: Equatable, Hashable, Sendable {
        public let gpuTimeMilliseconds: Double
        public let commandBufferCount: UInt64

        public init(gpuTimeMilliseconds: Double, commandBufferCount: UInt64) {
            self.gpuTimeMilliseconds = gpuTimeMilliseconds
            self.commandBufferCount = commandBufferCount
        }
    }

    public static func reset() {
        #if os(macOS)
            unpolar_metal_reset_gpu_stats()
        #endif
    }

    public static func read() -> Sample {
        #if os(macOS)
            return Sample(
                gpuTimeMilliseconds: unpolar_metal_gpu_time_ms(),
                commandBufferCount: unpolar_metal_cmd_buf_count()
            )
        #else
            return Sample(gpuTimeMilliseconds: 0.0, commandBufferCount: 0)
        #endif
    }
}
