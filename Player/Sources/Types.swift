// Frozen shared contracts. Owner: Sonnet (lead). Do not change signatures without telling the lead.
// All Double timestamps are monotonic HOST seconds (mach_absolute_time scaled), see hostNow().
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Metal

// MARK: - Host clock

private let machTimebase: mach_timebase_info_data_t = {
    var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t
}()

/// Host seconds (same timebase as CMClockGetHostTimeClock and AVCaptureSession.synchronizationClock).
func hostNow() -> Double { hostSeconds(ticks: mach_absolute_time()) }

func hostSeconds(ticks: UInt64) -> Double {
    Double(ticks) * Double(machTimebase.numer) / Double(machTimebase.denom) * 1e-9
}

func hostTicks(seconds: Double) -> UInt64 {
    UInt64(max(0, seconds) * 1e9 * Double(machTimebase.denom) / Double(machTimebase.numer))
}

/// CMTime on the host clock (e.g. capture PTS from the session sync clock) to host seconds. NaN if invalid.
func hostSeconds(_ t: CMTime) -> Double { t.isNumeric ? CMTimeGetSeconds(t) : .nan }

// MARK: - Errors

enum PlayerError: Error, CustomStringConvertible, LocalizedError {
    case usage(String)            // bad CLI option
    case device(String)           // capture / audio / display device problem
    case format(String)           // unsupported or unavailable media format
    case gpu(String)              // Metal / shader problem
    case io(String)               // file / disk
    case notImplemented(String)   // stub not yet replaced by its owner
    var description: String {
        switch self {
        case .usage(let s): return "usage: \(s)"
        case .device(let s): return "device: \(s)"
        case .format(let s): return "format: \(s)"
        case .gpu(let s): return "gpu: \(s)"
        case .io(let s): return "io: \(s)"
        case .notImplemented(let s): return "not implemented: \(s)"
        }
    }
    var errorDescription: String? { description }
}

// MARK: - Media types

struct Frame: @unchecked Sendable {
    var id: UInt64
    var pts: Double          // host seconds (source PTS converted)
    var arrival: Double      // host seconds, stamped in the capture/emit callback
    var image: CVPixelBuffer // NV12 or BGRA, IOSurface-backed
    var format: CMFormatDescription?
}

struct AudioChunk: @unchecked Sendable {
    var pts: Double
    var arrival: Double
    var sample: CMSampleBuffer
}

