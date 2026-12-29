import DecisionContract
import Foundation

/// Process hosting the runtime during qualification (`078-bdd` `B5`).
public enum QualificationProcessRole: String, Codable, Equatable, Hashable, Sendable {
    case safariWebExtensionHandler = "safari_web_extension_handler"
    case macosPersistentXPCFromAppex = "macos_persistent_xpc_from_appex"
    case appProcess = "app_process"
    case cliProcess = "cli_process"
    case simulatorProcess = "simulator_process"

    public func isQualifying(for profile: ModelProfileKind) -> Bool {
        switch (profile, self) {
        case (.iosDecision, .safariWebExtensionHandler):
            return true
        case (.macosDecision, .macosPersistentXPCFromAppex):
            return true
        default:
            return false
        }
    }
}

/// Build variant evaluated on a floor device (`section 30.4`, `B2`).
public enum QualificationBuildKind: String, Codable, Equatable, Hashable, Sendable {
    case iosCPUBLAS = "ios_cpu_blas"
    case macosMetal = "macos_metal"
    case macosCPUReference = "macos_cpu_reference"
}

/// Hard stop conditions that immediately fail a configuration without retry (`B4`).
public enum QualificationStopCondition: String, Codable, Equatable, Hashable, Sendable {
    case lockedDevice = "locked_device"
    case missingKernelRecord = "missing_kernel_record"
    case watchdogTimeout = "watchdog_timeout"
    case processKilled = "process_killed"
    case capBreach = "cap_breach"
}

/// Footprint captured at one lifecycle step in binary MiB (`ADR-0072`).
public struct StepFootprintSample: Codable, Equatable, Hashable, Sendable {
    public let step: String
    public let physFootprintBytes: UInt64
    public let physFootprintPeakBytes: UInt64
    public let physFootprintMiB: Double
    public let physFootprintPeakMiB: Double
    public let majorPageFaults: UInt64
    public let pageins: UInt64
    public let hostWiredMiB: Double?

    public init(
        step: String,
        physFootprintBytes: UInt64,
        physFootprintPeakBytes: UInt64,
        physFootprintMiB: Double,
        physFootprintPeakMiB: Double,
        majorPageFaults: UInt64,
        pageins: UInt64,
        hostWiredMiB: Double? = nil
    ) {
        self.step = step
        self.physFootprintBytes = physFootprintBytes
        self.physFootprintPeakBytes = physFootprintPeakBytes
        self.physFootprintMiB = physFootprintMiB
        self.physFootprintPeakMiB = physFootprintPeakMiB
        self.majorPageFaults = majorPageFaults
        self.pageins = pageins
        self.hostWiredMiB = hostWiredMiB
    }
}

/// Per-question-count timing summary for one fixture length and question budget (`B3`).
public struct QuestionCountLatencyRow: Codable, Equatable, Hashable, Sendable {
    public let questionCount: Int
    public let fixtureProfile: String
    public let stateLengthKind: String
    public let p50ItemMS: Double
    public let p95ItemMS: Double
    public let prefillP50MS: Double
    public let prefillP95MS: Double
    public let perQuestionP50MS: Double
    public let perQuestionP95MS: Double
    public let placementProbeEnabled: Bool

    public init(
        questionCount: Int,
        fixtureProfile: String,
        stateLengthKind: String,
        p50ItemMS: Double,
        p95ItemMS: Double,
        prefillP50MS: Double,
        prefillP95MS: Double,
        perQuestionP50MS: Double,
        perQuestionP95MS: Double,
        placementProbeEnabled: Bool = false
    ) {
        self.questionCount = questionCount
        self.fixtureProfile = fixtureProfile
        self.stateLengthKind = stateLengthKind
        self.p50ItemMS = p50ItemMS
        self.p95ItemMS = p95ItemMS
        self.prefillP50MS = prefillP50MS
        self.prefillP95MS = prefillP95MS
        self.perQuestionP50MS = perQuestionP50MS
        self.perQuestionP95MS = perQuestionP95MS
        self.placementProbeEnabled = placementProbeEnabled
    }
}

/// One fresh-process completion for a candidate configuration (`B2`, `B4`, `B5`, `B8`).
public struct FreshProcessCompletion: Codable, Equatable, Hashable, Sendable {
    public let runIndex: Int
    public let pid: Int32
    public let processRole: QualificationProcessRole
    public let placementProbeEnabled: Bool
    public let idleBaselineBytes: UInt64
    public let peakFootprintBytes: UInt64?
    public let kernelLimitBytes: UInt64
    public let loadMS: Double
    public let steps: [StepFootprintSample]
    public let latencyRows: [QuestionCountLatencyRow]
    public let stopCondition: QualificationStopCondition?
    public let retryCount: Int
    public let mtlDecodeGPUTimeMS: Double?
    public let mtlIdlePreGPUTimeMS: Double?
    public let mtlIdlePostGPUTimeMS: Double?
    public let optionProbabilities: [[Double]]

