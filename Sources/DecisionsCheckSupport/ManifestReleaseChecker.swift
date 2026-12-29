import DecisionContract
import Foundation
import ModelAdmission

package struct ManifestCheckOutcome {
    package let exitCode: Int32
    package let stdout: String?
    package let stderr: String?
}

package struct StaticManifestCheckContext: Sendable {
    package let contractPackage: LoadedContractPackage
    package let manifest: ReleaseArtifactManifest
    package let releaseDir: URL
    package let admitted: [AdmittedArtifact]
    package let reportPath: String?
    package let manifestOnly: Bool
    package let referenceBinaryPath: String?
    package let derivationRecordPath: String?
    package let parentModelPath: String?
}

package enum StaticManifestCheckResult: Sendable {
    case earlyOutcome(ManifestCheckOutcome)
    case admitted(StaticManifestCheckContext)
}

private struct ManifestCheckOptions {
    var manifestPath: String?
    var profileFilter: ModelProfileKind?
    var contractDir: String?
    var reportPath: String?
    var manifestOnly = false
    var referenceBinaryPath: String?
    var derivationRecordPath: String?
    var parentModelPath: String?

    static func parse(_ args: [String]) -> Self? {
        var opts = Self()
        var idx = 0
        while idx < args.count {
            let flag = args[idx]
            if flag == "--manifest-only" {
                opts.manifestOnly = true
                idx += 1
                continue
            }
            guard idx + 1 < args.count,
                opts.applyFlag(flag, value: args[idx + 1])
            else { return nil }
            idx += 2
        }
        return opts.manifestPath == nil ? nil : opts
    }

    private mutating func applyFlag(_ flag: String, value: String) -> Bool {
        switch flag {
        case "--manifest":
            manifestPath = value
        case "--profile":
            guard let kind = ModelProfileKind(rawValue: value) else { return false }
            profileFilter = kind
        case "--contract-dir":
            contractDir = value
        case "--report":
            reportPath = value
        case "--reference-bin":
            referenceBinaryPath = value
        case "--derivation-record":
            derivationRecordPath = value
        case "--parent-model":
            parentModelPath = value
        default:
            return false
        }
        return true
    }
}

package enum ManifestReleaseChecker {
    private static let maxManifestBytes = 256 * 1024

    package static func run(arguments: [String], usage: String) -> ManifestCheckOutcome {
        switch evaluateStatic(arguments: arguments, usage: usage) {
        case .earlyOutcome(let outcome):
            return outcome
        case .admitted(let context):
            return ManifestReportFormatter.admittedOutcome(
                context: context, deviceChecksByProfile: [:])
        }
    }

    package static func evaluateStatic(
        arguments: [String],
        usage: String
    ) -> StaticManifestCheckResult {
        guard let options = ManifestCheckOptions.parse(arguments) else {
            return .earlyOutcome(ManifestCheckOutcome(exitCode: 2, stdout: nil, stderr: usage))
        }
        let hasDerivationArgs =
            options.derivationRecordPath != nil || options.parentModelPath != nil
        if options.manifestOnly && hasDerivationArgs {
            let msg =
                "decisions check: --manifest-only cannot be combined with "
                + "--derivation-record or --parent-model"
            return .earlyOutcome(ManifestCheckOutcome(exitCode: 2, stdout: nil, stderr: msg))
        }
        let package: LoadedContractPackage
        do {
            package = try ContractPackageLoader.load(explicitPath: options.contractDir)
        } catch {
            return .earlyOutcome(
                ManifestCheckOutcome(exitCode: 2, stdout: nil, stderr: "\(error)")
            )
        }
        return evaluateManifest(options: options, package: package)
    }
}

extension ManifestReleaseChecker {
    private enum ManifestReadResult {
        case decoded(ReleaseArtifactManifest)
        case outcome(ManifestCheckOutcome)
    }

    private static func evaluateManifest(
        options: ManifestCheckOptions,
        package: LoadedContractPackage
    ) -> StaticManifestCheckResult {
        let manifestURL = URL(fileURLWithPath: options.manifestPath ?? "").standardizedFileURL
        let releaseDir = manifestURL.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        switch readAndDecodeManifest(at: manifestURL, options: options, package: package) {
        case .outcome(let earlyOutcome):
            return .earlyOutcome(earlyOutcome)
        case .decoded(let manifest):
            return scanAndValidate(
                manifest: manifest,
                manifestFilename: manifestURL.lastPathComponent,
                releaseDir: releaseDir,
                options: options,
                package: package
            )
        }
    }

