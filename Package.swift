// swift-tools-version: 6.0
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
            name: "bench",
            targets: ["bench"]
        ),
    ],
    dependencies: [],
    targets: [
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
            dependencies: ["DecisionContract"],
            path: "Sources/BasalRuntime",
            resources: [
                .copy("PrivacyInfo.xcprivacy")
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
        .executableTarget(
            name: "decisions",
            dependencies: [
                "DecisionContract",
                "ModelAdmission",
                "BasalRuntime",
                "ModelPreparation",
            ],
            path: "Sources/decisions"
        ),
        .executableTarget(
            name: "bench",
            dependencies: [
                "DecisionContract",
                "BasalRuntime",
                "ModelPreparation",
            ],
            path: "bench/Sources"
        ),
        .testTarget(
            name: "DecisionKitTests",
            dependencies: [
                "DecisionContract",
                "ModelAdmission",
                "BasalRuntime",
                "ModelPreparation",
            ],
            path: "Tests/DecisionKitTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
