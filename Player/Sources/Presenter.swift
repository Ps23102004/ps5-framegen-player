import AppKit
import CoreGraphics
import CoreText
import IOKit.graphics
import Metal
import QuartzCore
import Synchronization

private let presenterShaders = #"""
#include <metal_stdlib>
using namespace metal;

struct Varying {
    float4 position [[position]];
    float2 uv;
};

vertex Varying presentTriangle(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y, 0.0, 1.0), uv };
}

fragment float4 presentCopy(Varying v [[stage_in]], texture2d<float, access::read> source [[texture(0)]]) {
    return source.read(uint2(v.position.xy));
}

fragment float4 presentScale(Varying v [[stage_in]], texture2d<float> source [[texture(0)]]) {
    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
    return source.sample(linear, v.uv);
}
"""#

final class Presenter: @unchecked Sendable {
    private struct CommitRecord {
        let epoch: UInt64
        let id: UInt64
        let fraction: Double
        let commit: Double
        let drawableWait: Double
    }

    private struct Mailbox {
        // Only the lock-protected final check can commit. nextDrawable and
        // encoding run without this lock, so producers can supersede either.
        var epoch: UInt64 = 0
        var pending: Picture?
        var scheduled = false
        var stopped = false
        var hudEnabled: Bool
        var hudText = ""
        var expiredPredictions = 0
        var realSeq: UInt64 = 0
        var backoffSeq: UInt64 = 0      // round 2: nil-drawable retry sequence
        var backoffLive: UInt64 = 0     // round 2: sequence of the retry still pending (0 = none)
        var watchdogFires = 0           // warnings: no presentation outcome after 4 refreshes (may still resolve)
        var resetRetirements = 0        // round 6: retired unresolved by the 250 ms layer reset
        var gpuFailures = 0             // round 6: command buffers that failed
        var commits = [CommitRecord?](repeating: nil, count: 64)
        var nextCommit = 0
    }

    private struct Active {
        let serial: UInt64
        let picture: Picture
        var gpuDone = false
        var presentationDone = false
        var missed = false
        var time: Double?
    }

    private let work = DispatchQueue(label: "ps5.presenter", qos: .userInteractive)
    private var queue: MTLCommandQueue?
    private let copy: MTLRenderPipelineState
    private let scale: MTLRenderPipelineState
    private let blend: MTLRenderPipelineState
    private let hdrScreen: Bool
    private let pass = MTLRenderPassDescriptor()
    private var hud: PresentHUD?
    private let mailbox: Mutex<Mailbox>
    private let display: PresentDisplay?
    private let offscreen: MTLTexture?
    private let shown: (Picture, Double?) -> Void
    private let period: Double
    private let gridOrigin: Double
    private let simulatedTick: DispatchSourceTimer?

    // The present queue owns the active drawable and its simulated tick.
    private var active: Active?
    private var resettingLayer = false
    private var nextSerial: UInt64 = 0
    private var outstanding = 0
    private var maxOutstanding = 0

    var measuredRefresh: Double {
        if let measured = display?.meter.period, measured > 0 { return measured }
        return period
    }
    var presentedIsSimulated: Bool { offscreen != nil }
    var expiredPredictions: Int { mailbox.withLock { $0.expiredPredictions } }
    var watchdogFires: Int { mailbox.withLock { $0.watchdogFires } }
    var resetRetirements: Int { mailbox.withLock { $0.resetRetirements } }
    var gpuFailures: Int { mailbox.withLock { $0.gpuFailures } }

    /// Round 6: every terminal non-shown outcome of a submitted picture (replaced, stale epoch, expired, encode or
    /// GPU failure, layer reset, stop) is reported here once, just before its lease is released. Does not own a
    /// reference. Set once before the first submit (Pipeline.init); called on the producer or presenter queue.
    var onDiscard: ((Picture, String) -> Void)?

    private func drop(_ p: Picture?, _ why: String) {
        guard let p else { return }
        onDiscard?(p, why)
        p.lease.release()
    }

    func commitInfo(epoch: UInt64, id: UInt64, fraction: Double) -> (commit: Double, drawableWait: Double)? {
        mailbox.withLock { state in
            let capacity = state.commits.count
            var index = state.nextCommit
            for _ in 0..<capacity {
                index = (index + capacity - 1) % capacity
                guard let record = state.commits[index] else { return nil }
                if record.epoch == epoch, record.id == id, record.fraction == fraction {
                    return (record.commit, record.drawableWait)
                }
            }
            return nil
        }
    }

    init(_ c: Config, shown: @escaping (Picture, Double?) -> Void) throws {
        guard c.hz.isFinite, c.hz > 0, (1 / c.hz).isFinite else {
            throw PlayerError.usage("refresh rate must be positive and finite")
        }
        guard c.drawables == 2 || c.drawables == 3 else {
            throw PlayerError.usage("Metal supports two or three layer drawables")
        }
        guard c.headless || Thread.isMainThread else {
            throw PlayerError.device("initialize the presenter window on the main thread")
        }
        let gpu = GPU.shared
        let library = try gpu.library(source: presenterShaders)
        guard let vertex = library.makeFunction(name: "presentTriangle"),
              let copyFunction = library.makeFunction(name: "presentCopy"),
              let scaleFunction = library.makeFunction(name: "presentScale") else {
            throw PlayerError.gpu("missing presenter shader")
        }

        let pipe = MTLRenderPipelineDescriptor()
        pipe.vertexFunction = vertex
        pipe.fragmentFunction = copyFunction
        let attachment = pipe.colorAttachments[0]!
        // --hdr-display (window only): 10-bit drawables tagged PQ BT.2020 with EDR; pictures already hold PQ values.
        hdrScreen = HDR.display && !c.headless
        attachment.pixelFormat = hdrScreen ? .bgr10a2Unorm : .bgra8Unorm
        copy = try gpu.device.makeRenderPipelineState(descriptor: pipe)
        pipe.fragmentFunction = scaleFunction
        scale = try gpu.device.makeRenderPipelineState(descriptor: pipe)
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = hdrScreen ? .blendColor : .one   // HDR: HUD white at PQ 0.58 (~200 nits), not 10000
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        blend = try gpu.device.makeRenderPipelineState(descriptor: pipe)

        self.shown = shown
        period = 1 / c.hz
        gridOrigin = hostNow()
        mailbox = Mutex(Mailbox(hudEnabled: c.hud))
        queue = gpu.makeQueue("ps5.presenter.gpu")
        hud = try PresentHUD(device: gpu.device)
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store

        if c.headless {
            let size = try PresentDisplay.headlessSize(c.screen)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                       width: size.width, height: size.height,
                                                                       mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            guard let target = gpu.device.makeTexture(descriptor: descriptor) else {
                throw PlayerError.gpu("cannot allocate headless drawable")
            }
            offscreen = target
            display = nil
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: work)
            simulatedTick = timer
            timer.setEventHandler { [weak self] in self?.simulatePresentation() }
            timer.resume()
        } else {
            offscreen = nil
            simulatedTick = nil
            display = try PresentDisplay(c, device: gpu.device)
        }
    }

    deinit {
        // Work items retain this instance while they access queue-owned state.
        active?.picture.lease.release()
        closeMailbox()?.lease.release()
        simulatedTick?.cancel()
        closeDisplay()
    }

    /// Takes the caller's one reference, including when the picture is rejected.
    func submit(_ p: Picture) {
        var discarded: Picture?, why = "replaced"
        let wake = mailbox.withLock { state -> Bool in
            guard !state.stopped, p.epoch >= state.epoch else {
                discarded = p; why = "stale epoch"
                return false
            }
            if p.kind == .real { state.epoch = p.epoch }
            if let queued = state.pending, !Self.supersedes(p, queued) {
                discarded = p; why = "not newer"
                return false
            }
            discarded = state.pending
            state.pending = p
            if p.kind == .real { state.realSeq &+= 1 }
            if state.scheduled && state.backoffLive != 0 && p.kind == .real {
                state.backoffLive = 0           // cancels the delayed retry; pump now (round 2)
                return true
            }
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        drop(discarded, why)
        if wake { postPump() }
    }

    /// The given epoch is the first valid one.
    func invalidate(_ epoch: UInt64) {
        let discarded = mailbox.withLock { state -> Picture? in
            state.epoch = max(state.epoch, epoch)
            guard let queued = state.pending, queued.epoch < state.epoch else { return nil }
            state.pending = nil
            return queued
        }
        drop(discarded, "invalidated")
    }

    /// --hdr-display brightness mapping (CAEDRMetadata). nil = PQ values as captured (macOS default: clip above the
    /// display's headroom). hdr10(scale: N) = N nits of game light map to the Mac's SDR white, highlights up to 1000 nits
    /// tone mapped into the headroom instead of clipped. Bigger N = darker mid-tones. PS5_EDR=0...3 picks the start preset.
    nonisolated(unsafe) static let edrPresets: [(label: String, meta: CAEDRMetadata?)] = [
        ("raw", nil),
        ("w100", .hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 100)),
        ("w150", .hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 150)),
        ("w203", .hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 203)),
    ]
    var edrLabel: String { display.map { Self.edrPresets[$0.edrIndex].label } ?? "" }

    func setHUDText(_ s: String) {
        mailbox.withLock { $0.hudText = s }
    }

    func apply(_ a: Action) {
        switch a {
        case .toggleHUD:
            mailbox.withLock { $0.hudEnabled.toggle() }
        case .cycleEDR:
            guard let display, hdrScreen else { return }
            work.async { [self] in   // the work queue owns `layer` (replaceDrawablePool runs here too), as for toggleSync
                if !mailbox.withLock({ $0.stopped }) { display.setEDR((display.edrIndex + 1) % Self.edrPresets.count) }
            }
        case .toggleSync:
            guard let display else { return }
            work.async { [self] in
                if !mailbox.withLock({ $0.stopped }) {
                    display.layer.displaySyncEnabled.toggle()
                }
            }
        default:
            break
        }
    }

    func stop() {
        drop(closeMailbox(), "stopped")
        closeDisplay()
        work.async { [self] in
            simulatedTick?.cancel()
            drop(active?.picture, "stopped")
            active = nil
            outstanding = 0
        }
    }

    private func closeMailbox() -> Picture? {
        mailbox.withLock { state in
            state.stopped = true
            let discarded = state.pending
            state.pending = nil
            return discarded
        }
    }

    private func closeDisplay() {
        guard let display else { return }
        if Thread.isMainThread {
            display.stop()
        } else {
            DispatchQueue.main.async { display.stop() }
        }
    }

    private static func supersedes(_ next: Picture, _ old: Picture) -> Bool {
        if next.epoch != old.epoch { return next.epoch > old.epoch }
        return next.kind == .real || old.kind == .predicted
    }

    private func postPump() {
        work.async { [self] in autoreleasepool { pump(retryDelay: 0) } }
    }

    private func retryDrawable(after delay: Int, since realSeq: UInt64) {
        guard let wake = prepareWake(since: realSeq) else { return }
        let token = wake.token
        guard token != 0 else { postPump(); return }
        work.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, self.mailbox.withLock({ state -> Bool in
                guard state.backoffLive == token else { return false }
                state.backoffLive = 0
                return true
            }) else { return }
            autoreleasepool { self.pump(retryDelay: delay) }
        }
    }

    private func pump(retryDelay: Int) {
        guard active == nil, !resettingLayer, let wake = prepareWake() else { return }

        // Keep the candidate in the mailbox while nextDrawable may be blocked.
        let drawable: CAMetalDrawable?
        let drawableWait: Double
        if let display {
            let start = hostNow()
            drawable = display.layer.nextDrawable()
            drawableWait = hostNow() - start
        } else {
            drawable = nil
            drawableWait = 0
        }
        guard let target = drawable?.texture ?? offscreen else {
            retryDrawable(after: min(8, max(1, retryDelay * 2)), since: wake.realSeq)
            return
        }

        while let request = takeCandidate() {
            let (picture, text) = request
            if let text { hud?.update(text, at: hostNow()) }
            if let commands = encode(picture, to: target, drawHUD: text?.isEmpty == false),
               commit(commands, drawable: drawable, drawableWait: drawableWait, picture: picture) {
                return
            }
            drop(picture, "not committed")
        }
        continueOrIdle()
    }

    private func countIfExpired(_ picture: Picture, in state: inout Mailbox) -> Bool {
        guard picture.kind == .predicted, hostNow() >= picture.due + measuredRefresh else { return false }
        state.expiredPredictions += 1
        return true
    }

    private func prepareWake(since realSeq: UInt64? = nil) -> (realSeq: UInt64, token: UInt64)? {
        var discarded: Picture?
        let wake = mailbox.withLock { state -> (UInt64, UInt64)? in
            if !state.stopped, let picture = state.pending {
                if !countIfExpired(picture, in: &state) {
                    state.scheduled = true
                    // An accepted real during acquisition wakes immediately. Later reals
                    // can cancel the token published in this same mailbox transaction.
                    if let realSeq, realSeq == state.realSeq {
                        state.backoffSeq &+= 1
                        state.backoffLive = state.backoffSeq
                        return (state.realSeq, state.backoffLive)
                    }
                    return (state.realSeq, 0)
                }
                discarded = picture
                state.pending = nil
            }
            state.scheduled = false
            return nil
        }
        drop(discarded, "expired")
        return wake
    }

    private func takeCandidate() -> (Picture, String?)? {
        var discarded: Picture?
        let request = mailbox.withLock { state -> (Picture, String?)? in
            guard let picture = state.pending, !state.stopped else { return nil }
            state.pending = nil
            guard picture.epoch >= state.epoch, !countIfExpired(picture, in: &state) else {
                discarded = picture
                return nil
            }
            return (picture, state.hudEnabled ? state.hudText : nil)
        }
        drop(discarded, "expired or stale")
        return request
    }

    private func continueOrIdle() {
        if prepareWake() != nil { postPump() }
    }

    private func encode(_ p: Picture, to target: MTLTexture, drawHUD: Bool) -> MTLCommandBuffer? {
        guard let commands = queue?.makeCommandBuffer() else { return nil }
        pass.colorAttachments[0].texture = target
        let render = commands.makeRenderCommandEncoder(descriptor: pass)
        pass.colorAttachments[0].texture = nil
        guard let render else { return nil }

        let sameSize = target.width == p.texture.width && target.height == p.texture.height
        render.setRenderPipelineState(sameSize ? copy : scale)
        if !sameSize {
            let w = Double(target.width), h = Double(target.height)
            let sourceW = Double(p.texture.width), sourceH = Double(p.texture.height)
            let fit = min(w / sourceW, h / sourceH)
            let width = sourceW * fit, height = sourceH * fit
            render.setViewport(MTLViewport(originX: (w - width) / 2, originY: (h - height) / 2,
                                           width: width, height: height, znear: 0, zfar: 1))
        }
        render.setFragmentTexture(p.texture, index: 0)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        if drawHUD, let hud, hud.visible,
           target.width >= hud.texture.width + 24, target.height >= hud.texture.height + 24 {
            render.setRenderPipelineState(blend)
            if hdrScreen { render.setBlendColor(red: 0.58, green: 0.58, blue: 0.58, alpha: 1) }
            render.setViewport(MTLViewport(originX: 24, originY: 24, width: Double(hud.texture.width),
                                           height: Double(hud.texture.height), znear: 0, zfar: 1))
            render.setFragmentTexture(hud.texture, index: 0)
            render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        render.endEncoding()
        return commands
    }

    private func commit(_ commands: MTLCommandBuffer, drawable: CAMetalDrawable?,
                        drawableWait: Double, picture p: Picture) -> Bool {
        let serial = nextSerial
        let lease = p.lease

        var discarded: Picture?
        let committed = mailbox.withLock { state -> Bool in
            guard !state.stopped, p.epoch >= state.epoch else { return false }
            if let newer = state.pending, Self.supersedes(newer, p) { return false }
            guard !countIfExpired(p, in: &state) else { return false }
            state.epoch = p.epoch
            if let queued = state.pending, queued.epoch < state.epoch {
                discarded = queued
                state.pending = nil
            }
            lease.retain() // The separate callback reference may outlive GPU completion.
            // lead fix: attach the releasing completion handler only to a buffer that is really committed
            // (an uncommitted buffer's handler could fire on teardown and over-release the pump's reference).
            commands.addCompletedHandler { [weak self] completed in
                let time = hostNow()
                let succeeded = completed.status == .completed
                lease.release() // The submitted reference ends when this GPU read finishes.
                self?.work.async { [weak self] in self?.gpuCompleted(serial, succeeded: succeeded, at: time) }
            }
            if let drawable {
                drawable.addPresentedHandler { [weak self] d in
                    let time = d.presentedTime
                    self?.work.async { [weak self] in
                        self?.presented(serial, at: time.isFinite && time > 0 ? time : nil)
                    }
                }
                commands.present(drawable)
            }
            let commit = hostNow()
            commands.commit()
            state.commits[state.nextCommit] = CommitRecord(epoch: p.epoch, id: p.id, fraction: p.fraction,
                                                           commit: commit, drawableWait: drawableWait)
            state.nextCommit = (state.nextCommit + 1) % state.commits.count
            return true
        }
        if committed {
            active = Active(serial: serial, picture: p)
            nextSerial &+= 1
            outstanding += 1
            maxOutstanding = max(maxOutstanding, outstanding)
            watchPresentation(serial)   // round 7: every commit, so each one reaches shown-or-discard
        }
        drop(discarded, "stale epoch")
        return committed
    }

    private func gpuCompleted(_ serial: UInt64, succeeded: Bool, at time: Double) {
        guard active?.serial == serial else { return }
        active?.gpuDone = true
        if !succeeded {
            mailbox.withLock { $0.gpuFailures += 1 }
            active?.missed = true
            active?.presentationDone = true
            retireIfFinished()
        } else if presentedIsSimulated {
            let slot = floor((time - gridOrigin) / period) + 1
            let tick = gridOrigin + slot * period
            active?.time = tick
            scheduleTick(tick)
        } else {
            retireIfFinished()
        }
    }

    private func watchPresentation(_ serial: UInt64) {
        let now = DispatchTime.now()
        work.asyncAfter(deadline: now + min(0.250, 4 * measuredRefresh)) { [weak self] in
            guard let self, self.awaitingPresentation(serial) else { return }
            self.mailbox.withLock { $0.watchdogFires += 1 }
        }
        work.asyncAfter(deadline: now + .milliseconds(250)) { [weak self] in
            self?.resetPresentationIfStalled(serial)
        }
    }

    private func awaitingPresentation(_ serial: UInt64) -> Bool {
        guard let active, active.serial == serial else { return false }
        return (!active.gpuDone || !active.presentationDone) && !mailbox.withLock { $0.stopped }
    }

    /// Round 7 (Astra r6 P1): the terminal decision for a stalled commit is made HERE, on the presenter queue, at
    /// 250 ms: the picture is retired as discarded ("layer reset") at once, never after a main-queue hop, so every
    /// committed picture reaches shown-or-discard in bounded time and a late handler (serial no longer active) is
    /// ignored. Only the layer attachment waits for main; the pump stays paused until it lands.
    private func resetPresentationIfStalled(_ serial: UInt64) {
        guard awaitingPresentation(serial), let active else { return }
        if !active.gpuDone {
            // The old GPU buffer still owns its read lease. Give the new path its own queue and HUD texture.
            // Never install a nil queue (round 6): retry briefly, else keep the old one and say so.
            let device = GPU.shared.device
            var fresh: MTLCommandQueue?
            for attempt in 0..<5 {
                fresh = device.makeCommandQueue()
                if fresh != nil { break }
                if attempt < 4 { usleep(2000) }   // bounded: at most ~8 ms on the presenter queue, once per reset
            }
            if let fresh {
                fresh.label = "ps5.presenter.gpu"
                queue = fresh
            } else {
                fputs("Presenter: ERROR no new Metal command queue after reset; keeping the old queue\n", stderr)
            }
            hud = try? PresentHUD(device: device)   // round 7: allocation failure disables the overlay, never reuses
        }
        fputs("Presenter: retired a commit after 250 ms without a presentation outcome\n", stderr)
        retireIfFinished(afterReset: true)          // drop(..., "layer reset") -> onDiscard, synchronously here
        guard let display else { return }           // headless: nothing to reattach
        resettingLayer = true                        // pump paused until the new drawable pool is attached
        let replacement = display.replaceDrawablePool()
        DispatchQueue.main.async { [self] in
            display.attachLayer(replacement)
            work.async { [self] in
                resettingLayer = false
                continueOrIdle()                     // resume whatever queued while the layer was being replaced
            }
        }
    }

    private func scheduleTick(_ tick: Double) {
        simulatedTick?.schedule(deadline: .now() + max(0, tick - hostNow()), leeway: .nanoseconds(0))
    }

    private func simulatePresentation() {
        guard let active, let tick = active.time else { return }
        if hostNow() < tick {
            scheduleTick(tick)
        } else {
            presented(active.serial, at: tick)
        }
    }

    private func presented(_ serial: UInt64, at time: Double?) {
        guard active?.serial == serial else { return }
        active?.presentationDone = true
        active?.time = time
        retireIfFinished()
    }

    private func retireIfFinished(afterReset: Bool = false) {
        guard !resettingLayer, let active else { return }
        let resolved = active.gpuDone && active.presentationDone
        guard resolved || afterReset else { return }
        self.active = nil
        outstanding -= 1
        if resolved, !active.missed, !mailbox.withLock({ $0.stopped }) {
            shown(active.picture, active.time)
            active.picture.lease.release()
        } else {
            if !resolved { mailbox.withLock { $0.resetRetirements += 1 } }
            drop(active.picture, !resolved ? "layer reset" : active.missed ? "gpu failed" : "stopped")
        }
        continueOrIdle()
    }
}

private final class PresentHUD {
    let texture: MTLTexture
    private let context: CGContext
    private let font = CTFontCreateWithName("Menlo" as CFString, 22, nil)
    private let path: CGPath
    private var text = ""
    private var lastUpdate = -Double.infinity

    var visible: Bool { !text.isEmpty }

    init(device: MTLDevice) throws {
        let width = 1008, height = 96
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let texture = device.makeTexture(descriptor: descriptor),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: bitmap), context.data != nil else {
            throw PlayerError.gpu("cannot allocate presenter HUD")
        }
        self.texture = texture
        self.context = context
        path = CGPath(rect: CGRect(x: 16, y: 8, width: width - 32, height: height - 16), transform: nil)
    }

    // Runs on the presenter queue after any previous GPU use has finished.
    func update(_ text: String, at time: Double) {
        guard !text.isEmpty, text != self.text, time - lastUpdate >= 0.25, let bytes = context.data else { return }
        let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 0.68))
        context.fill(bounds)
        context.setBlendMode(.normal)
        context.textMatrix = .identity

        let styled = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let setter = CTFramesetterCreateWithAttributedString(styled)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, context)
        texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height),
                        mipmapLevel: 0, withBytes: bytes, bytesPerRow: context.bytesPerRow)
        self.text = text
        lastUpdate = time
    }
}

private final class PresentWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class RefreshMeter: NSObject {
    private let latest = Atomic<Double>(0)
    // The link runs on the main thread. Keep the ring and sorted sample
    // storage in place, with at most one removal and one insertion per tick.
    private var ring = [Double](repeating: 0, count: 120)
    private var sorted = [Double](repeating: 0, count: 120)
    private var count = 0
    private var replaceIndex = 0
    private var previous = 0.0

    var period: Double { latest.load(ordering: .relaxed) }

    @objc func tick(_ link: CADisplayLink) {
        let target = link.targetTimestamp
        guard target.isFinite, target > 0 else { return }
        let last = previous
        previous = target
        guard last > 0, target > last else { return }
        let interval = target - last

        if count == ring.count {
            if let index = sorted.firstIndex(of: ring[replaceIndex]) {
                for i in index..<(count - 1) { sorted[i] = sorted[i + 1] }
            }
        } else {
            count += 1
        }
        ring[replaceIndex] = interval
        replaceIndex = (replaceIndex + 1) % ring.count
        var insertion = count - 1
        while insertion > 0, interval < sorted[insertion - 1] {
            sorted[insertion] = sorted[insertion - 1]
            insertion -= 1
        }
        sorted[insertion] = interval
        let middle = count / 2
        let median = count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        latest.store(median, ordering: .relaxed)
    }
}

private final class PresentDisplay: @unchecked Sendable {
    private struct Screen {
        let id: CGDirectDisplayID
        let screen: NSScreen
        let current: CGDisplayMode
        let modes: [CGDisplayMode]

        var name: String { screen.localizedName }
        var builtin: Bool { CGDisplayIsBuiltin(id) != 0 }
        var native: (width: Int, height: Int) {
            if name.localizedCaseInsensitiveContains("LG ULTRAGEAR") { return (3840, 2160) }
            if builtin, hasSize(3456, 2234) { return (3456, 2234) }
            let usable = modes.filter { $0.isUsableForDesktopGUI() }
            let flagged = usable.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }
            let oneToOne = usable.filter { $0.width == $0.pixelWidth && $0.height == $0.pixelHeight }
            let choices = flagged.isEmpty ? oneToOne : flagged
            let mode = choices.max { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight } ?? current
            return (mode.pixelWidth, mode.pixelHeight)
        }

        private func hasSize(_ width: Int, _ height: Int) -> Bool {
            modes.contains { $0.pixelWidth == width && $0.pixelHeight == height }
        }
    }

    // After initialization, only the present queue accesses this reference.
    private(set) var layer: CAMetalLayer
    private(set) var edrIndex = 0
    let meter: RefreshMeter
    private let id: CGDirectDisplayID
    private let restoreMode: CGDisplayMode?
    private var window: PresentWindow?
    private var link: CADisplayLink?
    private var awake: NSObjectProtocol?

    static func headlessSize(_ name: String) throws -> (width: Int, height: Int) {
        if let selected = try select(name) { return selected.native }
        // The project's built-in target also defines the offscreen size when
        // headless playback runs without a WindowServer display.
        if name.lowercased() == "builtin" { return (3456, 2234) }
        throw PlayerError.device("no screen matching \(name)")
    }

    init(_ c: Config, device: MTLDevice) throws {
        guard let selected = try Self.select(c.screen) else {
            throw PlayerError.device("no screen matching \(c.screen); available: \(NSScreen.screens.map(\.localizedName).joined(separator: ", "))")
        }
        let size = selected.native
        let wanted = selected.builtin ? 120.0 : c.hz
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        guard !locked, CGDisplayIsAsleep(selected.id) == 0 else {
            throw PlayerError.device("screen is locked or \(selected.name) is asleep")
        }

        let modes = selected.modes.filter {
            $0.pixelWidth == size.width && $0.pixelHeight == size.height && $0.isUsableForDesktopGUI()
        }
        let matches = modes.filter { abs($0.refreshRate - wanted) <= 0.01 }
        let current = selected.current
        let preferred: CGDisplayMode
        let currentAtTarget = (current.pixelWidth, current.pixelHeight) == size &&
            (abs(current.refreshRate - wanted) <= 0.01 ||
                (selected.builtin && current.refreshRate == 0 && selected.screen.maximumFramesPerSecond == 120))
        if selected.builtin, currentAtTarget {
            preferred = current
        } else if let match = matches.first(where: { $0.width * 2 == size.width && $0.height * 2 == size.height })
                    ?? matches.min(by: { $0.width * $0.height < $1.width * $1.height }) {
            preferred = match
        } else {
            let offers = modes.map(Self.describe).joined(separator: "; ")
            throw PlayerError.device("\(selected.name) has no \(size.width)x\(size.height) native mode at \(wanted) Hz; offered: \(offers)")
        }

        id = selected.id
        let changed = !Self.matches(current, preferred)
        restoreMode = changed ? current : nil
        var opened = false
        defer {
            if !opened, changed { Self.restore(current, on: selected.id) }
        }
        if changed { try Self.setMode(preferred, on: selected.id) }
        let screen = try Self.verifiedScreen(selected.id, mode: preferred, nominalHz: wanted)
        if let actual = CGDisplayCopyDisplayMode(selected.id) {
            print("Presenter: verified \(screen.localizedName) mode \(Self.describe(actual))")
        }

        let colorSpace: CGColorSpace?
        switch c.colorspace {
        case .none: colorSpace = nil
        case .srgb: colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        case .rec709: colorSpace = CGColorSpace(name: CGColorSpace.itur_709)
        }
        let hdrScreen = HDR.display && !c.headless
        let backing = Self.makeLayer(device: device, sync: c.sync, drawables: c.drawables,
                                     colorSpace: hdrScreen ? CGColorSpace(name: CGColorSpace.itur_2100_PQ) : colorSpace,
                                     scale: screen.backingScaleFactor, size: CGSize(width: size.width, height: size.height), hdr: hdrScreen)
        if hdrScreen {
            print("Presenter: HDR screen output (PQ, BT.2020, 10-bit); EDR headroom now \(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)"
                  + " (1.0 = macOS has the display in SDR: turn on High Dynamic Range in System Settings > Displays)")
        }
        layer = backing
        if hdrScreen, let n = Int(ProcessInfo.processInfo.environment["PS5_EDR"] ?? ""), Presenter.edrPresets.indices.contains(n) {
            backing.edrMetadata = Presenter.edrPresets[n].meta; edrIndex = n
            print("Presenter: HDR screen mapping \(Presenter.edrPresets[n].label) (PS5_EDR=\(n))")
        }
        let window = PresentWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        self.window = window
        window.isReleasedWhenClosed = false
        window.level = .mainMenu + 1
        window.backgroundColor = .black
        window.isOpaque = true
        window.setFrame(screen.frame, display: false)
        let view = NSView(frame: window.contentLayoutRect)
        view.layer = backing
        view.wantsLayer = true
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSCursor.hide()

        let refresh = RefreshMeter()
        meter = refresh
        let displayLink = screen.displayLink(target: refresh, selector: #selector(RefreshMeter.tick(_:)))
        let hz = Float(wanted)
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        displayLink.add(to: .main, forMode: .common)
        link = displayLink
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated],
                                                     reason: "PS5 Player fullscreen playback")
        opened = true
    }

    private static func makeLayer(device: MTLDevice?, sync: Bool, drawables: Int, colorSpace: CGColorSpace?,
                                  scale: CGFloat, size: CGSize, hdr: Bool = false) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = hdr ? .bgr10a2Unorm : .bgra8Unorm
        layer.wantsExtendedDynamicRangeContent = hdr
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.displaySyncEnabled = sync
        layer.maximumDrawableCount = drawables
        layer.allowsNextDrawableTimeout = true
        layer.presentsWithTransaction = false
        layer.colorspace = colorSpace
        layer.contentsScale = scale
        layer.drawableSize = size
        return layer
    }

    /// Work queue (owner of `layer`). Applies to the current layer and to replacements (replaceDrawablePool copies edrMetadata).
    func setEDR(_ i: Int) {
        edrIndex = i
        layer.edrMetadata = Presenter.edrPresets[i].meta
        fputs("HDR screen mapping: \(Presenter.edrPresets[i].label)\n", stderr)
    }

    func replaceDrawablePool() -> CAMetalLayer {
        let replacement = Self.makeLayer(device: layer.device, sync: layer.displaySyncEnabled,
                                         drawables: layer.maximumDrawableCount, colorSpace: layer.colorspace,
                                         scale: layer.contentsScale, size: layer.drawableSize,
                                         hdr: layer.wantsExtendedDynamicRangeContent)
        replacement.edrMetadata = layer.edrMetadata
        layer = replacement
        return replacement
    }

    func attachLayer(_ replacement: CAMetalLayer) {
        window?.contentView?.layer = replacement
        CATransaction.flush()
    }

    func stop() {
        guard let window else { return }
        self.window = nil
        link?.invalidate()
        link = nil
        window.orderOut(nil)
        window.close()
        NSCursor.unhide()
        if let restoreMode { Self.restore(restoreMode, on: id) }
        if let awake {
            ProcessInfo.processInfo.endActivity(awake)
            self.awake = nil
        }
    }

    private static func id(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func select(_ name: String) throws -> Screen? {
        let builtin = name.lowercased() == "builtin"
        guard let screen = NSScreen.screens.first(where: { screen in
            if builtin { return id(screen).map { CGDisplayIsBuiltin($0) != 0 } ?? false }
            return screen.localizedName.localizedCaseInsensitiveContains(name)
        }), let displayID = id(screen) else { return nil }

        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            throw PlayerError.device("cannot read \(screen.localizedName) display mode")
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] ?? [mode]
        return Screen(id: displayID, screen: screen, current: mode, modes: modes)
    }

    private static func matches(_ current: CGDisplayMode, _ target: CGDisplayMode) -> Bool {
        current.width == target.width && current.height == target.height &&
        current.pixelWidth == target.pixelWidth && current.pixelHeight == target.pixelHeight &&
        abs(current.refreshRate - target.refreshRate) <= 0.01
    }

    private static func describe(_ mode: CGDisplayMode) -> String {
        "\(mode.width)x\(mode.height) pt, \(mode.pixelWidth)x\(mode.pixelHeight) px, \(mode.refreshRate) Hz"
    }

    private static func setMode(_ mode: CGDisplayMode, on id: CGDirectDisplayID) throws {
        var configuration: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&configuration)
        guard begin == .success, let configuration else {
            throw PlayerError.device("cannot begin display configuration (\(begin.rawValue))")
        }
        let configure = CGConfigureDisplayWithDisplayMode(configuration, id, mode, nil)
        guard configure == .success else {
            CGCancelDisplayConfiguration(configuration)
            throw PlayerError.device("cannot configure display mode (\(configure.rawValue))")
        }
        let complete = CGCompleteDisplayConfiguration(configuration, .forAppOnly)
        guard complete == .success else {
            throw PlayerError.device("cannot apply display mode (\(complete.rawValue))")
        }
    }

    private static func verifiedScreen(_ id: CGDirectDisplayID, mode: CGDisplayMode, nominalHz: Double) throws -> NSScreen {
        // AppKit may replace the NSScreen as its backing scale changes.
        let deadline = hostNow() + 1.5
        repeat {
            if let actual = CGDisplayCopyDisplayMode(id), matches(actual, mode),
               let screen = NSScreen.screens.first(where: { Self.id($0) == id }),
               actual.refreshRate > 0 || abs(Double(screen.maximumFramesPerSecond) - nominalHz) <= 0.01 {
                let width = Int((screen.frame.width * screen.backingScaleFactor).rounded())
                let height = Int((screen.frame.height * screen.backingScaleFactor).rounded())
                if width == mode.pixelWidth, height == mode.pixelHeight { return screen }
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        } while hostNow() < deadline
        let actual = CGDisplayCopyDisplayMode(id).map(describe) ?? "unavailable"
        throw PlayerError.device("could not verify display mode \(describe(mode)) and matching AppKit backing; read back \(actual)")
    }

    private static func restore(_ mode: CGDisplayMode, on id: CGDirectDisplayID) {
        do { try setMode(mode, on: id) }
        catch { fputs("Presenter: display restore failed (\(error)); app-only changes also revert at exit\n", stderr) }
    }
}

extension Presenter {
    static func selftest() -> Bool {
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("Presenter.selftest: Metal unavailable")
            return false
        }

        struct Observations {
            var count = 0
            var epoch: UInt64 = 0
            var time = 0.0
            var monotonic = true
            var validTime = true
        }
        let observed = Mutex(Observations())
        let released = Atomic<Int>(0)
        let finalPicture = DispatchSemaphore(value: 0)
        let groups = 20, batchSize = 50
        do {
            var c = Config()
            c.headless = true
            let presenter = try Presenter(c) { picture, time in
                observed.withLock { result in
                    result.count += 1
                    result.monotonic = result.monotonic && picture.epoch >= result.epoch
                    result.epoch = picture.epoch
                    if let time {
                        result.validTime = result.validTime && time > result.time
                            && time >= picture.ready && hostNow() >= time
                        result.time = time
                    } else {
                        result.validTime = false
                    }
                }
                if (picture.id + 1).isMultiple(of: UInt64(batchSize)) { finalPicture.signal() }
            }
            defer { presenter.stop() }
            let width = 256, height = 144
            let input = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                 height: height, mipmapped: false)
            input.storageMode = .shared
            input.usage = .shaderRead
            guard presenter.presentedIsSimulated, let texture = GPU.shared.device.makeTexture(descriptor: input) else {
                throw PlayerError.gpu("cannot allocate presenter selftest input")
            }
            let rowBytes = width * 4
            let black = [UInt8](repeating: 0, count: rowBytes * height)
            black.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!, bytesPerRow: rowBytes)
            }

            let expiredID = UInt64(groups * batchSize)
            let refresh = presenter.measuredRefresh
            let expiredDue = hostNow() - 2 * refresh
            let expiredLease = Lease()
            presenter.submit(Picture(kind: .predicted, epoch: 0, id: expiredID, fraction: 0.5, alpha: 0,
                                     texture: texture, lease: expiredLease, arrival: expiredDue - refresh,
                                     due: expiredDue, ready: expiredDue))
            presenter.work.sync {}
            guard presenter.expiredPredictions == 1, expiredLease.count == 0,
                  observed.withLock({ $0.count }) == 0,
                  presenter.commitInfo(epoch: 0, id: expiredID, fraction: 0.5) == nil else {
                throw PlayerError.gpu("expired prediction was not discarded")
            }

            @Sendable func submit(id: UInt64, epoch: UInt64, kind: Picture.Kind) {
                let now = hostNow()
                let lease = Lease { released.wrappingAdd(1, ordering: .relaxed) }
                presenter.submit(Picture(kind: kind, epoch: epoch, id: id,
                                         fraction: kind == .real ? 0 : 0.5, alpha: 0,
                                         texture: texture, lease: lease, arrival: now, due: now, ready: now))
            }

            var seed: UInt64 = 0x505335
            var epoch: UInt64 = 0
            for batch in 0..<groups {
                let base = UInt64(batch * 16 + 8)
                let firstID = UInt64(batch * batchSize)
                let samples: [UInt64] = (0..<(batchSize - 1)).map { _ in
                    seed = seed &* 6364136223846793005 &+ 1
                    return seed >> 32
                }
                presenter.invalidate(base)
                DispatchQueue.concurrentPerform(iterations: samples.count) { index in
                    let random = samples[index]
                    if random.isMultiple(of: 7) { presenter.invalidate(base + random % 4) }
                    submit(id: firstID + UInt64(index), epoch: base - 4 + random % 16,
                           kind: (random & 16) == 0 ? .predicted : .real)
                }
                epoch = base + 12
                submit(id: firstID + UInt64(batchSize - 1), epoch: epoch, kind: .real)
                guard finalPicture.wait(timeout: .now() + 5) == .success else {
                    throw PlayerError.gpu("timed out waiting for presenter selftest batch \(batch)")
                }
            }
            let maximum = presenter.work.sync { presenter.maxOutstanding }
            let observations = observed.withLock { $0 }
            let finished = released.load(ordering: .relaxed)
            let submitted = groups * batchSize
            guard let info = presenter.commitInfo(epoch: epoch, id: UInt64(submitted - 1), fraction: 0),
                  info.commit > 0, info.commit <= observations.time, info.drawableWait == 0 else {
                throw PlayerError.gpu("missing or invalid headless commit timing")
            }
            print("Presenter.selftest: measured submits=\(submitted), shown=\(observations.count), leases released=\(finished), max outstanding=\(maximum)")
            return observations.monotonic && observations.validTime && observations.epoch == epoch
                && observations.count >= groups && finished == submitted && maximum == 1
        } catch {
            print("Presenter.selftest: \(error)")
            return false
        }
    }
}