    private static func readAndDecodeManifest(
        at manifestURL: URL,
        options: ManifestCheckOptions,
        package: LoadedContractPackage
    ) -> ManifestReadResult {
        let rawData: Data
        do {
            if let rejection = try checkManifestFileBounds(at: manifestURL) {
                return .outcome(
                    ManifestReportFormatter.refusalOutcome(
                        contractVersion: package.contractVersion,
                        releaseID: "unknown",
                        reasons: [rejection],
                        reportPath: options.reportPath
                    )
                )
            }
            rawData = try Data(contentsOf: manifestURL)
        } catch {
            return .outcome(
                ManifestCheckOutcome(
                    exitCode: 2,
                    stdout: nil,
                    stderr: "Failed to read manifest '\(options.manifestPath ?? "")': "
                        + error.localizedDescription
                )
            )
        }
        switch ManifestJSONDecoder.decode(rawData) {
        case .success(let manifest):
            return .decoded(manifest)
        case .failure(let error):
            return .outcome(
                ManifestReportFormatter.refusalOutcome(
                    contractVersion: package.contractVersion,
                    releaseID: "unknown",
                    reasons: [error.reason],
                    reportPath: options.reportPath
                )
            )
        }
    }

    private static func checkManifestFileBounds(
        at manifestURL: URL
    ) throws -> ArtifactRefusalReason? {
        let values = try manifestURL.resourceValues(
            forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        )
        if values.isSymbolicLink == true || values.isRegularFile != true {
            return .missingOrContradictingContractField(
                field: "manifest",
                detail: "manifest must be a regular non-symlink file"
            )
        }
        let size = values.fileSize ?? 0
        if size > maxManifestBytes {
            return .missingOrContradictingContractField(
                field: "manifest",
                detail: "manifest exceeds 256 KiB limit (\(size) bytes)"
            )
        }
        return nil
    }

    private static func scanAndValidate(
        manifest: ReleaseArtifactManifest,
        manifestFilename: String,
        releaseDir: URL,
        options: ManifestCheckOptions,
        package: LoadedContractPackage
    ) -> StaticManifestCheckResult {
        let scanResult: (digests: [String: BlobDigestSnapshot], refused: [ArtifactRefusalReason])
        do {
            scanResult = try ArtifactMetadataReader.scanReleaseFiles(
                in: releaseDir,
                manifestFilename: manifestFilename
            )
        } catch {
            return .earlyOutcome(
                ManifestCheckOutcome(
                    exitCode: 2,
                    stdout: nil,
                    stderr: "Failed to scan release files: \(error.localizedDescription)"
                )
            )
        }
        if !scanResult.refused.isEmpty {
            return .earlyOutcome(
                ManifestReportFormatter.refusalOutcome(
                    contractVersion: package.contractVersion,
                    releaseID: manifest.releaseID,
                    reasons: scanResult.refused,
                    reportPath: options.reportPath
                )
            )
        }
        return validateProfiles(
            manifest: manifest,
            releaseDir: releaseDir,
            digests: scanResult.digests,
            options: options,
            package: package
        )
    }

    private static func validateProfiles(
        manifest: ReleaseArtifactManifest,
        releaseDir: URL,
        digests: [String: BlobDigestSnapshot],
        options: ManifestCheckOptions,
        package: LoadedContractPackage
    ) -> StaticManifestCheckResult {
        let targets = resolveTargetProfiles(manifest: manifest, explicit: options.profileFilter)
        var admitted: [AdmittedArtifact] = []
        var refusals: [ArtifactRefusalReason] = []
        for target in targets {
            let result = validateSingleProfile(
                target: target,
                manifest: manifest,
                releaseDir: releaseDir,
                digests: digests,
                package: package
            )
            switch result {
            case .admitted(let artifact):
                admitted.append(artifact)
            case .refused(let reasons):
                refusals.append(contentsOf: reasons)
            }
        }
        guard refusals.isEmpty else {
            return .earlyOutcome(
                ManifestReportFormatter.refusalOutcome(
                    contractVersion: package.contractVersion,
                    releaseID: manifest.releaseID,
                    reasons: refusals,
                    reportPath: options.reportPath
                )
            )
        }
        return .admitted(
            StaticManifestCheckContext(
                contractPackage: package,
                manifest: manifest,
                releaseDir: releaseDir,
                admitted: admitted,
                reportPath: options.reportPath,
                manifestOnly: options.manifestOnly,
                referenceBinaryPath: options.referenceBinaryPath,
                derivationRecordPath: options.derivationRecordPath,
                parentModelPath: options.parentModelPath
            )
        )
    }

