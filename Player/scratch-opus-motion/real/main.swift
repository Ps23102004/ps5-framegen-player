import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let clip = args.count > 1 ? args[1] : "../testclips/colourA_4k30.mov"
let maxPairs = args.count > 2 ? Int(args[2])! : 120
let skip = args.count > 3 ? Int(args[3])! : 0
let motionKind = args.count > 4 ? args[4] : "block"
let pngPair = args.count > 5 ? Int(args[5])! : -1
let pngDir = "/Users/parthsingh/Developer/ps5-framegen/Player/scratch-opus-motion/out"
let W = 3840, H = 2160

func clone(_ s: CVPixelBuffer) -> CVPixelBuffer {
    var d: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &d)
    let dst = d!
    CVPixelBufferLockBaseAddress(s, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
    for p in 0..<2 {
        let sb = CVPixelBufferGetBaseAddressOfPlane(s, p)!, db = CVPixelBufferGetBaseAddressOfPlane(dst, p)!
        let sr = CVPixelBufferGetBytesPerRowOfPlane(s, p), dr = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
        for r in 0..<CVPixelBufferGetHeightOfPlane(s, p) { memcpy(db + r * dr, sb + r * sr, min(sr, dr)) }
    }
    CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(s, .readOnly)
    CVBufferPropagateAttachments(s, dst)
    return dst
}
func writePNG(_ bgra: [UInt8], crop: (x: Int, y: Int, w: Int, h: Int), _ path: String) {
    var buf = [UInt8](repeating: 0, count: crop.w * crop.h * 4)
    for y in 0..<crop.h { for x in 0..<crop.w { let o = ((crop.y + y) * W + crop.x + x) * 4, d = (y * crop.w + x) * 4; buf[d] = bgra[o + 2]; buf[d + 1] = bgra[o + 1]; buf[d + 2] = bgra[o]; buf[d + 3] = 255 } }
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: &buf, width: crop.w, height: crop.h, bitsPerComponent: 8, bytesPerRow: crop.w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let img = ctx.makeImage()!
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, img, nil); CGImageDestinationFinalize(dst)
}
func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var s = 0.0, n = 0.0
    for y in stride(from: 0, to: H, by: 2) { for x in stride(from: 0, to: W, by: 2) {
        let o = (y * W + x) * 4
        for k in 0..<3 { let d = Double(a[o + k]) - Double(b[o + k]); s += d * d }
        n += 3
    } }
    let mse = s / n
    return mse < 1e-9 ? 99 : 10 * log10(255 * 255 / mse)
}

