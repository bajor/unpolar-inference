import DecisionContract

/// Pure validator for `basal.json`, option codes, `CALIBRATION.json`, and DEC-02 rules.
enum BasalMetadataValidator {
    static func validate(
        _ metadata: BasalDirectoryDescriptor,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if metadata.promptFormat != BasalDirectoryDescriptor.requiredPromptFormat {
            reasons.append(
                .missingOrContradictingContractField(
                    field: "basal.json.prompt",
                    detail: "basal.json must declare prompt format 2"
                )
            )
        }
        let validReadout =
            metadata.readoutKind == BasalDirectoryDescriptor.requiredReadoutKind
            && metadata.readoutCodeCount == BasalDirectoryDescriptor.requiredOptionCodeCount
            && metadata.readoutPrefill == BasalDirectoryDescriptor.requiredReadoutPrefill
        if !validReadout {
            reasons.append(
                .missingOrContradictingContractField(
                    field: "basal.json.readout",
                    detail: "basal.json readout must match format-2 code logits contract"
                )
            )
        }
        validateOptionCodes(metadata, reasons: &reasons)
        validateCalibration(metadata, reasons: &reasons)
        validateNoBakedTask(metadata, reasons: &reasons)
    }

    private static func validateOptionCodes(
        _ metadata: BasalDirectoryDescriptor,
        reasons: inout [ArtifactRefusalReason]
    ) {
        for requiredCode in BasalDirectoryDescriptor.minimumRequiredOptionCodes
        where metadata.optionCodeTokenCounts[requiredCode] == nil {
            reasons.append(
                .optionCodeNotSingleToken(
                    code: requiredCode,
                    detail: "missing single-token check entry"
                )
            )
        }
        var seenTokenIDs: Set<Int> = []
        for code in metadata.optionCodeTokenCounts.keys.sorted() {
            let count = metadata.optionCodeTokenCounts[code] ?? 0
            guard count == 1 else {
                reasons.append(
                    .optionCodeNotSingleToken(
                        code: code,
                        detail: "tokenized to \(count) tokens instead of 1"
                    )
                )
                continue
            }
            guard let tokenID = metadata.optionCodeTokenIDs[code], tokenID >= 0 else {
                reasons.append(
                    .optionCodeNotSingleToken(
                        code: code,
                        detail: "missing or negative token ID mapping"
                    )
                )
                continue
            }
            if !seenTokenIDs.insert(tokenID).inserted {
                reasons.append(
                    .optionCodeNotSingleToken(
                        code: code,
                        detail: "shares token ID \(tokenID) with another option code"
                    )
                )
            }
        }
    }

    private static func validateCalibration(
        _ metadata: BasalDirectoryDescriptor,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if metadata.calibrationPromptFormat != BasalDirectoryDescriptor.requiredPromptFormat {
            reasons.append(
                .invalidCalibrationFormat(detail: "calibration file must declare prompt format 2")
            )
            return
        }
        let choiceTemp = metadata.calibrationTemperaturePerPrim["choice"]
        guard let choiceTemp, choiceTemp.isFinite && choiceTemp > 0 else {
            reasons.append(
                .invalidCalibrationFormat(
                    detail: "calibration missing valid finite positive 'choice' temperature"
                )
            )
            return
        }
        if let badPrim = findInvalidPrimitiveTemp(metadata.calibrationTemperaturePerPrim) {
            reasons.append(
                .invalidCalibrationFormat(detail: "invalid primitive temperature for '\(badPrim)'")
            )
            return
        }
        if let badBucket = findInvalidBucket(metadata.calibrationTemperaturePerBucket) {
            reasons.append(
                .invalidCalibrationFormat(detail: "invalid calibration bucket '\(badBucket)'")
            )
        }
    }

    private static func findInvalidPrimitiveTemp(_ temps: [String: Double]) -> String? {
        for key in temps.keys.sorted() {
            guard let value = temps[key], value.isFinite && value > 0 else {
                return key
            }
        }
        return nil
    }

    private static func findInvalidBucket(_ bucketsByPrim: [String: [String: Double]]) -> String? {
        for prim in bucketsByPrim.keys.sorted() {
            if let badKey = findInvalidBucketKey(in: bucketsByPrim[prim] ?? [:]) {
                return badKey
            }
        }
        return nil
    }

    private static func findInvalidBucketKey(in buckets: [String: Double]) -> String? {
        for bucketKey in buckets.keys.sorted() {
            let value = buckets[bucketKey]
            let valid =
                value.map { $0.isFinite && $0 > 0 } == true
                && ContractFormatRules.isValidBucketKey(bucketKey)
            if !valid {
                return bucketKey
            }
        }
        return nil
    }

    private static func validateNoBakedTask(
        _ metadata: BasalDirectoryDescriptor,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if let head = metadata.declaredCategoryHead, !head.isEmpty {
            reasons.append(.categoryHeadForbidden(name: head))
        }
        if !metadata.bakedQuestions.isEmpty {
            reasons.append(.bakedQuestionListForbidden(count: metadata.bakedQuestions.count))
        }
        if let promptText = metadata.ownPromptText, !promptText.isEmpty {
            reasons.append(.ownPromptTextForbidden)
        }
    }
}