    public init(
        runIndex: Int,
        pid: Int32,
        processRole: QualificationProcessRole,
        placementProbeEnabled: Bool = false,
        idleBaselineBytes: UInt64,
        peakFootprintBytes: UInt64?,
        kernelLimitBytes: UInt64,
        loadMS: Double,
        steps: [StepFootprintSample],
        latencyRows: [QuestionCountLatencyRow],
        stopCondition: QualificationStopCondition? = nil,
        retryCount: Int = 0,
        mtlDecodeGPUTimeMS: Double? = nil,
        mtlIdlePreGPUTimeMS: Double? = nil,
        mtlIdlePostGPUTimeMS: Double? = nil,
        optionProbabilities: [[Double]] = []
    ) {
        self.runIndex = runIndex
        self.pid = pid
        self.processRole = processRole
        self.placementProbeEnabled = placementProbeEnabled
        self.idleBaselineBytes = idleBaselineBytes
        self.peakFootprintBytes = peakFootprintBytes
        self.kernelLimitBytes = kernelLimitBytes
        self.loadMS = loadMS
        self.steps = steps
        self.latencyRows = latencyRows
        self.stopCondition = stopCondition
        self.retryCount = retryCount
        self.mtlDecodeGPUTimeMS = mtlDecodeGPUTimeMS
        self.mtlIdlePreGPUTimeMS = mtlIdlePreGPUTimeMS
        self.mtlIdlePostGPUTimeMS = mtlIdlePostGPUTimeMS
        self.optionProbabilities = optionProbabilities
    }
}

/// Dedicated `cb_eval` placement pass evidence (never mixed into timed rows; `B8`).
public struct DedicatedPlacementPass: Codable, Equatable, Hashable, Sendable {
    public let pid: Int32
    public let processRole: QualificationProcessRole
    public let placementProbeEnabled: Bool
    public let metalDeviceName: String?
    public let totalNodes: UInt64
    public let metalNodes: UInt64
    public let cpuNodes: UInt64
    public let mulMatMetal: UInt64
    public let mulMatCPU: UInt64

    public init(
        pid: Int32,
        processRole: QualificationProcessRole,
        placementProbeEnabled: Bool = true,
        metalDeviceName: String?,
        totalNodes: UInt64,
        metalNodes: UInt64,
        cpuNodes: UInt64,
        mulMatMetal: UInt64,
        mulMatCPU: UInt64
    ) {
        self.pid = pid
        self.processRole = processRole
        self.placementProbeEnabled = placementProbeEnabled
        self.metalDeviceName = metalDeviceName
        self.totalNodes = totalNodes
        self.metalNodes = metalNodes
        self.cpuNodes = cpuNodes
        self.mulMatMetal = mulMatMetal
        self.mulMatCPU = mulMatCPU
    }
}

/// Tokenizer parity and mismatch-refusal evidence captured on a physical floor device (`B3`, `B6`).
public struct DeviceTokenizerEvidence: Codable, Equatable, Hashable, Sendable {
    public let checkedRowCount: Int
    public let allTokenIDsMatchedReference: Bool
    public let digestMismatchRefused: Bool
    public let refusalReason: String?

    public init(
        checkedRowCount: Int,
        allTokenIDsMatchedReference: Bool,
        digestMismatchRefused: Bool,
        refusalReason: String?
    ) {
        self.checkedRowCount = checkedRowCount
        self.allTokenIDsMatchedReference = allTokenIDsMatchedReference
        self.digestMismatchRefused = digestMismatchRefused
        self.refusalReason = refusalReason
    }
}

/// State reuse agreement evidence on a floor device (`B7`, `MODEL-05`).
public struct DeviceStateReuseEvidence: Codable, Equatable, Hashable, Sendable {
    public let mode: String
    public let comparedPromptCount: Int
    public let maxAbsProbabilityDiff: Double
    public let allFinite: Bool

    public init(
        mode: String,
        comparedPromptCount: Int,
        maxAbsProbabilityDiff: Double,
        allFinite: Bool
    ) {
        self.mode = mode
        self.comparedPromptCount = comparedPromptCount
        self.maxAbsProbabilityDiff = maxAbsProbabilityDiff
        self.allFinite = allFinite
    }
}

