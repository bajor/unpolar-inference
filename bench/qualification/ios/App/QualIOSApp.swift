import Foundation
import UIKit

@main
final class QualIOSAppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private let statusLabel = UILabel()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let exported = exportAppGroupTelemetry()
        let vc = UIViewController()
        vc.view.backgroundColor = .systemBackground
        statusLabel.numberOfLines = 0
        statusLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        statusLabel.text = "QualificationIOSApp\nExported files: \(exported.count)\n\(exported.joined(separator: "\n"))"
        statusLabel.accessibilityIdentifier = "qual.ios.export.status"
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        vc.view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            statusLabel.topAnchor.constraint(equalTo: vc.view.safeAreaLayoutGuide.topAnchor, constant: 24),
        ])
        let win = UIWindow(frame: UIScreen.main.bounds)
        win.rootViewController = vc
        win.makeKeyAndVisible()
        self.window = win
        return true
    }

    private func exportAppGroupTelemetry() -> [String] {
        let fm = FileManager.default
        guard let groupURL = fm.containerURL(
            forSecurityApplicationGroupIdentifier: "group.org.unpolar.HandlerMemoryProbe"
        ) else {
            return ["error:missing_app_group"]
        }
        guard let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return ["error:missing_documents"]
        }
        var copied: [String] = []
        for subdir in ["qualify-078", "qualify-078p"] {
            let srcDir = groupURL.appendingPathComponent("Library/Caches/\(subdir)", isDirectory: true)
            let dstDir = docsURL.appendingPathComponent("export/\(subdir)", isDirectory: true)
            try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
            guard let items = try? fm.contentsOfDirectory(atPath: srcDir.path) else {
                continue
            }
            for name in items.sorted() where name.hasSuffix(".json") {
                let src = srcDir.appendingPathComponent(name)
                let dst = dstDir.appendingPathComponent(name)
                try? fm.removeItem(at: dst)
                if (try? fm.copyItem(at: src, to: dst)) != nil {
                    copied.append("\(subdir)/\(name)")
                }
            }
        }
        return copied
    }
}