/// Thread-safe refcount. Creator holds 1. Anyone who keeps/queues/encodes with the resource calls retain()
/// first and release() when done (e.g. in the GPU completion handler). onFree runs once, at zero, outside the lock.
final class Lease: @unchecked Sendable {
    private let lock = NSLock()
    private var n: Int
    private let onFree: () -> Void
    init(count: Int = 1, onFree: @escaping () -> Void = {}) { n = count; self.onFree = onFree }
    func retain() { lock.lock(); precondition(n > 0, "retain on freed Lease"); n += 1; lock.unlock() }
    func release() {
        lock.lock(); precondition(n > 0, "over-release of Lease"); n -= 1; let z = n == 0; lock.unlock()
        if z { onFree() }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

struct Picture: @unchecked Sendable {
    enum Kind: String, Sendable { case real, predicted }
    var kind: Kind
    var epoch: UInt64
    var id: UInt64            // source frame id (B for predicted)
    var fraction: Double      // 0 for real, k/f for predicted
    var alpha: Double         // warp alpha actually used (0 = repeat B)
    var texture: MTLTexture   // BGRA8Unorm, source size
    var lease: Lease
    var arrival: Double       // B's arrival (host s)
    var due: Double = 0       // target present time (host s); real: == arrival
    var ready: Double = 0     // when GPU work completed (host s)
}

protocol Source: AnyObject {
    func start(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws
    func stop()
    var description: String { get }
}

enum Action {
    case toggleGen, setFactor(Int), strength(Double), toggleHUD, toggleSync, realOnly, audioTrim(Double), quit
    case snapshot   // P: save the next 6 on-screen pictures as PNG (diagnostics)
    case toggleInterp   // I: interpolation (true in-between of two real frames, +1 frame latency) vs prediction
    case cycleEDR       // B: --hdr-display brightness mapping (Presenter.edrPresets), to match the console's direct HDR picture by eye
    // strength: delta on warp strength. audioTrim: delta in ms, positive = play audio later.
}

struct Verdict: Sendable {
    var distinct: Bool       // this arrival is a new game frame
    var locked: Bool         // cadence lock held
    var cut: Bool            // scene cut / cadence break: hold B
    var period: Double       // measured game frame period (s)
}

// MARK: - Trace row

struct Event {
    var srcID: UInt64 = 0
    var pts = 0.0, arrival = 0.0
    var distinct = false, locked = false, cut = false
    var period = 0.0
    var epoch: UInt64 = 0
    var kind: Picture.Kind = .real
    var fraction = 0.0, alpha = 0.0
    var due = 0.0, ready = 0.0, commit = 0.0
    var presented: Double? = nil     // nil when the OS gave no presentedTime
    var drawableWait = 0.0           // seconds
    var missReason = ""              // "" = none
    var motionMs = 0.0
    var audioTrimMs = 0.0
    var audioUnderruns = 0

    static var csvHeader: String {
        "src_id,pts,arrival,distinct,locked,cut,period,epoch,kind,fraction,alpha,due,ready,commit,presented,drawable_wait,miss_reason,motion_ms,audio_trim_ms,audio_underruns"
    }
    var csvLine: String {
        func d(_ v: Double) -> String { v.isFinite ? String(format: "%.6f", v) : "" }
        func b(_ v: Bool) -> String { v ? "1" : "0" }
        let reason = missReason.contains(",") ? "\"\(missReason)\"" : missReason
        return "\(srcID),\(d(pts)),\(d(arrival)),\(b(distinct)),\(b(locked)),\(b(cut)),\(d(period)),\(epoch),\(kind.rawValue),"
            + "\(d(fraction)),\(d(alpha)),\(d(due)),\(d(ready)),\(d(commit)),\(presented.map(d) ?? ""),\(d(drawableWait)),"
            + "\(reason),\(d(motionMs)),\(d(audioTrimMs)),\(audioUnderruns)"
    }
}

// MARK: - GPU

final class GPU: @unchecked Sendable {
    static let shared = GPU()
    let device: MTLDevice
    let textureCache: CVMetalTextureCache
    private let lock = NSLock()
    private var libs: [String: MTLLibrary] = [:]

    private init() {
        guard let d = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
        device = d
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, d, nil, &c) == kCVReturnSuccess, let cache = c
        else { fatalError("CVMetalTextureCacheCreate failed") }
        textureCache = cache
    }

    func makeQueue(_ label: String) -> MTLCommandQueue {
        let q = device.makeCommandQueue()!
        q.label = label
        return q
    }

    /// Runtime-compiled shader source, cached (full source is the key).
    func library(source: String) throws -> MTLLibrary {
        lock.lock(); defer { lock.unlock() }
        if let l = libs[source] { return l }
        do {
            let l = try device.makeLibrary(source: source, options: nil)
            libs[source] = l
            return l
        } catch { throw PlayerError.gpu("shader compile failed: \(error)") }
    }

    /// Wrap one plane of an IOSurface-backed buffer. Keep the returned CVMetalTexture alive until the GPU is done.
    func texture(from pb: CVPixelBuffer, plane: Int = 0, format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var cvt: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pb, nil, format, w, h, plane, &cvt)
                == kCVReturnSuccess, let c = cvt, let t = CVMetalTextureGetTexture(c) else { return nil }
        return (t, c)
    }
}

/// Fixed-size pool of preallocated BGRA8Unorm textures. checkout() never allocates; nil when exhausted.
final class TexturePool: @unchecked Sendable {
    let width: Int, height: Int, count: Int
    private let lock = NSLock()
    private var textures: [MTLTexture] = []
    private var free: [Int] = []
    private(set) var misses = 0   // exhausted checkouts, for diagnostics

    init(count: Int, width: Int, height: Int, label: String, storage: MTLStorageMode = .private) throws {
        self.count = count; self.width = width; self.height = height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = storage
        for i in 0..<count {
            guard let t = GPU.shared.device.makeTexture(descriptor: d) else {
                throw PlayerError.gpu("TexturePool \(label): cannot allocate \(width)x\(height) texture \(i + 1)/\(count)")
            }
            t.label = "\(label)[\(i)]"
            textures.append(t)
        }
        free = Array((0..<count).reversed())
    }

    var available: Int { lock.lock(); defer { lock.unlock() }; return free.count }

