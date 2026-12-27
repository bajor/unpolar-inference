// swift-tools-version: 6.0
import Foundation
import PackageDescription

let package = Package(
    name: "DecisionKit",
    platforms: [
        .iOS("26.0"),
        .macOS("26.0"),
    ],
    products: [
        .library(
            name: "DecisionKit",
            targets: [
                "DecisionContract",
                "ModelAdmission",
                "BasalRuntime",
                "ModelPreparation",
            ]
        ),
        .library(
            name: "DecisionContract",
            targets: ["DecisionContract"]
        ),
        .library(
            name: "ModelAdmission",
            targets: ["ModelAdmission"]
        ),
        .library(
            name: "BasalRuntime",
            targets: ["BasalRuntime"]
        ),
        .library(
            name: "ModelPreparation",
            targets: ["ModelPreparation"]
        ),
        .executable(
            name: "decisions",
            targets: ["decisions"]
        ),
        .executable(
            name: "decisions-reference",
            targets: ["decisions-reference"]
        ),
        .executable(
            name: "bench",
            targets: ["bench"]
        ),
    ],
    dependencies: [],
    targets: [
        .binaryTarget(
            name: "LlamaRuntime",
            url: "https://github.com/bajor/unpolar-inference/releases/download/"
                + "llamacpp-b12110-54c34245c6b8/LlamaRuntime.xcframework.zip",
            checksum: "27cb54e96bb5f4f8790e89defc90b2ca0b6a18e92f0a6312481e0f49a865cef1"
        ),
        .binaryTarget(
            name: "LlamaReference",
            url: "https://github.com/bajor/unpolar-inference/releases/download/"
                + "llamacpp-b12110-54c34245c6b8/LlamaReference.xcframework.zip",
            checksum: "510c8f047011799a3d8163aa60bae3ae25983dde2038271f7f8e1b3e78b76d45"
        ),
        .target(
            name: "DecisionContract",
            dependencies: [],
            path: "Sources/DecisionContract"
        ),
        .target(
            name: "ModelAdmission",
            dependencies: ["DecisionContract"],
            path: "Sources/ModelAdmission"
        ),
        .target(
            name: "BasalRuntime",
            dependencies: [
                "DecisionContract",
                "LlamaRuntime",
            ],
            path: "Sources/BasalRuntime",
            resources: [
                .copy("PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedLibrary("c++"),
                .linkedFramework("Metal", .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "ModelPreparation",
            dependencies: [
                "DecisionContract",
                "ModelAdmission",
                "BasalRuntime",
            ],
            path: "Sources/ModelPreparation"
        ),
        .target(
            name: "DecisionsCheckSupport",
            dependencies: [
                "DecisionContract",
                "ModelAdmission",
            ],
            path: "Sources/DecisionsCheckSupport"
        ),
        .target(
            name: "RuntimeExperiments",
            dependencies: ["DecisionContract"],
            path: "Sources/RuntimeExperiments"
        ),
        .executableTarget(
            name: "decisions",
            dependencies: [
                "DecisionContract",
                "DecisionsCheckSupport",
                "ModelAdmission",
                "BasalRuntime",
                "ModelPreparation",
                "RuntimeExperiments",
            ],
            path: "Sources/decisions"
        ),
        .executableTarget(
            name: "decisions-reference",
            dependencies: [
                "DecisionContract",
                "DecisionsCheckSupport",
                "ModelAdmission",
                .target(name: "LlamaReference", condition: .when(platforms: [.macOS])),
                "RuntimeExperiments",
            ],
            path: "Sources/decisions-reference",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedLibrary("c++"),
            ]
        ),
        .executableTarget(
            name: "bench",
            dependencies: [
                "DecisionContract",
                "BasalRuntime",
                "ModelPreparation",
                "RuntimeExperiments",
            ],
            path: "bench/Sources"
        ),
        .testTarget(
            name: "BasalRuntimeTests",
            dependencies: [
                "DecisionContract",
                "BasalRuntime",
                "RuntimeExperiments",
            ],
            path: "Tests/BasalRuntimeTests"
        ),
        .testTarget(
            name: "DecisionKitTests",
            dependencies: [
                "DecisionContract",
                "ModelAdmission",
                "BasalRuntime",
                "ModelPreparation",
                "RuntimeExperiments",
            ],
            path: "Tests/DecisionKitTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)

// Local CLI SwiftPM iteration override strictly before publishing the immutable GitHub Release.
// Never activates in xcodebuild or CI (which always resolve the committed URL + checksum above).
if ProcessInfo.processInfo.environment["UNPOLAR_LOCAL_XCFRAMEWORK"] == "1" {
    let localBase =
        ProcessInfo.processInfo.environment["UNPOLAR_LOCAL_XCFRAMEWORK_DIR"]
        ?? ".build/local-xcframeworks"
    package.targets = package.targets.map { target in
        if target.name == "LlamaRuntime" {
            return .binaryTarget(
                name: "LlamaRuntime",
                path: "\(localBase)/LlamaRuntime.xcframework"
            )
        }
        if target.name == "LlamaReference" {
            return .binaryTarget(
                name: "LlamaReference",
                path: "\(localBase)/LlamaReference.xcframework"
            )
        }
        return target
    }
}