    private static func validateSingleProfile(
        target: ModelProfileKind,
        manifest: ReleaseArtifactManifest,
        releaseDir: URL,
        digests: [String: BlobDigestSnapshot],
        package: LoadedContractPackage
    ) -> ArtifactAdmissionResult {
        guard let spec = package.profiles[target] else {
            return .refused([.wrongProfile(expected: target, actual: "missing-contract-spec")])
        }
        let matchingProfile = manifest.profiles.first { $0.profile == target.rawValue }
        let descriptor =
            matchingProfile.map {
                ArtifactMetadataReader.readBasalDescriptor(releaseDir: releaseDir, profile: $0)
            }
            ?? BasalDirectoryDescriptor(
                promptFormat: nil,
                readoutKind: nil,
                readoutCodeCount: nil,
                readoutPrefill: nil,
                calibrationPromptFormat: nil,
                calibrationTemperaturePerPrim: [:],
                optionCodeTokenCounts: [:],
                optionCodeTokenIDs: [:]
            )
        let input = ArtifactInspectionInput(
            manifest: manifest,
            targetProfile: target,
            fileDigests: digests,
            basalMetadata: descriptor
        )
        return ArtifactValidation.validate(
            input,
            against: spec,
            basalRegister: package.basalRegister
        )
    }

    private static func resolveTargetProfiles(
        manifest: ReleaseArtifactManifest,
        explicit: ModelProfileKind?
    ) -> [ModelProfileKind] {
        if let explicit { return [explicit] }
        var seen: Set<ModelProfileKind> = []
        var ordered: [ModelProfileKind] = []
        for entry in manifest.profiles {
            if let kind = ModelProfileKind(rawValue: entry.profile), seen.insert(kind).inserted {
                ordered.append(kind)
            }
        }
        return ordered.isEmpty ? [.iosDecision] : ordered
    }
}

