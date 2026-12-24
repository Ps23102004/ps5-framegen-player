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
    var deadlineMs = 12.0
    var syphon = true
    var syphonGenerated = false
    var syphonName = "PS5 Capture"
    var hud = false
    var out = Config.defaultOut
    var test: String? = nil
    var gpuLoad = false
    var truth: String? = nil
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
      --deadline-ms N           prediction deadline after arrival (default 12)
      --syphon on|off           publish Syphon server (default on)
      --syphon-generated on|off publish generated frames too (default off)
      --syphon-name NAME        (default "PS5 Capture")
      --hud on|off              stats overlay (default off)
      --out DIR                 output directory (default Player/out)
      --test NAME               run a test (noop, unit, quality, replay, soak, colourcheck)
      --gpu-load on|off         synthetic GPU load for tests (default off)
      --truth PATH              true-60 clip for quality tests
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
            default: throw fail("unknown option '\(key)'")
            }
        }
        if c.test == nil && !c.help && c.source == .file && c.clip == nil { throw fail("--source file needs --clip PATH") }
        return c
    }
}
