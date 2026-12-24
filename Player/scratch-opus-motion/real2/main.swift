import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
setvbuf(stdout, nil, _IOLBF, 0)
// usage: realclip2 CLIP MODE(dist|truth) MOTION(block|vtof) FIRST LAST [exports "idx:x,y,w,h;idx:..."] [tag]
// dist : A,B,C = consecutive DISTINCT frames (index = distinct index of A), metrics at alpha 1 (vs C) and alpha 0.5 (created edges, B|pred|C)
// truth: clip with true 60 distinct fps: A = f[k], B = f[k+2], truth = f[k+3]; predict alpha 0.5, score against truth
let args = CommandLine.arguments
let clip = args[1], mode = args[2], motionKind = args[3]
let first = Int(args[4])!, last = Int(args[5])!
var exports = [Int: (x: Int, y: Int, w: Int, h: Int)]()
if args.count > 6 { for e in args[6].split(separator: ";") { let p = e.split(separator: ":"); let r = p[1].split(separator: ",").map { Int($0)! }; exports[Int(p[0])!] = (r[0], r[1], r[2], r[3]) } }
let tag = args.count > 7 ? args[7] : "run"
let outDir = "/Users/parthsingh/Developer/ps5-framegen/Player/scratch-opus-motion/out/round2"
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
func grid(_ pb: CVPixelBuffer) -> [UInt8] {   // 480x270 luma samples
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let b = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), r = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    var g = [UInt8](repeating: 0, count: 480 * 270)
    for y in 0..<270 { for x in 0..<480 { g[y * 480 + x] = b[(y * 8 + 4) * r + x * 8 + 4] } }
    return g
}
func mad(_ a: [UInt8], _ b: [UInt8]) -> Double { var s = 0; for i in 0..<a.count { s += abs(Int(a[i]) - Int(b[i])) }; return Double(s) / Double(a.count) }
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
func luma(_ a: [UInt8]) -> [Int16] {
    var y = [Int16](repeating: 0, count: W * H)
    for i in 0..<(W * H) { let o = i * 4; y[i] = Int16((54 * Int(a[o + 2]) + 183 * Int(a[o + 1]) + 19 * Int(a[o])) >> 8) }
    return y
}
/// created edges: over pixels where B and C are both locally flat (|dx|+|dy| <= t codes) mean of max(0, grad(P) - max(grad B, grad C)); and the share of flat pixels where it is >= 3 codes
func createdEdges(_ p: [UInt8], _ b: [UInt8], _ c: [UInt8], t: Int16 = 3) -> (mean: Double, share: Double) {
    let yp = luma(p), yb = luma(b), yc = luma(c)
    var sum = 0.0, n = 0.0, big = 0.0
    for y in stride(from: 0, to: H - 1, by: 2) { for x in stride(from: 0, to: W - 1, by: 2) {
        let i = y * W + x
        func g(_ a: [Int16]) -> Int16 { abs(a[i + 1] - a[i]) + abs(a[i + W] - a[i]) }
        let gb = g(yb), gc = g(yc)
        if gb <= t && gc <= t {
            let gp = g(yp)
            let e = max(0, gp - max(gb, gc))
            sum += Double(e); n += 1; if e >= 3 { big += 1 }
        }
    } }
    return (n > 0 ? sum / n : 0, n > 0 ? 100 * big / n : 0)
}
func png(_ bgra: [UInt8], w: Int, h: Int, _ path: String) {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    for i in 0..<(w * h) { buf[i * 4] = bgra[i * 4 + 2]; buf[i * 4 + 1] = bgra[i * 4 + 1]; buf[i * 4 + 2] = bgra[i * 4]; buf[i * 4 + 3] = 255 }
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, ctx.makeImage()!, nil); CGImageDestinationFinalize(dst)
}
func exportTriple(_ name: String, _ r: (x: Int, y: Int, w: Int, h: Int), _ imgs: [[UInt8]]) {
    if r.w == W {   // whole frame: 4x downscale (nearest of every 4th pixel)
        let w4 = W / 4, h4 = H / 4; var o4 = [UInt8](repeating: 0, count: w4 * 3 * h4 * 4)
        for (k, im) in imgs.enumerated() { for y in 0..<h4 { for x in 0..<w4 { let o = (y * 4 * W + x * 4) * 4, d = (y * w4 * 3 + k * w4 + x) * 4; o4[d] = im[o]; o4[d + 1] = im[o + 1]; o4[d + 2] = im[o + 2] } } }
        png(o4, w: w4 * 3, h: h4, "\(outDir)/\(name).png"); return
    }
    var out = [UInt8](repeating: 0, count: r.w * 3 * r.h * 4)
    for (k, im) in imgs.enumerated() { for y in 0..<r.h { for x in 0..<r.w {
        let o = ((r.y + y) * W + r.x + x) * 4, d = (y * r.w * 3 + k * r.w + x) * 4
        out[d] = im[o]; out[d + 1] = im[o + 1]; out[d + 2] = im[o + 2]
    } } }
    png(out, w: r.w * 3, h: r.h, "\(outDir)/\(name).png")
}