package enum ManifestReportFormatter {
    package static func refusalOutcome(
        contractVersion: Int,
        releaseID: String,
        reasons: [ArtifactRefusalReason],
        reportPath: String?
    ) -> ManifestCheckOutcome {
        let reasonStrings = reasons.map(\.description)
        let payload = CanonicalJSONValue.object([
            "contract_version": .int(Int64(contractVersion)),
            "refusal_reasons": .array(reasonStrings.map { .string($0) }),
            "release_id": .string(releaseID),
            "status": .string("refused"),
        ])
        _ = writeReportIfRequested(payload.canonicalString(), path: reportPath)
        let stderr = reasonStrings.map { "REFUSED: \($0)" }.joined(separator: "\n")
        return ManifestCheckOutcome(exitCode: 1, stdout: nil, stderr: stderr)
    }

    package static func admittedOutcome(
        context: StaticManifestCheckContext,
        deviceChecksByProfile: [ModelProfileKind: CanonicalJSONValue]
    ) -> ManifestCheckOutcome {
        let profileObjects = buildProfileObjects(
            admitted: context.admitted,
            deviceChecksByProfile: deviceChecksByProfile
        )
        let payload = CanonicalJSONValue.object([
            "contract_version": .int(Int64(context.contractPackage.contractVersion)),
            "profiles": .array(profileObjects),
            "release_id": .string(context.manifest.releaseID),
            "release_kind": .string(context.manifest.releaseKind.rawValue),
            "status": .string("admitted"),
        ])
        let report = payload.canonicalString()
        if let writeError = writeReportIfRequested(report, path: context.reportPath) {
            return ManifestCheckOutcome(exitCode: 2, stdout: nil, stderr: writeError)
        }
        return ManifestCheckOutcome(exitCode: 0, stdout: report, stderr: nil)
    }

    package static func runtimeFailureOutcome(
        context: StaticManifestCheckContext,
        failures: [String],
        deviceChecksByProfile: [ModelProfileKind: CanonicalJSONValue]
    ) -> ManifestCheckOutcome {
        let profileObjects = buildProfileObjects(
            admitted: context.admitted,
            deviceChecksByProfile: deviceChecksByProfile
        )
        let payload = CanonicalJSONValue.object([
            "contract_version": .int(Int64(context.contractPackage.contractVersion)),
            "failures": .array(failures.map { .string($0) }),
            "profiles": .array(profileObjects),
            "release_id": .string(context.manifest.releaseID),
            "release_kind": .string(context.manifest.releaseKind.rawValue),
            "status": .string("failed"),
        ])
        _ = writeReportIfRequested(payload.canonicalString(), path: context.reportPath)
        let stderr = failures.map { "FAILED: \($0)" }.joined(separator: "\n")
        return ManifestCheckOutcome(exitCode: 1, stdout: nil, stderr: stderr)
    }

    private static func buildProfileObjects(
        admitted: [AdmittedArtifact],
        deviceChecksByProfile: [ModelProfileKind: CanonicalJSONValue]
    ) -> [CanonicalJSONValue] {
        admitted.map { item in
            var entry: [String: CanonicalJSONValue] = [
                "basal_base_id": .string(item.basalBase.id),
                "ledger_load_increment": .uint(item.ledgerLoadIncrement),
                "model_bytes": .uint(item.modelBytes),
                "profile": .string(item.profile.rawValue),
                "status": .string("admitted"),
                "tokenizer_bytes": .uint(item.tokenizerBinding.bytes),
                "tokenizer_path": .string(item.tokenizerBinding.path),
                "tokenizer_sha256": .string(item.tokenizerBinding.sha256.rawValue),
                "tuple_sha256": .string(item.tupleSHA256.rawValue),
            ]
            if let checks = deviceChecksByProfile[item.profile] {
                entry["device_checks"] = checks
            }
            return .object(entry)
        }
    }

    private static func writeReportIfRequested(_ content: String, path: String?) -> String? {
        guard let path else { return nil }
        do {
            try (content + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return "Failed to write report '\(path)': \(error.localizedDescription)"
        }
    }
}

private struct ManifestDecodeError: Error {
    let reason: ArtifactRefusalReason
}

private enum ManifestJSONDecoder {
    private static let allowedReleaseKeys: Set<String> = [
        "schema", "kind", "release_kind", "release_id", "sequence", "created_at",
        "key_id", "audience", "stream_id", "trained_filters", "suggested_filters",
        "blobs", "profiles",
    ]
    private static let allowedProfileKeys: Set<String> = [
        "profile", "format", "runtime", "derivation", "ledger_load_increment",
        "tuple_sha256", "model_path", "fused_adapter_sha256", "tokenizer_path",
        "basal_json_path", "chat_template_path", "calibration_path", "basal_base_sha256",
        "provenance_path", "input_contract_sha256", "runtime_envelope_sha256",
        "min_app_version", "min_os_versions", "derived_from", "derivation_recipe_sha256",
        "derivation_record_sha256", "training_dataset_sha256", "measurement_record_sha256",
    ]

    static func decode(_ data: Data) -> Result<ReleaseArtifactManifest, ManifestDecodeError> {
        do {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw fail("manifest", "root must be a JSON object")
            }
            try rejectUnknownKeys(root, allowed: allowedReleaseKeys, scope: "release")
            let releaseKindRaw = try requireString(root, "release_kind")
            guard let releaseKind = ReleaseKind(rawValue: releaseKindRaw) else {
                throw fail("release_kind", "unsupported release_kind '\(releaseKindRaw)'")
            }
            return .success(
                ReleaseArtifactManifest(
                    schema: try requireInt(root, "schema"),
                    kind: try requireString(root, "kind"),
                    releaseKind: releaseKind,
                    releaseID: try requireString(root, "release_id"),
                    sequence: try requireUInt64(root, "sequence"),
                    createdAt: try optionalString(root, "created_at"),
                    keyID: try optionalString(root, "key_id"),
                    audience: try requireString(root, "audience"),
                    streamID: try requireString(root, "stream_id"),
                    trainedFilters: try decodeTrainedFilters(root["trained_filters"]),
                    suggestedFilters: try decodeSuggestedFilters(root["suggested_filters"]),
                    blobs: try decodeBlobs(root["blobs"]),
                    profiles: try decodeProfiles(root["profiles"])
                )
            )
        } catch let err as ManifestDecodeError {
            return .failure(err)
        } catch {
            return .failure(fail("manifest", "invalid JSON: \(error.localizedDescription)"))
        }
    }

    private static func decodeBlobs(_ raw: Any?) throws -> [BlobEntry] {
        guard let list = raw as? [[String: Any]] else {
            throw fail("blobs", "must be an array of blob objects")
        }
        return try list.map { entry in
            try rejectUnknownKeys(entry, allowed: ["path", "bytes", "sha256"], scope: "blobs")
            return BlobEntry(
                path: try requireString(entry, "path"),
                bytes: try requireUInt64(entry, "bytes"),
                sha256: try requireDigest(entry, "sha256")
            )
        }
    }

    private static func decodeProfiles(_ raw: Any?) throws -> [ProfileArtifactManifest] {
        guard let list = raw as? [[String: Any]] else {
            throw fail("profiles", "must be an array of profile objects")
        }
        return try list.map(decodeSingleProfile)
    }

    private static func decodeSingleProfile(
        _ entry: [String: Any]
    ) throws -> ProfileArtifactManifest {
        try rejectUnknownKeys(entry, allowed: allowedProfileKeys, scope: "profiles")
        let derivationRaw = try requireString(entry, "derivation")
        guard let derivation = ModelDerivationKind(rawValue: derivationRaw) else {
            throw fail("derivation", "unsupported derivation '\(derivationRaw)'")
        }
        return ProfileArtifactManifest(
            profile: try requireString(entry, "profile"),
            format: try requireString(entry, "format"),
            runtime: try requireString(entry, "runtime"),
            derivation: derivation,
            ledgerLoadIncrement: try requireUInt64(entry, "ledger_load_increment"),
            tupleSHA256: try requireDigest(entry, "tuple_sha256"),
            modelPath: try requireString(entry, "model_path"),
            tokenizerPath: try requireString(entry, "tokenizer_path"),
            basalJSONPath: try requireString(entry, "basal_json_path"),
            chatTemplatePath: try requireString(entry, "chat_template_path"),
            calibrationPath: try requireString(entry, "calibration_path"),
            provenancePath: try requireString(entry, "provenance_path"),
            basalBaseSHA256: try requireDigest(entry, "basal_base_sha256"),
            fusedAdapterSHA256: try optionalDigest(entry, "fused_adapter_sha256"),
            inputContractSHA256: try requireDigest(entry, "input_contract_sha256"),
            runtimeEnvelopeSHA256: try requireDigest(entry, "runtime_envelope_sha256"),
            minAppVersion: try requireString(entry, "min_app_version"),
            minOSVersions: try decodeMinOSVersions(entry["min_os_versions"]),
            derivedFrom: try optionalDigest(entry, "derived_from"),
            derivationRecipeSHA256: try optionalDigest(entry, "derivation_recipe_sha256"),
            derivationRecordSHA256: try optionalDigest(entry, "derivation_record_sha256"),
            trainingDatasetSHA256: try optionalDigest(entry, "training_dataset_sha256"),
            measurementRecordSHA256: try optionalDigest(entry, "measurement_record_sha256")
        )
    }

    private static func decodeMinOSVersions(_ raw: Any?) throws -> MinOSVersions {
        guard let dict = raw as? [String: Any], !dict.isEmpty else {
            throw fail("min_os_versions", "must be a non-empty object")
        }
        try rejectUnknownKeys(dict, allowed: ["ios", "ipados", "macos"], scope: "min_os_versions")
        return MinOSVersions(
            ios: try optionalString(dict, "ios"),
            ipados: try optionalString(dict, "ipados"),
            macos: try optionalString(dict, "macos")
        )
    }

    private static func decodeTrainedFilters(_ raw: Any?) throws -> [TrainedFilterEntry] {
        guard let list = raw as? [[String: Any]] else {
            throw fail("trained_filters", "must be an array")
        }
        return try list.map { entry in
            try rejectUnknownKeys(entry, allowed: ["filter", "pairs"], scope: "trained_filters")
            return TrainedFilterEntry(
                filter: try decodeFilterSpec(entry["filter"], field: "trained_filters.filter"),
                pairs: try requireUInt64(entry, "pairs")
            )
        }
    }

    private static func decodeSuggestedFilters(_ raw: Any?) throws -> [SuggestedFilterEntry] {
        guard let raw else { return [] }
        guard let list = raw as? [[String: Any]] else {
            throw fail("suggested_filters", "must be an array")
        }
        return try list.map { entry in
            try rejectUnknownKeys(
                entry,
                allowed: ["filter", "hiding_answers", "cluster_size"],
                scope: "suggested_filters"
            )
            guard let hiding = entry["hiding_answers"] as? [String] else {
                throw fail("suggested_filters.hiding_answers", "must be an array of strings")
            }
            return SuggestedFilterEntry(
                filter: try decodeFilterSpec(entry["filter"], field: "suggested_filters.filter"),
                hidingAnswers: hiding,
                clusterSize: try requireUInt64(entry, "cluster_size")
            )
        }
    }

    private static func decodeFilterSpec(_ raw: Any?, field: String) throws -> FilterSpecEntry {
        guard let dict = raw as? [String: Any] else {
            throw fail(field, "must be a filterSpec object")
        }
        try rejectUnknownKeys(dict, allowed: ["id", "question", "answers"], scope: field)
        guard let answers = dict["answers"] as? [String] else {
            throw fail("\(field).answers", "must be an array of strings")
        }
        return FilterSpecEntry(
            id: try requireString(dict, "id"),
            question: try requireString(dict, "question"),
            answers: answers
        )
    }

    private static func rejectUnknownKeys(
        _ dict: [String: Any],
        allowed: Set<String>,
        scope: String
    ) throws {
        if let first = dict.keys.filter({ !allowed.contains($0) }).sorted().first {
            throw fail("\(scope).\(first)", "unexpected property '\(first)'")
        }
    }

    private static func requireString(_ dict: [String: Any], _ key: String) throws -> String {
        guard let value = dict[key] as? String else {
            throw fail(key, "missing or non-string field '\(key)'")
        }
        return value
    }

    private static func optionalString(_ dict: [String: Any], _ key: String) throws -> String? {
        guard let raw = dict[key] else { return nil }
        guard let value = raw as? String else {
            throw fail(key, "field '\(key)' must be a string")
        }
        return value
    }

    private static func requireInt(_ dict: [String: Any], _ key: String) throws -> Int {
        guard let value = StrictJSON.int(dict[key]) else {
            throw fail(key, "missing or non-integer field '\(key)'")
        }
        return value
    }

    private static func requireUInt64(_ dict: [String: Any], _ key: String) throws -> UInt64 {
        guard let value = StrictJSON.uint64(dict[key]) else {
            throw fail(key, "missing or non-unsigned-integer field '\(key)'")
        }
        return value
    }

    private static func requireDigest(_ dict: [String: Any], _ key: String) throws -> SHA256Digest {
        let raw = try requireString(dict, key)
        guard let digest = SHA256Digest(rawValue: raw) else {
            throw fail(key, "invalid lowercase 64-hex SHA-256 '\(raw)'")
        }
        return digest
    }

    private static func optionalDigest(
        _ dict: [String: Any],
        _ key: String
    ) throws -> SHA256Digest? {
        guard let raw = try optionalString(dict, key) else { return nil }
        guard let digest = SHA256Digest(rawValue: raw) else {
            throw fail(key, "invalid lowercase 64-hex SHA-256 '\(raw)'")
        }
        return digest
    }

    private static func fail(_ field: String, _ detail: String) -> ManifestDecodeError {
        ManifestDecodeError(
            reason: .missingOrContradictingContractField(field: field, detail: detail)
        )
    }
}
