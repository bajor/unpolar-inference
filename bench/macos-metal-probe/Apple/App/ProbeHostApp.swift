import AppKit
import Foundation

@main
final class ProbeHostApp: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = ProbeHostApp()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let rect = NSRect(x: 0, y: 0, width: 420, height: 140)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "MacOS Metal Probe (069p)"
        let label = NSTextField(
            wrappingLabelWithString:
                "Enable MacOS Metal Probe Extension in Safari Settings -> Extensions "
                + "and allow http://127.0.0.1/* to execute sandboxed 069p probes."
        )
        label.frame = NSRect(x: 20, y: 20, width: 380, height: 100)
        win.contentView?.addSubview(label)
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }
}
