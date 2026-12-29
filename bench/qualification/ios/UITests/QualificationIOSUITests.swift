import Foundation
import XCTest

/// Drives real Mobile Safari + `SafariWebExtensionHandler` on physical `iPad Air M3` (`078`).
/// Split into per-PID test methods so each stays well under iPadOS's XCUITest runner timeout.
final class QualificationIOSUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func test01PingTokenizerMismatchAndStateReuse() async throws {
        try await runSafariStep(
            name: "ping",
            query: "command=ping&result_file=ios-00-ping.json&fresh_pid_exit=1",
            timeout: 45
        )
        try await runSafariStep(
            name: "tokenizer_mismatch",
            query: "command=tokenizer_mismatch&result_file=ios-01-tokenizer-mismatch.json&fresh_pid_exit=1",
            timeout: 45
        )
        try await runSafariStep(
            name: "state_reuse_check",
            query: "command=state_reuse_check&result_file=ios-02-state-reuse.json&fresh_pid_exit=1",
            timeout: 90
        )
    }

    @MainActor
    func test02QualifyFreshPIDRun1() async throws {
        try await runSafariStep(
            name: "qualify_run_1",
            query: "command=qualify_chunked&run_index=1&repetitions=3&result_file=ios-03-run-1.json&fresh_pid_exit=1",
            timeout: 180
        )
    }

    @MainActor
    func test03QualifyFreshPIDRun2() async throws {
        try await runSafariStep(
            name: "qualify_run_2",
            query: "command=qualify_chunked&run_index=2&repetitions=3&result_file=ios-03-run-2.json&fresh_pid_exit=1",
            timeout: 180
        )
    }

    @MainActor
    func test04QualifyFreshPIDRun3() async throws {
        try await runSafariStep(
            name: "qualify_run_3",
            query: "command=qualify_chunked&run_index=3&repetitions=3&result_file=ios-03-run-3.json&fresh_pid_exit=1",
            timeout: 180
        )
    }

    @MainActor
    func test05ExportContainingAppTelemetry() async throws {
        let app = XCUIApplication(bundleIdentifier: "org.unpolar.HandlerMemoryProbe")
        app.terminate()
        try await Task.sleep(for: .seconds(1))
        app.launch()
        let statusElement = app.staticTexts["qual.ios.export.status"]
        XCTAssertTrue(statusElement.waitForExistence(timeout: 20), "Containing app failed to launch for export")
        let exportText = statusElement.label
        let exportAttach = XCTAttachment(string: exportText)
        exportAttach.name = "ios-078-export-summary.txt"
        exportAttach.lifetime = .keepAlways
        add(exportAttach)
        for req in ["ios-00-ping.json", "ios-01-tokenizer-mismatch.json", "ios-02-state-reuse.json", "ios-03-run-1.json", "ios-03-run-2.json", "ios-03-run-3.json"] {
            XCTAssertTrue(exportText.contains(req), "Missing exported file \(req): \(exportText)")
        }
    }

    @MainActor
    private func runSafariStep(name: String, query: String, timeout: TimeInterval) async throws {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        try await Task.sleep(for: .seconds(2))
        let nonce = "\(Int(Date().timeIntervalSince1970))_\(name)"
        guard let url = URL(string: "https://example.com/?r=\(nonce)#qualify?\(query)") else {
            XCTFail("Invalid URL for step \(name)")
            return
        }
        safari.open(url)
        let marker = await waitForMarkerText(in: safari, prefix: "QUALIFY_DONE:", timeout: timeout)
        let summary = "\(name) -> \(marker ?? "TIMEOUT")"
        let attachment = XCTAttachment(string: summary)
        attachment.name = "ios-078-\(name).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertNotNil(marker, "Timed out waiting for Mobile Safari extension step '\(name)'")
        XCTAssertTrue(
            marker?.contains(":ok:") == true,
            "Step '\(name)' did not return status=ok: \(marker ?? "nil")"
        )
        try await Task.sleep(for: .seconds(2))
    }

    @MainActor
    private func waitForMarkerText(
        in safari: XCUIApplication,
        prefix: String,
        timeout: TimeInterval
    ) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var lastKeepAlive = Date()
        let keepAlivePoint = safari.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.95))
        keepAlivePoint.tap()
        while Date() < deadline {
            let predicate = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
            let staticMatch = safari.webViews.staticTexts.matching(predicate).firstMatch
            if staticMatch.exists {
                let label = staticMatch.label
                if label.hasPrefix(prefix) { return label }
                if let val = staticMatch.value as? String, val.hasPrefix(prefix) { return val }
            }
            if Date().timeIntervalSince(lastKeepAlive) >= 20.0 {
                keepAlivePoint.tap()
                lastKeepAlive = Date()
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }
}