var c = Config(); c.format = .p2160_60; c.verify = false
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

var fbCount = 0, fbGain = [Double]()
struct Row { var idx: Int; var gainFull = 0.0; var psnrB = 0.0; var psnrP = 0.0; var ce = 0.0, share = 0.0; var moving = true; var t = 0.0; var fell = false }
var rows = [Row]()
var window = [(Frame, [UInt8])]()   // recent distinct frames (dist) or recent frames (truth)
var prevGrid = [UInt8](); var dIdx = -1, fIdx = -1, nextID: UInt64 = 0
func process(_ i: Int, _ A: Frame, _ B: Frame, _ C: Frame, truthMode: Bool) {
    var r = Row(idx: i); r.t = B.pts
    guard let real = m.convertPlain(C), let rep = m.convertPlain(B) else { return }
    m.disableFallback = false
    let fell = m.forecastSync(A, B, alpha: 0.5) == nil
    m.disableFallback = true
    let gB = grid(B.image), gC = grid(C.image)
    let md = mad(gB, gC); r.moving = md >= 1 && md <= 30
    if !truthMode {
        if let t = m.forecastSync(A, B, alpha: 1.0), let pr = m.readBGRA(t) { r.psnrP = psnr(pr, real) } else { r.psnrP = psnr(rep, real) }
        r.psnrB = psnr(rep, real); r.gainFull = r.psnrP - r.psnrB
    }
    if let t = m.forecastSync(A, B, alpha: 0.5), let ph = m.readBGRA(t) {
        let ce = createdEdges(ph, rep, real); r.ce = ce.mean; r.share = ce.share
        if truthMode { r.psnrP = psnr(ph, real); r.psnrB = psnr(rep, real); r.gainFull = r.psnrP - r.psnrB }
        if let e = exports[i] { exportTriple("\(tag)_pair\(i)_a05", e, [rep, ph, real]) }
    }
    if !truthMode, let e = exports[i], let t = m.forecastSync(A, B, alpha: 1.0), let p1 = m.readBGRA(t) { exportTriple("\(tag)_pair\(i)_a10", e, [rep, p1, real]) }
    r.fell = fell
    rows.append(r)
}
while let sb = out.copyNextSampleBuffer() {
    guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
    if mode == "dist" {
        let g = grid(pb)
        let distinct = prevGrid.isEmpty || mad(prevGrid, g) > 0.5
        prevGrid = g
        if !distinct { continue }
        dIdx += 1
        if dIdx < first { continue }
        nextID += 1
        window.append((Frame(id: nextID, pts: CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)), arrival: 0, image: clone(pb), format: nil), g))
        if window.count > 3 { window.removeFirst() }
        if window.count == 3 { process(dIdx - 2, window[0].0, window[1].0, window[2].0, truthMode: false) }
        if dIdx - 2 >= last { break }
    } else {
        fIdx += 1
        if fIdx < first { continue }
        nextID += 1
        window.append((Frame(id: nextID, pts: Double(fIdx), arrival: 0, image: clone(pb), format: nil), []))
        if window.count > 4 { window.removeFirst() }
        if window.count == 4 { process(fIdx - 3, window[0].0, window[2].0, window[3].0, truthMode: true) }
        if fIdx - 3 >= last { break }
    }
}
reader.cancelReading()
let mv = rows.filter { $0.moving }
func mean(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
let wins = mv.filter { $0.gainFull > 0.05 }.count
let fbRows = mv.filter { $0.fell }
let winsNoFB = mv.filter { $0.gainFull > 0.05 && !$0.fell }.count
print(String(format: "%@ %@ [%@] pairs %d (moving %d): %@ gain mean %+.3f dB, wins %.0f%% | created edges @0.5: mean %.4f codes, ripple share %.3f%% of flat pixels | fallback %.1f%% of moving pairs (their mean gain if predicted %+.2f dB), wins with fallback counted as non-win %.0f%%",
             (clip as NSString).lastPathComponent, mode, motionKind, rows.count, mv.count, mode == "truth" ? "alpha-0.5 vs truth" : "full-step vs C",
             mean(mv.map { $0.gainFull }), 100 * Double(wins) / Double(max(mv.count, 1)), mean(mv.map { $0.ce }), mean(mv.map { $0.share }), 100 * Double(fbRows.count) / Double(max(mv.count, 1)), mean(fbRows.map { $0.gainFull }), 100 * Double(winsNoFB) / Double(max(mv.count, 1))))
for r in rows where exports[r.idx] != nil || ProcessInfo.processInfo.environment["ROWS"] != nil { print(String(format: "  pair %d (t=%.2f s): gain %+.2f dB (B %.2f, pred %.2f) created edges %.4f share %.3f%% moving %@", r.idx, r.t, r.gainFull, r.psnrB, r.psnrP, r.ce, r.share, r.moving ? "y" : "n")) }
