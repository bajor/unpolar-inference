import DecisionContract

/// Scoped pre-qualification / `perf/*` experiment envelope override.
///
/// Kept in the non-product `RuntimeExperiments` target (reachable only by `decisions`,
/// `decisions-reference`, `bench`, and tests — never exported by `DecisionKit`) so
/// production app builds cannot bypass qualified `contract/profiles.yaml` values (`069`).
public struct ExperimentalEnvelopeOverride: Equatable, Hashable, Sendable {
    public enum Mode: Equatable, Hashable, Sendable {
        /// Supplies feasibility values while `contract/profiles.yaml` shapes stay `null` pre-`078`.
        case preQualification
        /// Explicit `perf/*` experiment override (`O01`/`O05`/`O10`/`O11`), flagged `experiment: true`.
        case experiment(experimentFlag: Bool)
    }

    public let mode: Mode
    public let nCtx: Int
    public let nBatch: Int
    public let nUbatch: Int
    public let nSeqMax: Int
    public let nOutputsMax: Int
    public let nThreads: Int
    public let stateReuse: StateReuseMode

    public init(
        mode: Mode,
        nCtx: Int,
        nBatch: Int,
        nUbatch: Int,
        nSeqMax: Int,
        nOutputsMax: Int,
        nThreads: Int,
        stateReuse: StateReuseMode = .sequenceCopy
    ) {
        self.mode = mode
        self.nCtx = nCtx
        self.nBatch = nBatch
        self.nUbatch = nUbatch
        self.nSeqMax = nSeqMax
        self.nOutputsMax = nOutputsMax
        self.nThreads = nThreads
        self.stateReuse = stateReuse
    }

    /// Feasibility defaults from `contract/profiles.yaml` before task `078` qualifies shapes.
    public static func preQualificationDefaults(
        for profile: ModelProfileKind
    ) -> ExperimentalEnvelopeOverride {
        switch profile {
        case .iosDecision:
            return ExperimentalEnvelopeOverride(
                mode: .preQualification,
                nCtx: 1024,
                nBatch: 512,
                nUbatch: 64,
                nSeqMax: 2,
                nOutputsMax: 2,
                nThreads: 4
            )
        case .macosDecision:
            return ExperimentalEnvelopeOverride(
                mode: .preQualification,
                nCtx: 2048,
                nBatch: 512,
                nUbatch: 128,
                nSeqMax: 2,
                nOutputsMax: 2,
                nThreads: 4
            )
        }
    }

    public enum OverrideError: Error, Equatable, Hashable, Sendable {
        case experimentFlagNotEnabled
        case envelopeViolation(RuntimeSettingsViolation)
    }

    /// Materialize a `RuntimeSettings` value while still enforcing every fixed `PERF-08` invariant.
    public func resolveSettings(
        for profile: ModelProfileKind,
        slice: RuntimeSlice,
        baseEnvelope: RuntimeEnvelope,
        requestedShape: RuntimeShapeRequest? = nil,
        actualBinarySHA256: SHA256Digest? = nil
    ) throws(OverrideError) -> RuntimeSettings {
        let replaceQualified: Bool
        switch mode {
        case .preQualification:
            replaceQualified = false
        case .experiment(let flag):
            guard flag else { throw .experimentFlagNotEnabled }
            replaceQualified = true
        }
        let materialized = RuntimeEnvelope(
            runtime: baseEnvelope.runtime,
            runtimeVersion: baseEnvelope.runtimeVersion,
            buildBinarySHA256: baseEnvelope.buildBinarySHA256,
            backend: baseEnvelope.backend,
            metal: baseEnvelope.metal,
            gpuOffload: baseEnvelope.gpuOffload,
            loadMode: baseEnvelope.loadMode,
            useExtraBufts: baseEnvelope.useExtraBufts,
            kvUnified: baseEnvelope.kvUnified,
            flashAttnType: baseEnvelope.flashAttnType,
            lazyMode: baseEnvelope.lazyMode,
            sequencesPerDecode: baseEnvelope.sequencesPerDecode,
            nRsSeq: baseEnvelope.nRsSeq,
            nSeqMax: replaceQualified ? nSeqMax : (baseEnvelope.nSeqMax ?? nSeqMax),
            nCtx: replaceQualified ? nCtx : (baseEnvelope.nCtx ?? nCtx),
            nBatch: replaceQualified ? nBatch : (baseEnvelope.nBatch ?? nBatch),
            nUbatch: replaceQualified ? nUbatch : (baseEnvelope.nUbatch ?? nUbatch),
            nOutputsMax: replaceQualified ? nOutputsMax : (baseEnvelope.nOutputsMax ?? nOutputsMax),
            nThreads: replaceQualified ? nThreads : (baseEnvelope.nThreads ?? nThreads),
            stateReuse: replaceQualified ? stateReuse : (baseEnvelope.stateReuse ?? stateReuse)
        )
        do {
            return try RuntimeSettings.build(
                for: profile,
                slice: slice,
                envelope: materialized,
                requestedShape: requestedShape,
                actualBinarySHA256: actualBinarySHA256
            )
        } catch {
            throw .envelopeViolation(error)
        }
    }
}
