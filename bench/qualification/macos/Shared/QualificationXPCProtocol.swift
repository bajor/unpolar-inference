import Foundation

@objc protocol MacOSQualXPCProtocol {
    func execute(requestJSON: String, reply: @escaping (String) -> Void)
}