    func checkout() -> (texture: MTLTexture, lease: Lease)? {
        lock.lock()
        guard let i = free.popLast() else { misses += 1; lock.unlock(); return nil }
        lock.unlock()
        return (textures[i], Lease { [weak self] in
            guard let s = self else { return }
            s.lock.lock(); s.free.append(i); s.lock.unlock()
        })
    }
}

// MARK: - Config (every CLI option)

struct Config: Sendable {
    enum SourceKind: String { case live, file }
    enum Pace: String { case fps60 = "60", fps30 = "30", native }
    enum CaptureFormat: String {
        case best, p2160_60 = "2160p60", p2160_30 = "2160p30", p1440_60 = "1440p60", p1080_60 = "1080p60"
        /// (width, height, fps) or nil for best.
        var spec: (w: Int, h: Int, fps: Double)? {
            switch self {
            case .best: return nil
            case .p2160_60: return (3840, 2160, 60)
            case .p2160_30: return (3840, 2160, 30)
            case .p1440_60: return (2560, 1440, 60)
            case .p1080_60: return (1920, 1080, 60)
            }
        }
    }
    enum Colorspace: String { case none, srgb, rec709 = "709" }
    enum MotionKind: String { case block, vtof }
    enum HDRMode: String { case auto, pq, hlg, off }

    var source = SourceKind.live
    var clip: String? = nil
    var pace = Pace.fps60
    var loop = false
    var seconds = 0.0                     // 0 = forever
    var device: String? = nil             // nil: match "Game Capture" or "Elgato"
    var format = CaptureFormat.best
    var allowCompressed = false
    var audio = true
    var audioOut: String? = nil           // nil: system default output
    var audioBuffer = 128
    var audioTrimMs = 0.0                 // positive = audio later
    var blackhole = false
    var screen = "builtin"                // "builtin" or a display name substring
    var hz = 240.0
    var sync = true
    var drawables = 2
    var colorspace = Colorspace.none
    var headless = false
    var gen = 2                           // 1 = real only, 2, 4
    var motion = MotionKind.block
    var motionSize = (w: 640, h: 360)
    var searchPx = 96                     // search radius in FULL-RES pixels
    var strength = 1.0
    var verify = true
    var deadlineMs = 0.0              // 0 = auto by --motion (block 15 ms, vtof 22 ms: measured ready p99 14 / 22 ms)
    var syphon = true
    var syphonGenerated = false
    var syphonName = "PS5 Capture"
    var hud = false
    var out = Config.defaultOut
    var test: String? = nil
    var gpuLoad = false
    var truth: String? = nil
    var hdr = HDRMode.auto              // auto: follow the frame's transfer tag; pq/hlg: force (untagged card); off: never tone map
    var hdrPeak = 1000.0                  // nits the game is mastered to (PS5 HDR calibration)
    var hdrWhite = 100.0                  // nits that become SDR white. 100: GTA 6 on the owner's PS5 Pro peaks near 100 nits in
                                          // normal gameplay (measured 2026-11-29 from the card); 203 (BT.2408) made it grey
    var bits = 8                          // capture bit depth to prefer when both are offered
    var hdrDisplay = false                // show HDR (PQ) on the screen; OBS/Syphon still gets tone-mapped SDR
    var interp = false                    // interpolate between real frames (TV-style, ~+30 ms) instead of predicting ahead
    var pacing = false                    // EXPERIMENTAL: real frames on the capture clock (pts + adaptive delay). Off: with
                                          // audio in its own process the card's wobble is ~1.5 ms; first version failed on-time
    var testJitterMs = 0.0                // file source only: random extra delivery delay 0...N ms (simulates the card)
    var edgeCheck = true                  // per-pixel check that warped detail matches the previous frame (hair, thin edges)
    var record: String? = nil             // record the raw capture (what the card sends) to this .mov for offline replay
    var audioOnly = false                 // play only the card's sound (own process: survives video app restarts)
    var help = false