/// macOS `section 33.13` 1,000 MiB memory-pressure probe and wired-memory check (`B3`).
public struct MacMemoryPressureEvidence: Codable, Equatable, Hashable, Sendable {
    public let pressureCommand: String
    public let survivedWithoutKill: Bool
    public let peakFootprintMiB: Double
    public let wiredBeforeLoadMiB: Double
    public let wiredAfterFirstItemMiB: Double
    public let wiredAfter200sIdleMiB: Double
    public let xpcPersistedAcrossAppexRecycle: Bool
    public let warmRestartMaxMS: Double
    public let metalShaderCompileSucceededInSandbox: Bool

    public init(
        pressureCommand: String,
        survivedWithoutKill: Bool,
        peakFootprintMiB: Double,
        wiredBeforeLoadMiB: Double,
        wiredAfterFirstItemMiB: Double,
        wiredAfter200sIdleMiB: Double,
        xpcPersistedAcrossAppexRecycle: Bool,
        warmRestartMaxMS: Double,
        metalShaderCompileSucceededInSandbox: Bool
    ) {
        self.pressureCommand = pressureCommand
        self.survivedWithoutKill = survivedWithoutKill
        self.peakFootprintMiB = peakFootprintMiB
        self.wiredBeforeLoadMiB = wiredBeforeLoadMiB
        self.wiredAfterFirstItemMiB = wiredAfterFirstItemMiB
        self.wiredAfter200sIdleMiB = wiredAfter200sIdleMiB
        self.xpcPersistedAcrossAppexRecycle = xpcPersistedAcrossAppexRecycle
        self.warmRestartMaxMS = warmRestartMaxMS
        self.metalShaderCompileSucceededInSandbox = metalShaderCompileSucceededInSandbox
    }
}

/// Full qualification evidence record for one device/build (`B2`–`B9`).
public struct DeviceQualificationRecord: Codable, Equatable, Hashable, Sendable {
    public let profile: String
    public let buildKind: QualificationBuildKind
    public let deviceClass: String
    public let hardwareModel: String
    public let osVersion: String
    public let osBuild: String
    public let memoryUnit: String
    public let capMiB: Double
    public let kernelLimitMiB: Double
    public let nCtx: Int
    public let nBatch: Int
    public let nUbatch: Int
    public let nThreads: Int
    public let nSeqMax: Int
    public let nOutputsMax: Int
    public let stateReuse: String
    public let completions: [FreshProcessCompletion]
    public let placementPass: DedicatedPlacementPass?
    public let tokenizerEvidence: DeviceTokenizerEvidence
    public let stateReuseEvidence: DeviceStateReuseEvidence
    public let macMemoryPressure: MacMemoryPressureEvidence?

    public init(
        profile: String,
        buildKind: QualificationBuildKind,
        deviceClass: String,
        hardwareModel: String,
        osVersion: String,
        osBuild: String,
        memoryUnit: String = "MiB",
        capMiB: Double,
        kernelLimitMiB: Double,
        nCtx: Int,
        nBatch: Int,
        nUbatch: Int,
        nThreads: Int,
        nSeqMax: Int,
        nOutputsMax: Int,
        stateReuse: String,
        completions: [FreshProcessCompletion],
        placementPass: DedicatedPlacementPass? = nil,
        tokenizerEvidence: DeviceTokenizerEvidence,
        stateReuseEvidence: DeviceStateReuseEvidence,
        macMemoryPressure: MacMemoryPressureEvidence? = nil
    ) {
        self.profile = profile
        self.buildKind = buildKind
        self.deviceClass = deviceClass
        self.hardwareModel = hardwareModel
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.memoryUnit = memoryUnit
        self.capMiB = capMiB
        self.kernelLimitMiB = kernelLimitMiB
        self.nCtx = nCtx
        self.nBatch = nBatch
        self.nUbatch = nUbatch
        self.nThreads = nThreads
        self.nSeqMax = nSeqMax
        self.nOutputsMax = nOutputsMax
        self.stateReuse = stateReuse
        self.completions = completions
        self.placementPass = placementPass
        self.tokenizerEvidence = tokenizerEvidence
        self.stateReuseEvidence = stateReuseEvidence
        self.macMemoryPressure = macMemoryPressure
    }
}

/// Complete qualification input bundle combining floor-mobile and floor-mac (Metal + CPU ref).
public struct QualificationSuiteBundle: Codable, Equatable, Hashable, Sendable {
    public let iosRecord: DeviceQualificationRecord?
    public let macMetalRecord: DeviceQualificationRecord?
    public let macCPUReferenceRecord: DeviceQualificationRecord?

    public init(
        iosRecord: DeviceQualificationRecord?,
        macMetalRecord: DeviceQualificationRecord?,
        macCPUReferenceRecord: DeviceQualificationRecord?
    ) {
        self.iosRecord = iosRecord
        self.macMetalRecord = macMetalRecord
        self.macCPUReferenceRecord = macCPUReferenceRecord
    }
}
