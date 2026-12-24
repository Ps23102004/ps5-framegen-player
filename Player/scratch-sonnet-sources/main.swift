// Scratch driver for LiveSource / FileSource / StreamOut. Not part of the app.
// usage: driver file CLIP PACE SECONDS [loop] | live [format] | stream
import AVFoundation
import Foundation
import Metal

func fcc(_ v: OSType) -> String { String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }, as: UTF8.self) }
let a = CommandLine.arguments
guard a.count >= 2 else { print("usage: driver file CLIP PACE SECONDS [loop] | live | stream"); exit(2) }

final class Collect: @unchecked Sendable {
    let lock = NSLock()
    var frames = 0, ids: [UInt64] = [], audioChunks = 0, audioFrames = 0, firstAudioPTS = 0.0, lastAudioPTS = 0.0
    var firstArrival = 0.0, lastArrival = 0.0, gaps = 0, badOrder = 0
    var info = ""
    var sumLate = 0.0
    var alate: [Double] = []
}

switch a[1] {
case "file":
    var c = Config()
    c.source = .file; c.clip = a[2]
    c.pace = Config.Pace(rawValue: a[3])!
    c.seconds = Double(a[4])!
    c.loop = a.count > 5 && a[5] == "loop"
    let src = try FileSource(c)
    print("description:", src.description)
    let col = Collect()
    let done = DispatchSemaphore(value: 0)
    src.onFinished = { done.signal() }
    try src.start(video: { f in
        col.lock.lock(); defer { col.lock.unlock() }
        if col.frames == 0 {
            let pb = f.image
            func att(_ k: CFString) -> String { (CVBufferCopyAttachment(pb, k, nil) as? String) ?? "nil" }
            col.info = "first frame \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) fmt '\(fcc(CVPixelBufferGetPixelFormatType(pb)))' planes \(CVPixelBufferGetPlaneCount(pb)) iosurface \(CVPixelBufferGetIOSurface(pb) != nil) matrix \(att(kCVImageBufferYCbCrMatrixKey)) primaries \(att(kCVImageBufferColorPrimariesKey)) transfer \(att(kCVImageBufferTransferFunctionKey)) chroma \(att(kCVImageBufferChromaLocationTopFieldKey)) fullrange(fmtdesc) \(String(describing: f.format?.extensions[kCMFormatDescriptionExtension_FullRangeVideo]))"
            col.firstArrival = f.arrival
        }
        if let l = col.ids.last, f.id <= l { col.badOrder += 1 }
        if let l = col.ids.last, f.id != l + 1 { col.gaps += 1 }
        col.ids.append(f.id)
        col.lastArrival = f.arrival
        col.frames += 1
    }, audio: { ch in
        col.lock.lock(); defer { col.lock.unlock() }
        if col.audioChunks == 0 { col.firstAudioPTS = ch.pts }
        col.lastAudioPTS = ch.pts
        col.audioChunks += 1
        col.alate.append((ch.arrival - ch.pts) * 1000)
        if (ch.arrival - ch.pts) > 0.002 { print(String(format: "  late audio chunk #%d at t=%.3f s: %.2f ms", col.audioChunks, ch.pts - col.firstAudioPTS, (ch.arrival - ch.pts) * 1000)) }
        col.audioFrames += ch.sample.numSamples
        if col.audioChunks == 1, let d = ch.sample.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee {
            col.info += "\naudio asbd rate \(asbd.mSampleRate) ch \(asbd.mChannelsPerFrame) bits \(asbd.mBitsPerChannel) flags \(asbd.mFormatFlags) arrival-pts \((ch.arrival - ch.pts) * 1000) ms"
        }
    })
    let tStart = hostNow()
    _ = done.wait(timeout: .now() + (Double(ProcessInfo.processInfo.environment["STOP_AFTER"] ?? "") ?? c.seconds + 3))
    let tEnd = hostNow()
    src.stop()
    col.lock.lock()
    print(col.info)
    print(src.stats)
    print("driver: frames \(col.frames), id gaps \(col.gaps), out-of-order \(col.badOrder), last id \(col.ids.last ?? 0), wall \(String(format: "%.3f", tEnd - tStart)) s, emitted span \(String(format: "%.3f", col.lastArrival - col.firstArrival)) s")
    print("driver: audio chunks \(col.audioChunks), frames \(col.audioFrames) (\(String(format: "%.3f", Double(col.audioFrames) / 48000)) s), pts span \(String(format: "%.3f", col.lastAudioPTS - col.firstAudioPTS)) s, first audio pts - slot0 \(String(format: "%.1f", (col.firstAudioPTS - (col.firstArrival)) * 1000)) ms")
    print("driver: audio arrival-pts ms: first \(col.alate.first ?? 0), median \(col.alate.sorted()[col.alate.count/2]), max \(col.alate.max() ?? 0), min \(col.alate.min() ?? 0)")
    col.lock.unlock()
case "cycle":
    // create, start, run briefly (pool full, decoder blocked), stop, release; 5 times
    for i in 1...5 {
        autoreleasepool {
            var c = Config(); c.source = .file; c.clip = a[2]; c.pace = .fps60; c.loop = true
            var src: FileSource? = try! FileSource(c)
            try! src!.start(video: { _ in }, audio: { _ in })
            Thread.sleep(forTimeInterval: 0.9 + Double(i) * 0.1)
            src!.stop()
            src = nil
            print("cycle \(i): stop + release OK")
        }
    }
    Thread.sleep(forTimeInterval: 0.3)
    print("cycle done, no trap")
case "live":
    var c = Config()
    if a.count > 2 { c.format = Config.CaptureFormat(rawValue: a[2]) ?? .best }; if a.count > 3 { c.device = a[3] }
    do { let s = try LiveSource(c); print("unexpected: found a device:", s.description); exit(1) }
    catch { print("LiveSource init failed (expected without card): \(error)") }
case "stream":
    var c = Config()
    c.syphonName = "PS5 Capture selftest"
    let so = try StreamOut(c)
    let pool = try TexturePool(count: 4, width: 640, height: 360, label: "t")
    // fill one texture solid BGRA (0x20,0x80,0xE0) via a shared staging texture
    let dev = GPU.shared.device
    let sd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 640, height: 360, mipmapped: false)
    sd.storageMode = .shared
    let stage = dev.makeTexture(descriptor: sd)!
    var px = [UInt8](repeating: 0, count: 640 * 360 * 4)
    for i in 0..<(640 * 360) { px[4*i] = 0x20; px[4*i+1] = 0x80; px[4*i+2] = 0xE0; px[4*i+3] = 255 }
    stage.replace(region: MTLRegionMake2D(0, 0, 640, 360), mipmapLevel: 0, withBytes: px, bytesPerRow: 640 * 4)
    let q = GPU.shared.makeQueue("fill")
    func makePic(_ kind: Picture.Kind) -> Picture? {
        guard let (t, lease) = pool.checkout() else { return nil }
        let cb = q.makeCommandBuffer()!, bl = cb.makeBlitCommandEncoder()!
        bl.copy(from: stage, to: t); bl.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return Picture(kind: kind, epoch: 1, id: 1, fraction: kind == .real ? 0 : 0.5, alpha: 0, texture: t, lease: lease, arrival: hostNow())
    }
    // 1. single real publish -> read back from the server
    let p = makePic(.real)!
    so.publish(p)
    Thread.sleep(forTimeInterval: 0.3)
    print("lease count after publish completed (expect 1): \(p.lease.count)")
    if let img = so.server.newFrameImage() {
        let rb = dev.makeBuffer(length: 640 * 360 * 4, options: .storageModeShared)!
        let cb = q.makeCommandBuffer()!, bl = cb.makeBlitCommandEncoder()!
        bl.copy(from: img, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 320, y: 180, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: rb, destinationOffset: 0, destinationBytesPerRow: 4, destinationBytesPerImage: 4)
        bl.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        let b = rb.contents().assumingMemoryBound(to: UInt8.self)
        print("syphon frame \(img.width)x\(img.height) centre pixel BGRA = \(b[0]),\(b[1]),\(b[2]),\(b[3]) (expect 32,128,224,255)")
    } else { print("FAIL: server has no frame") }
    // 2. predicted skipped when syphonGenerated off
    let pp = makePic(.predicted)!
    so.publish(pp)
    Thread.sleep(forTimeInterval: 0.1)
    print("predicted lease count (expect 1, skipped): \(pp.lease.count)")
    pp.lease.release()
    // 3. burst: 300 publishes of the same real picture from a tight loop; never blocks, leases balance
    let burst = makePic(.real)!
    let t = hostNow()
    for _ in 0..<300 { so.publish(burst) }
    let dt = hostNow() - t
    Thread.sleep(forTimeInterval: 0.5)
    print(String(format: "burst: 300 publish() calls took %.3f ms total (%.1f us each)", dt * 1000, dt / 300 * 1e6))
    print("burst lease count after drain (expect 1): \(burst.lease.count)")
    print(so.stats)
    burst.lease.release(); p.lease.release()
    print("pool available after releases (expect 4): \(pool.available)")
    so.stop()
    print("stopped; stats:", so.stats)
default: print("?")
}
