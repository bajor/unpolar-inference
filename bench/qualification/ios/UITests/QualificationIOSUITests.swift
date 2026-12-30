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

    /// `078p`: opens 12–15 active Mobile Safari tabs to create real WebKit background memory
    /// pressure, then runs 20 sequential posts x 3–5 filters inside `SafariWebExtensionHandler`.
    @MainActor
    func test05RealLoadSafariTabPressure() async throws {
        let env = ProcessInfo.processInfo.environment
        let targetTabs = max(12, min(15, Int(env["UNPOLAR_078P_TABS"] ?? "14") ?? 14))
        let posts = max(20, Int(env["UNPOLAR_078P_POSTS"] ?? "20") ?? 20)
        let minFilters = max(3, Int(env["UNPOLAR_078P_MIN_FILTERS"] ?? "3") ?? 3)
        let maxFilters = max(minFilters, Int(env["UNPOLAR_078P_MAX_FILTERS"] ?? "5") ?? 5)

        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        try await Task.sleep(for: .seconds(2))

        // Open (targetTabs - 1) distinct real public pages in separate Safari tabs so WebKit
        // WebContent/GPU/Networking processes hold genuine background memory pressure.
        let backgroundURLs = [
            "https://www.apple.com/",
            "https://developer.apple.com/",
            "https://webkit.org/",
            "https://www.swift.org/",
            "https://en.wikipedia.org/wiki/WebKit",
            "https://en.wikipedia.org/wiki/Safari_(web_browser)",
            "https://en.wikipedia.org/wiki/Swift_(programming_language)",
            "https://en.wikipedia.org/wiki/Memory-mapped_file",
            "https://www.w3.org/TR/",
            "https://www.iana.org/domains/reserved",
            "https://www.rfc-editor.org/",
            "https://httpbin.org/html",
            "https://www.gnu.org/",
            "https://www.kernel.org/",
        ]
        let bgCount = targetTabs - 1
        for idx in 0..<bgCount {
            let urlString = backgroundURLs[idx % backgroundURLs.count]
            guard let bgURL = URL(string: urlString) else { continue }
            safari.open(bgURL)
            try await Task.sleep(for: .seconds(2))
        }

        let nonce = "\(Int(Date().timeIntervalSince1970))_078p"
        let query =
            "command=real_load_session&posts=\(posts)&min_filters=\(minFilters)"
            + "&max_filters=\(maxFilters)&tabs=\(targetTabs)"
            + "&result_dir=qualify-078p&result_file=ios-078p-real-load.json&fresh_pid_exit=1"
        guard let qualURL = URL(string: "https://example.com/?r=\(nonce)#qualify?\(query)") else {
            XCTFail("Invalid URL for 078p real-load step")
            return
        }
        safari.open(qualURL)

        let marker = await waitForMarkerText(in: safari, prefix: "QUALIFY_DONE:", timeout: 300)
        let summary = "078p_real_load(tabs=\(targetTabs),posts=\(posts),filters=\(minFilters)-\(maxFilters)) -> \(marker ?? "TIMEOUT")"
        let attachment = XCTAttachment(string: summary)
        attachment.name = "ios-078p-real-load.txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertNotNil(marker, "Timed out waiting for Mobile Safari 078p real-load session")
        XCTAssertTrue(
            marker?.contains(":ok:") == true,
            "078p real-load step did not return status=ok: \(marker ?? "nil")"
        )
        try await Task.sleep(for: .seconds(2))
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