    /// Player/out next to the built app (Player/build/PS5Player.app/Contents/MacOS/PS5Player), else ./Player/out.
    static var defaultOut: String {
        let app = Bundle.main.bundleURL
        if app.pathExtension == "app" { return app.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out").path }
        return "Player/out"
    }

    static let usage = """
    PS5Player: PS5 -> Elgato -> Mac player with frame prediction

    usage: PS5Player [options]
      --source live|file        input (default live)
      --clip PATH               video file for --source file
      --pace 60|30|native       file emit rate (default 60)
      --loop                    loop the file
      --seconds N               stop after N s (default 0 = forever)
      --device NAME             capture device substring (default "Game Capture" or "Elgato")
      --format best|2160p60|2160p30|1440p60|1080p60   (default best)
      --allow-compressed        accept compressed capture formats
      --audio on|off            (default on)
      --audio-out NAME          output device (default system output)
      --audio-buffer FRAMES     output buffer frames (default 128)
      --audio-trim-ms MS        initial audio trim, positive = later (default 0)
      --blackhole on|off        tee audio to BlackHole (default off)
      --screen builtin|NAME     display (default builtin)
      --hz N                    wanted refresh (default 240)
      --sync on|off             display sync (default on)
      --drawables 2|3           layer drawable count (default 2)
      --colorspace none|srgb|709   layer colorspace (default none)
      --headless                timed sink, no window
      --gen 1|2|4               generated frames factor, 1 = real only (default 2)
      --motion block|vtof       motion engine (default block)
      --motion-size WxH         motion resolution (default 640x360)
      --search-px N             search radius in full-res pixels (default 96)
      --strength X              warp strength (default 1.0)
      --verify on|off           full-step forecast check (default on)
      --deadline-ms N           interpolate: in-between shown N ms after arrival (default auto: block 15, vtof 22;
                                capped at the game frame period - 5 ms, e.g. 28.3 at 30 fps)
      --syphon on|off           publish Syphon server (default on)
      --syphon-generated on|off publish generated frames too (default off)
      --syphon-name NAME        (default "PS5 Capture")
      --hud on|off              stats overlay (default off)
      --out DIR                 output directory (default Player/out)
      --test NAME               run a test (noop, unit, quality, replay, soak, colourcheck)
      --gpu-load on|off         synthetic GPU load for tests (default off)
      --truth PATH              true-60 clip for quality tests
      --hdr auto|pq|hlg|off     HDR input tone mapped to SDR: auto follows the frame tags (default auto);
                                pq/hlg = the card's tags are wrong: treat input as HDR10/HLG BT.2020 whatever the tags say
      --hdr-peak NITS           HDR game peak brightness (default 1000)
      --hdr-white NITS          HDR brightness shown as SDR white; lower = brighter picture (default 100)
      --bits 8|10               capture bit depth to prefer when the card offers both (default 8)
      --audio-only              play only the card's game sound to --audio-out (run it as its own process so restarts of
                                the video player never cut the sound; then start the video player with --audio off)
      --interp on|off           in-between frames built from two real frames (no guessing: cleaner hair, water,
                                reflections) at about 30 ms more delay; key I toggles (default off)
      --pacing on|off           show real frames on the card's own clock plus a small adaptive delay (evens out the
                                card's delivery wobble; costs a few ms) (default off, experimental)
      --test-jitter-ms N        file source: random 0...N ms extra delivery delay per frame, like the card (tests)
      --edge-check on|off       per-pixel check that moved detail matches the previous frame; keeps the real pixel
                                where it does not (hair, thin edges, smears) (default on)
      --record PATH.mov         record the raw capture feed (HEVC, high bitrate) for offline replay/tuning
      --hdr-display on|off      show real HDR on the screen (needs the display's HDR switch on in macOS);
                                OBS still gets tone-mapped SDR (default off)
      -h, --help
    keys: G toggle gen, 1/2/4 factor, [ ] strength, H hud, S sync, R real only, A/Z audio trim, Esc quit
    """

    static func parse(_ args: [String]) throws -> Config {
        var c = Config()
        var i = 0
        func fail(_ m: String) -> PlayerError { .usage(m) }
        while i < args.count {
            var key = args[i]; i += 1
            var inline: String? = nil
            if key.hasPrefix("--"), let eq = key.firstIndex(of: "=") {
                inline = String(key[key.index(after: eq)...]); key = String(key[..<eq])
            }
            // flags without a value
            switch key {
            case "-h", "--help": c.help = true; continue
            case "--loop": c.loop = true; continue
            case "--allow-compressed": c.allowCompressed = true; continue
            case "--headless": c.headless = true; continue
            case "--audio-only": c.audioOnly = true; c.headless = true; continue
            default: break
            }
            guard key.hasPrefix("--") else { throw fail("unexpected argument '\(key)'") }
            let v: String
            if let x = inline { v = x }
            else if i < args.count { v = args[i]; i += 1 }
            else { throw fail("option \(key) needs a value") }
            func onoff() throws -> Bool {
                switch v.lowercased() {
                case "on", "true", "1", "yes": return true
                case "off", "false", "0", "no": return false
                default: throw fail("\(key) expects on|off, got '\(v)'")
                }
            }
            func int(_ r: ClosedRange<Int>) throws -> Int {
                guard let n = Int(v), r.contains(n) else { throw fail("\(key) expects an integer in \(r.lowerBound)...\(r.upperBound), got '\(v)'") }
                return n
            }
            func num(_ r: ClosedRange<Double>) throws -> Double {
                guard let n = Double(v), n.isFinite, r.contains(n) else { throw fail("\(key) expects a number in \(r.lowerBound)...\(r.upperBound), got '\(v)'") }
                return n
            }
            func pick<E: RawRepresentable>(_ t: E.Type, _ names: String) throws -> E where E.RawValue == String {
                guard let e = E(rawValue: v.lowercased()) else { throw fail("\(key) expects \(names), got '\(v)'") }
                return e
            }
            switch key {
            case "--source": c.source = try pick(SourceKind.self, "live|file")
            case "--clip": c.clip = v
            case "--pace": c.pace = try pick(Pace.self, "60|30|native")
            case "--seconds": c.seconds = try num(0...86400)
            case "--device": c.device = v
            case "--format": c.format = try pick(CaptureFormat.self, "best|2160p60|2160p30|1440p60|1080p60")
            case "--audio": c.audio = try onoff()
            case "--audio-out": c.audioOut = v
            case "--audio-buffer": c.audioBuffer = try int(16...8192)
            case "--audio-trim-ms": c.audioTrimMs = try num(-1000...1000)
            case "--blackhole": c.blackhole = try onoff()
            case "--screen": c.screen = v
            case "--hz": c.hz = try num(24...480)
            case "--sync": c.sync = try onoff()
            case "--drawables": c.drawables = try int(2...3)
            case "--colorspace": c.colorspace = try pick(Colorspace.self, "none|srgb|709")
            case "--gen":
                c.gen = try int(1...4)
                guard [1, 2, 4].contains(c.gen) else { throw fail("--gen expects 1|2|4, got '\(v)'") }
            case "--motion": c.motion = try pick(MotionKind.self, "block|vtof")
            case "--motion-size":
                let p = v.lowercased().split(separator: "x").compactMap { Int($0) }
                guard p.count == 2, p[0] >= 64, p[1] >= 64, p[0] <= 4096, p[1] <= 4096 else { throw fail("--motion-size expects WxH like 640x360, got '\(v)'") }
                c.motionSize = (p[0], p[1])
            case "--search-px": c.searchPx = try int(8...512)
            case "--strength": c.strength = try num(0...2)
            case "--verify": c.verify = try onoff()
            case "--deadline-ms": c.deadlineMs = try num(1...100)
            case "--syphon": c.syphon = try onoff()
            case "--syphon-generated": c.syphonGenerated = try onoff()
            case "--syphon-name": c.syphonName = v
            case "--hud": c.hud = try onoff()
            case "--out": c.out = v
            case "--test": c.test = v
            case "--gpu-load": c.gpuLoad = try onoff()
            case "--truth": c.truth = v
            case "--hdr": c.hdr = try pick(HDRMode.self, "auto|pq|hlg|off")
            case "--hdr-peak": c.hdrPeak = try num(100...10000)
            case "--hdr-white": c.hdrWhite = try num(50...1000)
            case "--hdr-display": c.hdrDisplay = try onoff()
            case "--record": c.record = v
            case "--edge-check": c.edgeCheck = try onoff()
            case "--pacing": c.pacing = try onoff()
            case "--interp": c.interp = try onoff()
            case "--test-jitter-ms": c.testJitterMs = try num(0...15)
            case "--bits":
                c.bits = try int(8...10)
                guard [8, 10].contains(c.bits) else { throw fail("--bits expects 8|10, got '\(v)'") }
            default: throw fail("unknown option '\(key)'")
            }
        }
        if c.test == nil && !c.help && c.source == .file && c.clip == nil { throw fail("--source file needs --clip PATH") }
        if c.hdrWhite >= c.hdrPeak { throw fail("--hdr-white must be below --hdr-peak") }
        return c
    }
}

// MARK: - HDR input (tone mapped to SDR; real and predicted pictures share one curve)

/// Settings read by Video and Motion on their own queues. Written once in Main before capture starts.
enum HDR {
    nonisolated(unsafe) static var mode = Config.HDRMode.auto
    nonisolated(unsafe) static var peak: Float = 1000
    nonisolated(unsafe) static var white: Float = 203
    nonisolated(unsafe) static var display = false   // --hdr-display (window only): pictures hold PQ BT.2020, not SDR

