// Owner: Sonnet. Elgato capture: one AVCaptureSession (card video + card audio), device locked across
// format selection and startRunning, verified after start and 1 s later, KVO guards, host-clock PTS.
// Adapted from research/probes/syphon_spike.swift (device/format/lock/disconnect) and capture_probe.swift
// (KVO guards, PTS -> host via synchronizationClock, permission preflight), base/ps5audio-blackhole-stable.swift (audio).
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

final class LiveSource: Source, @unchecked Sendable {
    /// One concrete (format, rate) offer from the device.
    private struct Choice {
        var format: AVCaptureDevice.Format
        var duration: CMTime
        var width: Int, height: Int
        var fps: Double
        var subtype: OSType
        var compressed: Bool
        var text: String {
            "\(width)x\(height) '\(fourCC(subtype))' \(compressed ? "compressed" : (LiveSource.isHDR(subtype) ? "10-bit (unsupported layout)" : HDR.isTenBit(subtype) ? "uncompressed 10-bit" : "uncompressed")) "
                + String(format: "%.3f fps", fps)
        }
    }

    private let c: Config
    private let videoDevice: AVCaptureDevice
    private let audioDevice: AVCaptureDevice?
    private let choice: Choice
    private let summary: String

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "live.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "live.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "live.audio", qos: .userInteractive)
    private let videoSink = VideoSink()
    private let audioSink = AudioSink()
    private var observations: [NSKeyValueObservation] = []
    private var observers: [NSObjectProtocol] = []
    private let lock = NSLock()
    private enum State { case idle, starting, running, stopped }
    private var state: State = .idle
    private let teardownDone = DispatchGroup()
    private var faults: [String] = []

    /// Optional extra (not part of `Source`): called once per loud fault (device disconnect, runtime error,
    /// format/duration change, delivered-buffer change). Called on an arbitrary queue.
    var onFault: ((String) -> Void)?

    var description: String { summary }

    // MARK: init: find the device, list everything, choose a format. No session is touched yet.

    init(_ c: Config) throws {
        self.c = c
        let videos = Self.discover(.video)
        Self.log("video devices: " + (videos.isEmpty ? "(none)" : videos.map {
            "'\($0.localizedName)' [\($0.uniqueID)] connected=\($0.isConnected) inUse=\($0.isInUseByAnotherApplication)"
        }.joined(separator: "; ")))
        let needles = c.device.map { [$0] } ?? ["Game Capture", "Elgato"]
        guard let device = videos.first(where: { d in needles.contains { d.localizedName.localizedCaseInsensitiveContains($0) } })
        else {
            throw PlayerError.device("device not found: no video device name contains \(needles.map { "'\($0)'" }.joined(separator: " or ")). "
                + "Available video devices: " + (videos.isEmpty ? "(none)" : videos.map { "'\($0.localizedName)'" }.joined(separator: ", "))
                + ". Use --device NAME.")
        }
        videoDevice = device
        Self.log("using video device '\(device.localizedName)' [\(device.uniqueID)] model \(device.modelID)")

        let offers = Self.offers(device)
        Self.log("formats (\(offers.count)):")
        for (i, o) in offers.enumerated() { Self.log("  [\(i)] \(o.text)") }
        choice = try Self.choose(offers, request: c.format, allowCompressed: c.allowCompressed, bits: c.bits)
        Self.log("chosen: \(choice.text)")

        if c.audio {
            let audios = Self.discover(.audio)
            Self.log("audio devices: " + (audios.isEmpty ? "(none)" : audios.map { "'\($0.localizedName)'" }.joined(separator: ", ")))
            audioDevice = audios.first(where: { d in needles.contains { d.localizedName.localizedCaseInsensitiveContains($0) } })
                ?? device.linkedDevices.first { $0.hasMediaType(.audio) }
            if let a = audioDevice { Self.log("using audio device '\(a.localizedName)'") }
            else { Self.log("WARNING: audio is on but no audio device matches \(needles); running video only") }
        } else {
            audioDevice = nil
        }
        summary = "live '\(device.localizedName)' \(choice.text)" + (audioDevice.map { ", audio '\($0.localizedName)'" } ?? ", no audio")
    }

    // MARK: discovery and format choice

    private static func discover(_ media: AVMediaType) -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType] = media == .video
            ? [.external, .builtInWideAngleCamera, .continuityCamera]
            : [.microphone, .external]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: media, position: .unspecified).devices
    }

    /// --audio-only (lead, 2026-11-29): the card's sound alone in its own capture session (no video), so game audio keeps
    /// playing while the video player restarts. Keep the returned objects alive.
    static func startAudioOnly(_ c: Config, onChunk: @escaping (AudioChunk) -> Void) throws -> (AVCaptureSession, AnyObject, DispatchQueue) {
        let needles = c.device.map { [$0] } ?? ["Game Capture", "Elgato"]
        guard let ad = discover(.audio).first(where: { d in needles.contains { d.localizedName.localizedCaseInsensitiveContains($0) } }) else {
            throw PlayerError.device("no audio device name contains \(needles); is the Elgato plugged in?")
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            sem.wait()
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw PlayerError.device("Microphone permission denied: allow PS5Player in System Settings > Privacy & Security > Microphone")
        }
        let session = AVCaptureSession(), sink = AudioSink(), q = DispatchQueue(label: "live.audio-only", qos: .userInteractive)
        sink.configure(session: session, onChunk: onChunk)
        let input = try AVCaptureDeviceInput(device: ad)
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = pcmSettings
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(out) else { throw PlayerError.device("cannot attach audio '\(ad.localizedName)'") }
        session.addInput(input); session.addOutput(out)
        out.setSampleBufferDelegate(sink, queue: q)
        session.commitConfiguration()
        session.startRunning()
        log("audio only: '\(ad.localizedName)' -> \(c.audioOut ?? "system default output")")
        return (session, sink, q)
    }

    /// Uncompressed formats the player takes (lower is better); nil = compressed or unknown FourCC.
    /// 8-bit first; 10-bit bi-planar x420 xf20 x422 xf22 (HDR10 from the card, tone mapped to SDR) after, or first with --bits 10.
    /// Other 10/16-bit layouts (x444 xf44 p010 p210 p410 p016 p216 p416 v210 v410) are listed but never selected.
    fileprivate static let hdrFourCCs: Set<String> = ["x444", "xf44", "p010", "p210", "p410", "p016", "p216", "p416", "v210", "v410"]
    fileprivate static func isHDR(_ subtype: OSType) -> Bool { hdrFourCCs.contains(fourCC(subtype)) }

    private static func uncompressedRank(_ subtype: OSType, bits: Int = 8) -> Int? {
        let ten = bits == 10 ? -10 : 0
        switch subtype {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: return 5 + ten
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return 6 + ten
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: return 7 + ten
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: return 8 + ten
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return 0
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return 1
        case kCVPixelFormatType_32BGRA: return 2
        case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs: return 3
        case kCVPixelFormatType_422YpCbCr8FullRange, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8Planar,
             kCVPixelFormatType_420YpCbCr8PlanarFullRange: return 4
        default: return nil
        }
    }

    /// Every (format, frame-rate range) pair. A range is one offer at its max rate; an extra offer at the min rate
    /// when it differs (e.g. 29.97 inside 29.97...59.94).
    private static func offers(_ device: AVCaptureDevice) -> [Choice] {
        var out: [Choice] = []
        for f in device.formats {
            let d = f.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(d)
            let sub = d.mediaSubType.rawValue
            for r in f.videoSupportedFrameRateRanges {
                out.append(Choice(format: f, duration: r.minFrameDuration, width: Int(dims.width), height: Int(dims.height),
                                  fps: r.maxFrameRate, subtype: sub, compressed: uncompressedRank(sub) == nil && !isHDR(sub)))
                if abs(r.maxFrameRate - r.minFrameRate) > 0.01 {
                    out.append(Choice(format: f, duration: r.maxFrameDuration, width: Int(dims.width), height: Int(dims.height),
                                      fps: r.minFrameRate, subtype: sub, compressed: uncompressedRank(sub) == nil && !isHDR(sub)))
                }
            }
        }
        return out
    }

    private static func choose(_ offers: [Choice], request: Config.CaptureFormat, allowCompressed: Bool, bits: Int) throws -> Choice {
        func matching(_ w: Int, _ h: Int, _ fps: Double, compressed: Bool) -> Choice? {
            offers.filter { !isHDR($0.subtype) && $0.width == w && $0.height == h && abs($0.fps - fps) < 0.5 && $0.compressed == compressed }
                .min { (uncompressedRank($0.subtype, bits: bits) ?? 99) < (uncompressedRank($1.subtype, bits: bits) ?? 99) }
        }
        let ladder: [(Int, Int, Double)] = request.spec.map { [($0.w, $0.h, $0.fps)] }
            ?? [(3840, 2160, 60), (3840, 2160, 30), (2560, 1440, 60)]
        // Uncompressed beats compressed: 2160p30 uncompressed wins over 2160p60 that only comes compressed.
        for compressed in allowCompressed ? [false, true] : [false] {
            for (w, h, fps) in ladder {
                if let m = matching(w, h, fps, compressed: compressed) { return m }
            }
        }
        let want = request == .best ? "best (2160p60, 2160p30, 1440p60)" : request.rawValue
        let skipped = (allowCompressed ? "" : " Compressed offers are ignored unless --allow-compressed.")
        let hdr = offers.filter { isHDR($0.subtype) }
        let hdrNote = hdr.isEmpty ? "" : " These 10-bit layouts are not supported (\(Set(hdr.map { fourCC($0.subtype) }).sorted().joined(separator: ", ")); "
            + "the player takes 8-bit 420v/420f or 10-bit x420/xf20/x422/xf22)."
        throw PlayerError.format("requested format \(want) is not offered" + (allowCompressed ? "" : " as uncompressed") + ".\(skipped)\(hdrNote) "
            + "Offered: " + offers.map(\.text).joined(separator: "; "))
    }

    // MARK: start / stop

    func start(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws {
        try sessionQueue.sync {
            guard lock.withLock({
                guard state == .idle else { return false }
                state = .starting
                return true
            }) else { return }
            do {
                try startSession(video: video, audio: audio)
            } catch {
                // Stop/fatal may already own shutdown. Only report a startup error if it won.
                if requestStop() { throw error }
            }
        }
    }

    private func startSession(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws {
        try preflight(.video)
        try checkCancellation()
        // L7: a denied microphone must not stop the video: run without card audio and say so.
        var useAudio = audioDevice
        if useAudio != nil {
            do { try preflight(.audio) } catch {
                try checkCancellation()
                Self.log("WARNING: \(error); continuing with video only")
                useAudio = nil
            }
            try checkCancellation()
        }
        guard videoDevice.isConnected else { throw PlayerError.device("'\(videoDevice.localizedName)' is not connected") }
        guard !videoDevice.isInUseByAnotherApplication else {
            throw PlayerError.device("'\(videoDevice.localizedName)' is in use by another application (OBS, Elgato Studio, ...); quit it first")
        }
        try checkCancellation()

        videoSink.configure(session: session, onFrame: video, fault: { [weak self] in self?.fault($0) })
        let ch = choice
        videoSink.validator = { Self.deliveredProblem($0, first: $1, choice: ch) }
        videoSink.onBad = { [weak self] msg in self?.fatal(msg) }
        audioSink.configure(session: session, onChunk: audio)
        let vOut = AVCaptureVideoDataOutput()
        vOut.alwaysDiscardsLateVideoFrames = true
        let native420 = HDR.biPlanar.contains(choice.subtype)   // 420v/420f and 10-bit x420/xf20/x422/xf22: no conversion
        if !native420 {
            // L2: compressed or non-NV12 card formats (2vuy, yuvs, BGRA, planar) are converted by the session: ask for
            // 420v IOSurface buffers. The first delivered frame is verified below.
            vOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        } else {
            vOut.videoSettings = [:]   // deliver the device's native bi-planar buffers untouched
        }
        vOut.setSampleBufferDelegate(videoSink, queue: videoQueue)

        let vIn = try AVCaptureDeviceInput(device: videoDevice)
        try checkCancellation()
        // L1: the configuration block is closed (committed) BEFORE the device is locked and startRunning() is called;
        // startRunning inside an open beginConfiguration throws NSGenericException (AVCaptureSession.h).
        session.beginConfiguration()
        do {
            try checkCancellation()
            guard session.canAddInput(vIn) else { throw PlayerError.device("cannot attach video input '\(videoDevice.localizedName)'") }
            session.addInput(vIn)
            try checkCancellation()
            guard session.canAddOutput(vOut) else { throw PlayerError.device("cannot attach video data output") }
            session.addOutput(vOut)
            try checkCancellation()
            if let ad = useAudio {
                do {
                    let aIn = try AVCaptureDeviceInput(device: ad)
                    try checkCancellation()
                    let o = AVCaptureAudioDataOutput()
                    // Same fixed format as FileSource and the BlackHole tee: 48 kHz float32 interleaved stereo.
                    o.audioSettings = Self.pcmSettings
                    if session.canAddInput(aIn), session.canAddOutput(o) {
                        session.addInput(aIn)
                        try checkCancellation()
                        session.addOutput(o)
                        try checkCancellation()
                        o.setSampleBufferDelegate(audioSink, queue: audioQueue)
                    } else { Self.log("WARNING: cannot attach audio '\(ad.localizedName)'; video only") }
                } catch {
                    try checkCancellation()
                    Self.log("WARNING: audio input '\(ad.localizedName)' failed: \(error.localizedDescription); video only")
                }
            }
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        try checkCancellation()

        // Lock, set format and durations, start, then unlock: the session cannot re-pick the format at start.
        try videoDevice.lockForConfiguration()
        var locked = true
        defer { if locked { videoDevice.unlockForConfiguration() } }
        try checkCancellation()
        videoDevice.activeFormat = choice.format
        try checkCancellation()
        videoDevice.activeVideoMinFrameDuration = choice.duration
        try checkCancellation()
        videoDevice.activeVideoMaxFrameDuration = choice.duration
        try checkCancellation()

        observers = [
            NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: videoDevice, queue: nil) { [weak self] _ in
                self?.fault("DEVICE DISCONNECTED: '\(self?.videoDevice.localizedName ?? "?")' was unplugged or lost")
            },
            NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
                let e = n.userInfo?[AVCaptureSessionErrorKey] as? NSError
                self?.fault("SESSION RUNTIME ERROR: \(e.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" } ?? "unknown")")
            },
        ]
        try lock.withLock {
            guard state == .starting else { throw CancellationError() }
            state = .running
        }
        session.startRunning()
        videoDevice.unlockForConfiguration(); locked = false
        try checkCancellation()
        guard session.isRunning else {
            throw PlayerError.device("capture session failed to start for '\(videoDevice.localizedName)'")
        }
        if let m = mismatch() {
            throw PlayerError.format("active mode differs from the selection right after startRunning: \(m)")
        }
        try checkCancellation()
        Self.log("active at start: \(activeText())")
        try checkCancellation()

        // KVO guards (installed after our own configuration so only foreign changes fire).
        observations = [
            videoDevice.observe(\.activeFormat, options: [.new]) { [weak self] _, _ in self?.checkActive("activeFormat changed") },
            videoDevice.observe(\.activeVideoMinFrameDuration, options: [.new]) { [weak self] _, _ in self?.checkActive("min frame duration changed") },
            videoDevice.observe(\.activeVideoMaxFrameDuration, options: [.new]) { [weak self] _, _ in self?.checkActive("max frame duration changed") },
        ]
        try checkCancellation()

        // L2/L4/L6 + round 5: the FIRST actual buffer is validated in the delegate (VideoSink.validator) before it is
        // forwarded, however long HDMI negotiation takes. Nothing blocks here. A bounded grace period only decides
        // when the "no frames" hint is raised.
        let grace = Self.startupGrace
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self, self.isRunning, !self.videoSink.sawFirstBuffer else { return }
            self.fault("NO FRAMES \(Int(grace)) s after start although the session is running with \(self.choice.text). Most likely HDCP: the PS5 refuses to send "
                + "a protected signal to a capture card. Turn it off: PS5 Settings > System > HDMI > Enable HDCP = OFF (also check "
                + "the HDMI cable and that the console is outputting video). Other causes: HDR/VRR/1440p output not matching the chosen format.")
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.isRunning else { return }
            if let m = self.mismatch() { self.fault("FORMAT MISMATCH 1 s after the first-frame check: \(m)") }
            else { Self.log("active mode still matches the selection; \(self.videoSink.snapshot)") }
        }
    }

    /// Require the chosen mode at startup and a supported bi-planar 8/10-bit format (SDR or HDR) on each renegotiation.
    private static func deliveredProblem(_ f: DeliveredFormat, first: Bool, choice: Choice) -> String? {
        if !HDR.biPlanar.contains(f.subtype) {
            return "delivered pixel format is '\(fourCC(f.subtype))'; the player handles 420v/420f/x420/xf20/x422/xf22 from the card"
        }
        if first {
            // Native bi-planar choices arrive untouched; everything else was asked for as 420v. A different FourCC still
            // plays (Video/Motion take all six), but it means the card is not in the chosen mode: say so for the K0 log.
            let expected = HDR.biPlanar.contains(choice.subtype) ? choice.subtype : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if f.subtype != expected {
                log("WARNING: first buffer is '\(fourCC(f.subtype))' but '\(fourCC(expected))' was chosen/requested; continuing")
            }
        }
        if f.width != choice.width || f.height != choice.height {
            if first { return "the chosen format is \(choice.width)x\(choice.height)" }
            let supportedModes: [Config.CaptureFormat] = [.p2160_60, .p1440_60, .p1080_60]
            guard supportedModes.compactMap(\.spec).contains(where: { $0.w == f.width && $0.h == f.height }) else {
                return "delivered size is unsupported; expected 2160p, 1440p, or 1080p"
            }
        }
        // HDR (PQ/HLG tag) is fine: Video and Motion tone map it to SDR (see HDR in Types.swift).
        return nil
    }

    func stop() {
        requestStop()
        // A delegate may request stop while teardown is waiting for that delegate queue to drain.
        guard Thread.isMainThread else { return }
        if teardownDone.wait(timeout: .now() + 1.5) == .timedOut { Self.log("WARNING: capture teardown still running after 1.5 s (startRunning blocked?); continuing shutdown") }
        Self.log("stopped. \(stats)")
    }

    @discardableResult
    private func requestStop() -> Bool {
        lock.withLock {
            guard state != .stopped else { return false }
            state = .stopped
            teardownDone.enter()
            sessionQueue.async { [self] in
                defer { teardownDone.leave() }
                teardown()
            }
            return true
        }
    }

    /// Bounded wait for HDMI negotiation before the "no frames" hint (seconds).
    static let startupGrace = 5.0
    /// Frames forwarded to the pipeline so far (0 after a --seconds run = nothing usable was delivered).
    var deliveredFrames: Int { videoSink.forwarded }
    /// Optional extra: called once when a delivered format is unusable (wrong FourCC/size/HDR).
    var onFatal: ((String) -> Void)?
    private func fatal(_ msg: String) {
        guard requestStop() else { return }
        lock.lock(); faults.append(msg); lock.unlock()
        Self.log("!!!!! FATAL: \(msg)")
        onFatal?(msg)
    }

    private func teardown() {
        observations.forEach { $0.invalidate() }; observations = []
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        for o in session.outputs {
            (o as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
            (o as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
        }
        if session.isRunning { session.stopRunning() }
        videoQueue.sync {}; audioQueue.sync {}
    }

    private var isRunning: Bool { lock.withLock { state == .running } }

    private func checkCancellation() throws {
        if lock.withLock({ state == .stopped }) { throw CancellationError() }
    }

    var stats: String {
        let f = lock.withLock { faults }
        return "live: \(videoSink.snapshot); \(audioSink.snapshot); faults: \(f.isEmpty ? "none" : f.joined(separator: " | "))"
    }

    // MARK: checks

    private func mismatch() -> String? {
        let d = videoDevice
        guard d.activeFormat != choice.format || d.activeVideoMinFrameDuration != choice.duration
            || d.activeVideoMaxFrameDuration != choice.duration else { return nil }
        return "requested \(choice.text) (duration \(choice.duration.value)/\(choice.duration.timescale)); actual \(activeText())"
    }

    private func activeText() -> String {
        let d = videoDevice, dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        let min = d.activeVideoMinFrameDuration, max = d.activeVideoMaxFrameDuration
        return "\(dims.width)x\(dims.height) '\(fourCC(d.activeFormat.formatDescription.mediaSubType.rawValue))' "
            + "durations \(min.value)/\(min.timescale)..\(max.value)/\(max.timescale) s"
    }

    private func checkActive(_ what: String) {
        guard isRunning, let m = mismatch() else { return }
        fault("FORMAT CHANGE (\(what)): \(m)")
    }

    private func fault(_ msg: String) {
        lock.lock(); faults.append(msg); lock.unlock()
        Self.log("!!!!! \(msg)")
        onFault?(msg)
    }

    private static func log(_ s: String) { fputs("[live] \(s)\n", stderr) }

    static let pcmSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000.0, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    /// Permission preflight with an actionable message. Stop can abandon the wait for a permission prompt.
    private func preflight(_ media: AVMediaType) throws {
        try checkCancellation()
        let what = media == .video ? "Camera" : "Microphone"
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized: return
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: media) { _ in sem.signal() }
            while sem.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
                try checkCancellation()
            }
            try checkCancellation()
            guard AVCaptureDevice.authorizationStatus(for: media) == .authorized else { fallthrough }
        default:
            throw PlayerError.device("\(what) permission denied or restricted. Allow PS5Player (or the terminal you launched it from) in "
                + "System Settings > Privacy & Security > \(what), then restart. The capture card needs Camera, its audio needs Microphone.")
        }
    }
}

