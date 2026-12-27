import Foundation

@objc public protocol MacOSMetalProbeXPCProtocol {
    func ping(reply: @escaping (String) -> Void)
    func runProbe(
        variant: String,
        deviceMode: String,
        idleHoldSeconds: Int32,
        runPlacementPass: Bool,
        reply: @escaping (String) -> Void
    )
    func sessionStart(
        variant: String,
        deviceMode: String,
        runPlacementPass: Bool,
        reply: @escaping (String) -> Void
    )
    func sessionSample(elapsedSeconds: Int32, reply: @escaping (String) -> Void)
    func sessionUnload(reply: @escaping (String) -> Void)
}