    static func configure(_ c: Config) {
        mode = c.hdr; peak = Float(c.hdrPeak); white = Float(c.hdrWhite); display = c.hdrDisplay && !c.headless
    }

    /// Low bits: 0 = SDR (no change), 1 = PQ (SMPTE ST 2084), 2 = HLG. Plus primaries709 when HDR frames are tagged
    /// BT.709 primaries (then no BT.2020 -> 709 step); untagged HDR is BT.2020. Buffer attachment first, then the format description.
    static let primaries709: UInt32 = 16
    /// Set on every frame (SDR too) under --hdr-display: toSDR then converts to PQ BT.2020 for an HDR screen instead.
    /// Code that asks "is the input HDR?" tests the low bits (t & 3), never t != 0.
    static let displayPQ: UInt32 = 32
    static func transfer(_ pb: CVPixelBuffer, _ desc: CMFormatDescription?) -> UInt32 {
        let t = inputTransfer(pb, desc)
        return display ? t | displayPQ : t
    }
    private static func inputTransfer(_ pb: CVPixelBuffer, _ desc: CMFormatDescription?) -> UInt32 {
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(pb, key, nil) as? String ?? desc?.extensions[key] as? String }
        var t: UInt32
        switch mode {
        case .off: return 0
        case .pq: t = 1
        case .hlg: t = 2
        case .auto:
            let f = tag(kCVImageBufferTransferFunctionKey)
            t = f == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ? 1 : f == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ? 2 : 0
        }
        // Tagged-PQ/HLG frames may say BT.709 primaries; forced --hdr ignores tags (macOS adds default 709 tags to untagged video).
        if t != 0 && mode == .auto && tag(kCVImageBufferColorPrimariesKey) == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) { t |= primaries709 }
        return t
    }