// MARK: - helpers

private func fourCC(_ v: OSType) -> String {
    let b = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }
    return b.allSatisfy { (32...126).contains($0) } ? String(decoding: b, as: UTF8.self) : String(format: "0x%08x", v)
}

private let hostClock = CMClockGetHostTimeClock()

/// PTS (session sync clock) -> host seconds; NaN when unavailable.
private func hostPTS(_ pts: CMTime, session: AVCaptureSession?, clock: inout CMClock?) -> Double {
    guard pts.isNumeric else { return .nan }
    if clock == nil { clock = session?.synchronizationClock }
    guard let clock else { return .nan }
    let h = CMSyncConvertTime(pts, from: clock, to: hostClock)
    return h.isNumeric ? h.seconds : .nan
}

// MARK: - sinks (delegate callbacks; arrival is stamped first thing)

private struct DeliveredFormat: Equatable {
    var width: Int, height: Int, subtype: OSType
    var transfer: String?

    var shape: String { "\(width)x\(height) '\(fourCC(subtype))'" }
    var description: String { "\(shape) transfer=\(transfer ?? "untagged")" }
}

private final class VideoSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private weak var session: AVCaptureSession?
    private var onFrame: ((Frame) -> Void)?
    private var fault: ((String) -> Void)?
    private var clock: CMClock?                       // delegate queue only
    private var lastFormat: DeliveredFormat?         // delegate queue only
    private var rejectedFormat = false                // delegate queue only, terminal after a fatal format
    private var nextID: UInt64 = 0                    // delegate queue only
    private var warnedNaN = false                     // delegate queue only
    private let lock = NSLock()
    private var delivered = 0, dropped = 0, noImage = 0, rejected = 0, nanPTS = 0
    private var dropReasons: [String: Int] = [:]
    private var shape = ""
    private var nForwarded = 0
    /// Runs on the first buffer and any format change, before the buffer can be forwarded.
    fileprivate var validator: ((DeliveredFormat, Bool) -> String?)?
    /// Called once, on the delegate queue, with the problem text.
    fileprivate var onBad: ((String) -> Void)?

    func configure(session: AVCaptureSession, onFrame: @escaping (Frame) -> Void, fault: @escaping (String) -> Void) {
        self.session = session; self.onFrame = onFrame; self.fault = fault
    }

    var sawFirstBuffer: Bool { lock.withLock { !shape.isEmpty } }
    var forwarded: Int { lock.lock(); defer { lock.unlock() }; return nForwarded }

    var snapshot: String {
        lock.lock(); defer { lock.unlock() }
        let r = dropReasons.isEmpty ? "" : " (" + dropReasons.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", ") + ")"
        return "video \(delivered) frames \(shape), \(dropped) dropped\(r), \(noImage) without image, \(rejected) rejected (invalid delivery), \(nanPTS) NaN pts"
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = hostNow()
        guard let image = sb.imageBuffer else { lock.lock(); noImage += 1; lock.unlock(); return }
        var pts = hostPTS(sb.presentationTimeStamp, session: session, clock: &clock)
        let nan = !pts.isFinite
        if nan {                                      // L5: no usable PTS: fall back to arrival, say so once
            pts = arrival
            if !warnedNaN { warnedNaN = true; fputs("[live] WARNING: video PTS not convertible to host time (NaN); using arrival as PTS (logged once)\n", stderr) }
        }
        let transfer = CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil) as? String
            ?? (sb.formatDescription.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) } as? String)
        let format = DeliveredFormat(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image),
                                     subtype: CVPixelBufferGetPixelFormatType(image), transfer: transfer)
        let previous = lastFormat
        let changed = previous != format
        var bad: String?
        if changed && !rejectedFormat {
            bad = validator?(format, previous == nil)
            rejectedFormat = bad != nil
        }
        lastFormat = format
        lock.lock()
        if nan { nanPTS += 1 }
        if changed { shape = format.shape }
        if rejectedFormat { rejected += 1 } else { delivered += 1; nForwarded += 1 }
        lock.unlock()
        if let bad { onBad?("\(bad) (\(previous == nil ? "first buffer" : "changed buffer"): \(format.description))") }
        guard !rejectedFormat else { return }
        if changed, let previous { fault?("DELIVERED BUFFER CHANGED \(previous.description) -> \(format.description)") }
        let id = nextID; nextID += 1
        onFrame?(Frame(id: id, pts: pts, arrival: arrival, image: image, format: sb.formatDescription))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = (CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String) ?? "unknown"
        lock.lock(); dropped += 1; dropReasons[reason, default: 0] += 1; lock.unlock()
    }
}

private final class AudioSink: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private weak var session: AVCaptureSession?
    private var onChunk: ((AudioChunk) -> Void)?
    private var clock: CMClock?                       // delegate queue only
    private var warnedNaN = false                     // delegate queue only
    private let lock = NSLock()
    private var chunks = 0, frames = 0

    func configure(session: AVCaptureSession, onChunk: @escaping (AudioChunk) -> Void) {
        self.session = session; self.onChunk = onChunk
    }

    var snapshot: String { lock.lock(); defer { lock.unlock() }; return "audio \(chunks) chunks / \(frames) frames" }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = hostNow()
        var pts = hostPTS(sb.presentationTimeStamp, session: session, clock: &clock)
        if !pts.isFinite { pts = arrival; if !warnedNaN { warnedNaN = true; fputs("[live] WARNING: audio PTS not convertible to host time (NaN); using arrival (logged once)\n", stderr) } }
        lock.lock(); chunks += 1; frames += sb.numSamples; lock.unlock()
        onChunk?(AudioChunk(pts: pts, arrival: arrival, sample: sb))
    }
}