var c = Config(); c.format = .p2160_30; c.verify = false
if motionKind == "vtof" { c.motion = .vtof }
let m = try Motion(c)
m.disableFallback = true
let asset = AVURLAsset(url: URL(fileURLWithPath: clip))
let track = try await asset.loadTracks(withMediaType: .video).first!
let reader = try AVAssetReader(asset: asset)
let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true])
out.alwaysCopiesSampleData = false
reader.add(out); reader.startReading()
var frames = [Frame]()
var id: UInt64 = 0, n = 0
var gains = [Double](), wins = 0, fb = 0, total = 0
var rows = [String]()
var meanConfs = [Double]()
var damaged = [Double]()
let heatPair = args.count > 6 ? Int(args[6])! : -1
while let sb = out.copyNextSampleBuffer(), total < maxPairs {
    guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
    n += 1; if n <= skip { continue }
    id += 1
    frames.append(Frame(id: id, pts: Double(id) / 30, arrival: Double(id) / 30, image: clone(pb), format: nil))
    if frames.count > 3 { frames.removeFirst() }
    if frames.count == 3 {
        let (A, B, C) = (frames[0], frames[1], frames[2])
        total += 1
        let tex = m.forecastSync(A, B, alpha: 1.0)
        let d = m.lastDiag
        meanConfs.append(d.meanConf)
        guard let t = tex, let pred = m.readBGRA(t), let real = m.convertPlain(C), let rep = m.convertPlain(B) else { fb += 1; rows.append(String(format: "pair %3d FALLBACK moving %.0f sat %.0f changed %.0f meanConf %.2f", total, d.moving, d.sat, d.changed, d.meanConf)); continue }
        if total == pngPair, let half = m.forecastSync(A, B, alpha: 0.5), let ph = m.readBGRA(half) {
            let crop = (x: 1100, y: 500, w: 1400, h: 800)
            writePNG(rep, crop: crop, pngDir + "/pair_B.png"); writePNG(ph, crop: crop, pngDir + "/pair_pred05.png"); writePNG(real, crop: crop, pngDir + "/pair_C.png")
            let mm = (x: 40, y: 1740, w: 720, h: 400)
            writePNG(ph, crop: mm, pngDir + "/hud_A_minimap_pred05.png"); writePNG(rep, crop: mm, pngDir + "/hud_A_minimap_B.png")
            let a1 = (x: 1920, y: 1080, w: 1920, h: 1080), a2 = (x: 0, y: 1080, w: 1920, h: 1080)
            writePNG(ph, crop: a1, pngDir + "/pair_pred05_br.png"); writePNG(rep, crop: a1, pngDir + "/pair_B_br.png")
            writePNG(ph, crop: a2, pngDir + "/pair_pred05_bl.png"); writePNG(rep, crop: a2, pngDir + "/pair_B_bl.png")
        }
        if let half = m.forecastSync(A, B, alpha: 0.5), let ph = m.readBGRA(half), let ra = m.convertPlain(A) {
            var st = 0, bad = 0
            var heat = [UInt8](repeating: 0, count: 960 * 540 * 4)
            for y in stride(from: 0, to: H, by: 2) { for x in stride(from: 0, to: W, by: 2) {
                let o = (y * W + x) * 4
                let same = ra[o] == rep[o] && ra[o + 1] == rep[o + 1] && ra[o + 2] == rep[o + 2] && real[o] == rep[o] && real[o + 1] == rep[o + 1] && real[o + 2] == rep[o + 2]
                let diff = ph[o] != rep[o] || ph[o + 1] != rep[o + 1] || ph[o + 2] != rep[o + 2]
                if same { st += 1; if diff { bad += 1 } }
                if total == heatPair && x % 4 == 0 && y % 4 == 0 {
                    let h = ((y / 4) * 960 + x / 4) * 4
                    if same && diff { heat[h] = 255; heat[h + 1] = 0; heat[h + 2] = 0 } else if same { heat[h] = 60; heat[h + 1] = 160; heat[h + 2] = 60 } else { heat[h] = rep[o]; heat[h + 1] = rep[o + 1]; heat[h + 2] = rep[o + 2] }
                    heat[h + 3] = 255
                }
            } }
            if total == heatPair { var full = [UInt8](repeating: 0, count: W * H * 4); for y in 0..<540 { for x in 0..<(960 * 4) { full[y * W * 4 + x] = heat[y * 960 * 4 + x] } }; writePNG(full, crop: (x: 0, y: 0, w: 960, h: 540), pngDir + "/static_damage_heat.png") }
            if st > 0 { damaged.append(100 * Double(bad) / Double(st)) }
        }
        let pp = psnr(pred, real), pr = psnr(rep, real)
        gains.append(pp - pr); if pp > pr + 0.05 { wins += 1 }
        rows.append(String(format: "pair %3d psnr pred %.2f repeat %.2f gain %+.2f  moving %.0f sat %.0f changed %.0f meanConf %.2f", total, pp, pr, pp - pr, d.moving, d.sat, d.changed, d.meanConf))
    }
}
reader.cancelReading()
rows.forEach { print($0) }
let mean = gains.isEmpty ? 0 : gains.reduce(0, +) / Double(gains.count)
print(String(format: "%@ [%@] pairs %d, fallback %d, mean full-step RGB PSNR gain over repeat-B %+.3f dB, wins (>0.05 dB) %d of %d (%.0f%%), meanConf p10/p50/p90 %.2f/%.2f/%.2f",
             (clip as NSString).lastPathComponent, motionKind, total, fb, mean, wins, gains.count, 100 * Double(wins) / Double(max(gains.count, 1)),
             meanConfs.sorted()[meanConfs.count / 10], meanConfs.sorted()[meanConfs.count / 2], meanConfs.sorted()[meanConfs.count * 9 / 10]))
print(String(format: "static pixels (A==B==C in RGB) altered by the alpha-0.5 warp: mean %.3f%%, p90 %.3f%%, max %.3f%% over %d pairs", damaged.reduce(0, +) / Double(max(damaged.count, 1)), damaged.sorted()[damaged.count * 9 / 10], damaged.max() ?? 0, damaged.count))
print("stats \(m.stats)")
