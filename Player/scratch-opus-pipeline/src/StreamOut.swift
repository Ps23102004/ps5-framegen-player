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

    init(_ c: Config) throws {
        // The vendored header documents nil on failure but Swift imports the initializer as non-failable.
        let created: SyphonMetalServer? = SyphonMetalServer(name: c.syphonName, device: GPU.shared.device, options: nil)
        guard let s = created else { throw PlayerError.device("cannot start Syphon server '\(c.syphonName)'") }
        server = s
        queue = GPU.shared.makeQueue("streamout")
        generated = c.syphonGenerated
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
            let t = p.texture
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
