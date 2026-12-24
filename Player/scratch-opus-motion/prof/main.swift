import Foundation
import CoreVideo
var c = Config(); c.format = .p2160_60
if ProcessInfo.processInfo.environment["VT"] != nil { c.motion = .vtof }
let m = try Motion(c)
func mk(_ id: UInt64, _ sh: Int) -> Frame {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &pb)
    let b = pb!
    CVPixelBufferLockBaseAddress(b, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    for j in 0..<2160 { for i in 0..<3840 { let x = i - sh; let v = (x / 7 &* 31 &+ (j / 7) &* 17) & 255; y[j * yr + i] = UInt8(16 + v % 200) } }
    let cc = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
    memset(cc, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * 1080)
    CVPixelBufferUnlockBaseAddress(b, [])
    return Frame(id: id, pts: 0, arrival: 0, image: b, format: nil)
}
let f = (0..<8).map { mk(UInt64($0 + 1), 12 * $0) }
for r in 0..<3 { for i in 1..<8 { _ = m.forecastSync(f[i - 1], f[i], alpha: 0.5) } }
var g = [Double]()
for r in 0..<4 { for i in 1..<8 { _ = m.forecastSync(f[i - 1], f[i], alpha: 0.5); if r > 0 { g.append(m.lastSyncGpuMs) } } }
g.sort(); print(String(format: "gpu ms (analysis + 1 warp) p50 %.2f min %.2f max %.2f", g[g.count / 2], g[0], g[g.count - 1]))
