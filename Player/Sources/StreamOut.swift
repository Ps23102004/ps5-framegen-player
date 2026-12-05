// Owner: Sonnet. Syphon Metal server ("PS5 Capture" by default). publish() never blocks: newest-wins mailbox,
// at most 2 copies in flight on the GPU, busy -> drop + count. Syphon is vendored in vendor/Frameworks (BSD licence
// in the framework bundle; Main/build.sh embed it).
import Foundation
import Metal
import Syphon

final class StreamOut: @unchecked Sendable {
    /// Exposed for tests (newFrameImage readback).
    let server: SyphonMetalServer
    private let queue: MTLCommandQueue
    private let work = DispatchQueue(label: "streamout", qos: .userInitiated)
    private let generated: Bool
    private let maxInFlight = 2

    private let lock = NSLock()
    private var pending: Picture?
    private var scheduled = false
    private var inFlight = 0
    private var stopped = false
    private let gpuDone = DispatchGroup()
    private var nPublished = 0, nSuperseded = 0, nBusy = 0, nSkipped = 0
    // --hdr-display: pictures hold PQ BT.2020; OBS needs SDR, so each publish tone maps into a scratch texture first
    // (same toSDR curve as the SDR screen path). Ring of 3 > maxInFlight, touched only on `work`.
    private var toSDR: MTLComputePipelineState?
    private var scratch: [MTLTexture] = []
    private var scratchNext = 0

    init(_ c: Config) throws {
        // The vendored header documents nil on failure but Swift imports the initializer as non-failable.
        let created: SyphonMetalServer? = SyphonMetalServer(name: c.syphonName, device: GPU.shared.device, options: nil)
        guard let s = created else { throw PlayerError.device("cannot start Syphon server '\(c.syphonName)'") }
        server = s
        queue = GPU.shared.makeQueue("streamout")
        generated = c.syphonGenerated
        if HDR.display {
            let src = """
            #include <metal_stdlib>
            using namespace metal;
            \(HDR.msl)
            kernel void obsSDR(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                               constant float2 &pw [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
              if (g.x >= dst.get_width() || g.y >= dst.get_height()) return;
              dst.write(float4(saturate(toSDR(src.read(g).rgb, 1u, pw.x, pw.y)), 1.0), g);
            }
            """
            let lib = try GPU.shared.library(source: src)
            guard let f = lib.makeFunction(name: "obsSDR") else { throw PlayerError.gpu("missing obsSDR shader") }
            toSDR = try GPU.shared.device.makeComputePipelineState(function: f)
        }
    }

    /// --hdr-display only: PQ picture -> SDR scratch texture on cb. nil = publish the picture as is.
    private func sdrCopy(_ t: MTLTexture, _ cb: MTLCommandBuffer) -> MTLTexture? {
        guard let toSDR else { return nil }
        if scratch.first.map({ $0.width != t.width || $0.height != t.height }) ?? true {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: t.width, height: t.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            scratch = (0..<3).compactMap { _ in GPU.shared.device.makeTexture(descriptor: d) }
        }
        guard scratch.count == 3, let e = cb.makeComputeCommandEncoder() else { return nil }
        let out = scratch[scratchNext]; scratchNext = (scratchNext + 1) % 3
        var pw = SIMD2<Float>(HDR.peak, HDR.white)
        e.setComputePipelineState(toSDR); e.setTexture(t, index: 0); e.setTexture(out, index: 1)
        e.setBytes(&pw, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        e.dispatchThreads(MTLSize(width: t.width, height: t.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        e.endEncoding()
        return out
    }

    /// Does not consume the caller's lease reference; retains it while the copy is queued or in flight.
    func publish(_ p: Picture) {
        if p.kind == .predicted && !generated {
            lock.lock(); nSkipped += 1; lock.unlock()
            return
        }
        p.lease.retain()
        lock.lock()
        if stopped { lock.unlock(); p.lease.release(); return }
        let old = pending
        pending = p
        if old != nil { nSuperseded += 1 }
        let kick = !scheduled
        scheduled = true
        lock.unlock()
        old?.lease.release()
        if kick { work.async { [self] in drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let p = pending, !stopped else {
                let left = pending; pending = nil
                scheduled = false          // same critical section as the empty check: no lost wake-up
                lock.unlock()
                left?.lease.release()
                return
            }
            pending = nil
            if inFlight >= maxInFlight { nBusy += 1; lock.unlock(); p.lease.release(); continue }
            inFlight += 1
            gpuDone.enter()                // entered in the same critical section as the stopped check: stop() cannot miss it
            lock.unlock()

            guard let cb = queue.makeCommandBuffer() else {
                lock.lock(); inFlight -= 1; lock.unlock(); gpuDone.leave(); p.lease.release(); continue
            }
            let t = sdrCopy(p.texture, cb) ?? p.texture
            server.publishFrameTexture(t, on: cb, imageRegion: NSRect(x: 0, y: 0, width: t.width, height: t.height), flipped: false)
            cb.addCompletedHandler { [self] _ in
                lock.lock(); inFlight -= 1; nPublished += 1; lock.unlock()
                p.lease.release()
                gpuDone.leave()
            }
            cb.commit()
        }
    }

    var stats: String {
        lock.lock(); defer { lock.unlock() }
        return "syphon: published \(nPublished), superseded \(nSuperseded), dropped busy \(nBusy), skipped predicted \(nSkipped), clients \(server.hasClients)"
    }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        let p = pending; pending = nil
        lock.unlock()
        p?.lease.release()
        guard !wasStopped else { return }
        // Mailbox is closed. Queue a drain marker behind the worker's current iteration, then stop the server only when every
        // committed copy (and Syphon's own completion handler, which runs before ours on the same command buffer) is done.
        // The block retains self, hence the server, until then. The caller waits at most 1 s for the whole sequence; on
        // timeout the teardown simply finishes later on the completion path.
        let done = DispatchSemaphore(value: 0)
        work.async { [self] in
            gpuDone.notify(queue: work) { [self] in
                server.stop()
                done.signal()
            }
        }
        if done.wait(timeout: .now() + 1) == .timedOut {
            fputs("[syphon] stop: GPU copies still in flight after 1 s; the server will be stopped when they complete\n", stderr)
        }
    }
}