    static func name(_ t: UInt32) -> String { t & 3 == 1 ? "PQ" : t & 3 == 2 ? "HLG" : "SDR" }

    /// Decode files as 10-bit x420 when HDR is tagged or forced (--hdr pq|hlg) or the track is over 8 bits; else 8-bit 420v.
    static func decodeTenBit(_ desc: CMFormatDescription?) -> Bool {
        if mode == .pq || mode == .hlg { return true }
        if mode == .off { return (desc?.extensions[kCMFormatDescriptionExtension_BitsPerComponent] as? Int ?? 8) > 8 }
        let f = desc?.extensions[kCVImageBufferTransferFunctionKey] as? String
        return f == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) || f == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            || (desc?.extensions[kCMFormatDescriptionExtension_BitsPerComponent] as? Int ?? 8) > 8
    }

    /// BT.2100 HLG system gamma for a display of this peak (Table 5; extended formula outside 400...2000 nits).
    static func hlgGamma(_ peak: Float) -> Float {
        (400...2000).contains(peak) ? 1.2 + 0.42 * log10f(peak / 1000) : 1.2 * powf(1.111, log2f(peak / 1000))
    }

    /// The pixel formats Video and Motion convert: 8-bit and 10-bit bi-planar 4:2:0 / 4:2:2.
    static let biPlanar: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
    ]
    static func isTenBit(_ f: OSType) -> Bool {
        [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
         kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange].contains(f)
    }

    /// CPU copy of toSDR (MSL below) for tests. e = non-linear R'G'B' in BT.2020.
    static func toSDR(_ e: SIMD3<Float>, transfer full: UInt32, peak: Float, white: Float) -> SIMD3<Float> {
        let transfer = full & 3
        if full & displayPQ != 0 { return toPQ(e, transfer: full, peak: peak, white: white) }
        if transfer == 0 { return e }
        let c = simd_clamp(e, SIMD3(repeating: 0), SIMD3(repeating: 1))
        var nits: SIMD3<Float>
        if transfer == 1 {
            let m1: Float = 0.1593017578125, m2: Float = 78.84375, c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
            func eotf(_ v: Float) -> Float { let p = powf(v, 1 / m2); return 10000 * powf(max(p - c1, 0) / (c2 - c3 * p), 1 / m1) }
            nits = SIMD3(eotf(c.x), eotf(c.y), eotf(c.z))
        } else {
            let a: Float = 0.17883277, b: Float = 0.28466892, cc: Float = 0.55991073
            func inv(_ v: Float) -> Float { v <= 0.5 ? v * v / 3 : (expf((v - cc) / a) + b) / 12 }
            let lin = SIMD3(inv(c.x), inv(c.y), inv(c.z))
            let w: SIMD3<Float> = full & primaries709 != 0 ? SIMD3(0.2126, 0.7152, 0.0722) : SIMD3(0.2627, 0.6780, 0.0593)
            let ys = max(simd_dot(lin, w), 1e-6)
            nits = peak * lin * powf(ys, hlgGamma(peak) - 1)
        }
        var x = nits / white
        if full & primaries709 == 0 {
            x = SIMD3(simd_dot(x, SIMD3(1.6605, -0.5876, -0.0728)), simd_dot(x, SIMD3(-0.1246, 1.1329, -0.0083)),
                      simd_dot(x, SIMD3(-0.0182, -0.1006, 1.1187)))
        }
        let y = max(simd_dot(x, SIMD3(0.2126, 0.7152, 0.0722)), 0)
        let lo = min(x.x, min(x.y, x.z))
        if lo < 0 { x = y + (x - y) * (y / max(y - lo, 1e-6)) }
        let m = max(x.x, max(x.y, x.z)), k: Float = 0.5, top = (peak / white - k) / (1 - k)
        if m > k { let u = (m - k) / (1 - k); x *= (k + (1 - k) * u * (1 + u / (top * top)) / (1 + u)) / m }
        let o = simd_clamp(x, SIMD3(repeating: 0), SIMD3(repeating: 1))
        return SIMD3(powf(o.x, 1 / 2.4), powf(o.y, 1 / 2.4), powf(o.z, 1 / 2.4))
    }

    /// CPU copy of toPQ (MSL): any input -> PQ-encoded BT.2020 R'G'B' for an HDR screen. PQ input passes through.
    static func toPQ(_ e: SIMD3<Float>, transfer full: UInt32, peak: Float, white: Float) -> SIMD3<Float> {
        let transfer = full & 3
        let c = simd_clamp(e, SIMD3(repeating: 0), SIMD3(repeating: 1))
        if transfer == 1 && full & primaries709 == 0 { return c }
        func eotf(_ v: Float) -> Float {
            let m1: Float = 0.1593017578125, m2: Float = 78.84375, c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
            let p = powf(v, 1 / m2); return 10000 * powf(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
        }
        var nits: SIMD3<Float>
        if transfer == 1 { nits = SIMD3(eotf(c.x), eotf(c.y), eotf(c.z)) }
        else if transfer == 2 {
            let a: Float = 0.17883277, b: Float = 0.28466892, cc: Float = 0.55991073
            func inv(_ v: Float) -> Float { v <= 0.5 ? v * v / 3 : (expf((v - cc) / a) + b) / 12 }
            let lin = SIMD3(inv(c.x), inv(c.y), inv(c.z))
            let w: SIMD3<Float> = full & primaries709 != 0 ? SIMD3(0.2126, 0.7152, 0.0722) : SIMD3(0.2627, 0.6780, 0.0593)
            nits = peak * lin * powf(max(simd_dot(lin, w), 1e-6), hlgGamma(peak) - 1)
        } else { nits = white * SIMD3(powf(c.x, 2.4), powf(c.y, 2.4), powf(c.z, 2.4)) }   // SDR (BT.1886) at white nits
        if transfer == 0 || full & primaries709 != 0 {   // BT.709 -> BT.2020, linear
            nits = SIMD3(simd_dot(nits, SIMD3(0.6274, 0.3293, 0.0433)), simd_dot(nits, SIMD3(0.0691, 0.9195, 0.0114)),
                         simd_dot(nits, SIMD3(0.0164, 0.0880, 0.8956)))
        }
        func oetf(_ v: Float) -> Float {
            let m1: Float = 0.1593017578125, m2: Float = 78.84375, c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
            let y = powf(min(max(v, 0) / 10000, 1), m1); return powf((c1 + c2 * y) / (1 + c3 * y), m2)
        }
        return SIMD3(oetf(nits.x), oetf(nits.y), oetf(nits.z))
    }

    /// Shared MSL, pasted into the Video and Motion shader sources. Keep in step with toSDR above.
    static let msl = #"""
    // HDR -> SDR. e = non-linear R'G'B' (BT.2020 primaries for PQ/HLG). transfer 0 = SDR (returned unchanged),
    // 1 = PQ, 2 = HLG. Output: BT.709 primaries, BT.1886 (gamma 2.4) encoded, 0...1. white nits -> 0.75 linear
    // (code 227; shoulder starts at 0.5 = ~100 nits), peak nits -> 1.0; brighter than peak clips. The low knee keeps
    // 400-1000 nit detail (about 12 codes at the defaults instead of 3).
    // --hdr-display: any input -> PQ BT.2020 R'G'B' for an HDR screen (PQ input passes through). Same maths as HDR.toPQ.
    inline float3 pqOETF(float3 n) {
      const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
      float3 y = pow(clamp(n / 10000.0, 0.0, 1.0), m1);
      return pow((c1 + c2 * y) / (1.0 + c3 * y), m2);
    }
    inline float3 toPQ(float3 e, uint full, float peak, float white) {
      uint transfer = full & 3u;
      e = saturate(e);
      if (transfer == 1u && (full & 16u) == 0u) return e;
      float3 nits;
      if (transfer == 1u) {
        const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
        float3 p = pow(e, 1.0 / m2);
        nits = 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), 1.0 / m1);
      } else if (transfer == 2u) {
        const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
        float3 lin = select((exp((e - c) / a) + b) / 12.0, e * e / 3.0, e <= 0.5);
        float ys = max(dot(lin, (full & 16u) ? float3(0.2126, 0.7152, 0.0722) : float3(0.2627, 0.6780, 0.0593)), 1e-6);
        float g = (peak >= 400.0 && peak <= 2000.0) ? 1.2 + 0.42 * log10(peak / 1000.0) : 1.2 * pow(1.111, log2(peak / 1000.0));
        nits = peak * lin * pow(ys, g - 1.0);
      } else {
        nits = white * pow(e, 2.4);
      }
      if (transfer == 0u || (full & 16u) != 0u)
        nits = float3(dot(nits, float3(0.6274, 0.3293, 0.0433)), dot(nits, float3(0.0691, 0.9195, 0.0114)),
                      dot(nits, float3(0.0164, 0.0880, 0.8956)));
      return pqOETF(nits);
    }

    inline float3 toSDR(float3 e, uint full, float peak, float white) {
      uint transfer = full & 3u;
      if ((full & 32u) != 0u) return toPQ(e, full, peak, white);
      if (transfer == 0u) return e;
      e = saturate(e);
      float3 nits;
      if (transfer == 1u) {
        const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
        float3 p = pow(e, 1.0 / m2);
        nits = 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), 1.0 / m1);
      } else {
        const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
        float3 lin = select((exp((e - c) / a) + b) / 12.0, e * e / 3.0, e <= 0.5);
        float ys = max(dot(lin, (full & 16u) ? float3(0.2126, 0.7152, 0.0722) : float3(0.2627, 0.6780, 0.0593)), 1e-6);
        float g = (peak >= 400.0 && peak <= 2000.0) ? 1.2 + 0.42 * log10(peak / 1000.0) : 1.2 * pow(1.111, log2(peak / 1000.0));
        nits = peak * lin * pow(ys, g - 1.0);   // BT.2100 OOTF for a display of this peak (Table 5, extended outside 400-2000)
      }
      float3 x = nits / white;
      if ((full & 16u) == 0u)   // BT.2020 -> BT.709, linear (skipped when tagged BT.709 primaries: HDR.primaries709)
        x = float3(dot(x, float3(1.6605, -0.5876, -0.0728)), dot(x, float3(-0.1246, 1.1329, -0.0083)),
                   dot(x, float3(-0.0182, -0.1006, 1.1187)));
      float y = max(dot(x, float3(0.2126, 0.7152, 0.0722)), 0.0);
      float lo = min(x.r, min(x.g, x.b));
      if (lo < 0.0) x = y + (x - y) * (y / max(y - lo, 1e-6));   // out of gamut: desaturate toward luma
      // Shoulder on the max channel (keeps hue): identity up to k, then extended Reinhard reaching 1.0 exactly at peak.
      float m = max(x.r, max(x.g, x.b)), k = 0.5, top = (peak / white - k) / (1.0 - k);
      if (m > k) { float u = (m - k) / (1.0 - k); x *= (k + (1.0 - k) * u * (1.0 + u / (top * top)) / (1.0 + u)) / m; }
      return pow(saturate(x), 1.0 / 2.4);
    }
    """#
}
