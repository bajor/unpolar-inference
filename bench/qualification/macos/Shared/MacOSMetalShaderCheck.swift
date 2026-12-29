import Foundation
import Metal

/// Verifies `MTLCreateSystemDefaultDevice()` + `makeLibrary(source:options:)` inside sandboxed XPC (`078`).
enum MacOSMetalShaderCheck {
    static func verifyInSandbox() -> [String: Any] {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return [
                "succeeded": false,
                "error": "MTLCreateSystemDefaultDevice returned nil",
            ]
        }
        let source = """
            #include <metal_stdlib>
            using namespace metal;
            kernel void unpolar_qual_noop(device float *buf [[buffer(0)]], uint id [[thread_position_in_grid]]) {
                buf[id] = buf[id] + 1.0f;
            }
            """
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try device.makeLibrary(source: source, options: nil)
            let elapsedMS = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            return [
                "succeeded": true,
                "device_name": device.name,
                "compile_ms": (elapsedMS * 100.0).rounded() / 100.0,
            ]
        } catch {
            return [
                "succeeded": false,
                "device_name": device.name,
                "error": error.localizedDescription,
            ]
        }
    }
}
