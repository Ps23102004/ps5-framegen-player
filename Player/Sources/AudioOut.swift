import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation
import Synchronization

public final class AudioOut: @unchecked Sendable {
    private let config: Config
    private let ring = AudioFrameRing(capacity: 262_144)
    private let input = AudioPCMInput()
    private let timing: AudioTiming
    private let mainStats = AudioRenderStats()
    private let teeStats = AudioRenderStats()
    private let rejectedFrames = Atomic<Int>(0)

    // All AudioUnit and device work runs off the capture and render threads.
    private let routes = DispatchQueue(label: "ps5.audio.routes")
    private let routeKey = DispatchSpecificKey<UInt8>()
    private var routeTimer: DispatchSourceTimer?
    private var lastUnderrunLog = -Double.infinity
    private var main: AudioHALOutput?
    private var tee: AudioHALOutput?
    private let statusLock = NSLock()
    private var mainDescription = "off"
    private var teeDescription: (device: String, active: Bool)?

    init(_ c: Config) throws {
        config = c
        timing = AudioTiming(trim: c.audioTrimMs / 1000)
        routes.setSpecific(key: routeKey, value: 1)
        guard c.audio else { return }

        do {
            try updateRoutes(startup: true)
        } catch {
            disposeRoutes()
            throw error
        }
        let timer = DispatchSource.makeTimerSource(queue: routes)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.logUnderruns()
            try? self?.updateRoutes(startup: false)
        }
        routeTimer = timer
        timer.resume()
    }

    deinit { stop() }

    // AVFoundation calls this from a single serial capture queue.
    func push(_ a: AudioChunk) {
        guard config.audio, !timing.stopped.load(ordering: .relaxed) else { return }
        let omitted = input.write(a, into: ring)
        if omitted > 0 { rejectedFrames.wrappingAdd(omitted, ordering: .relaxed) }
    }

    func setVideoDelay(_ seconds: Double) {
        timing.setVideoDelay(seconds)
    }

    func trim(_ seconds: Double) {
        guard seconds.isFinite else { return }
        var old = timing.trim.load(ordering: .relaxed)
        while true {
            let value = Double(bitPattern: old) + seconds
            guard value.isFinite else { return }
            let changed = timing.trim.compareExchange(
                expected: old, desired: value.bitPattern, ordering: .relaxed)
            if changed.exchanged { return }
            old = changed.original
        }
    }

    var underruns: Int { mainStats.underruns.load(ordering: .relaxed) }
    var teeUnderruns: Int { teeStats.underruns.load(ordering: .relaxed) }
    var jitterMarginMs: Double { mainStats.jitterMarginMs }
    // Silence due to missing frames during playback. dryNow reflects the latest callback.
    public var dryMs: Double { mainStats.dryMs }
    public var dryNow: Bool { mainStats.dryNow.load(ordering: .relaxed) }
    public var teeDryMs: Double { teeStats.dryMs }

    var status: String {
        statusLock.lock()
        let mainDescription = self.mainDescription
        let teeDescription = self.teeDescription
        statusLock.unlock()
        let delay = Double(bitPattern: mainStats.addedDelay.load(ordering: .relaxed))
        let lag = Double(bitPattern: mainStats.unavoidableLag.load(ordering: .relaxed))
        let scheduledLateness = Double(bitPattern: mainStats.scheduledLateness.load(ordering: .relaxed))
        let drops = mainStats.drops.load(ordering: .relaxed)
        let rejected = rejectedFrames.load(ordering: .relaxed)
        var status = mainDescription + String(
            format: ", added %.2f ms, jitter margin %.2f ms, underruns %lld, dry %.1f ms%@, drops %lld, rejected input frames %lld",
            delay * 1000, jitterMarginMs, Int64(underruns), dryMs, dryNow ? " (DRY NOW)" : "",
            Int64(drops), Int64(rejected))
        if lag > 0 {
            status += String(format: ", audio late by %.2f ms (unavoidable)", lag * 1000)
        }
        if scheduledLateness > 0 {
            status += String(format: ", scheduled audio lateness %.2f ms", scheduledLateness * 1000)
        }
        if let teeDescription {
            status += " | BlackHole \(teeDescription.device)"
            if teeDescription.active {
                let delay = Double(bitPattern: teeStats.addedDelay.load(ordering: .relaxed))
                let drops = teeStats.drops.load(ordering: .relaxed)
                status += String(format: ", added %.2f ms, jitter margin %.2f ms, tee underruns %lld, dry %.1f ms%@, drops %lld",
                                 delay * 1000, teeStats.jitterMarginMs, Int64(teeUnderruns), teeStats.dryMs,
                                 teeStats.dryNow.load(ordering: .relaxed) ? " (DRY NOW)" : "", Int64(drops))
            }
        }
        return status
    }

    func stop() {
        timing.stopped.store(true, ordering: .relaxed)
        if DispatchQueue.getSpecific(key: routeKey) != nil {
            disposeRoutes()
        } else {
            routes.sync { disposeRoutes() }
        }
    }

    private func disposeRoutes() {
        routeTimer?.cancel()
        routeTimer = nil
        Self.close(&main)
        Self.close(&tee)
        logUnderruns()
        mainStats.addedDelay.store(0, ordering: .relaxed)
        mainStats.unavoidableLag.store(0, ordering: .relaxed)
        mainStats.scheduledLateness.store(0, ordering: .relaxed)
        mainStats.jitterMargin.store(0, ordering: .relaxed)
        describe(main: config.audio ? "stopped" : "off", tee: nil)
    }

    private func logUnderruns() {
        let now = hostNow()
        guard now - lastUnderrunLog >= 1 else { return }
        let reports = [mainStats.report.take(label: "main"), teeStats.report.take(label: "BlackHole")]
            .compactMap { $0 }
        guard !reports.isEmpty else { return }
        lastUnderrunLog = now
        let line = "audio underrun | " + reports.joined(separator: " | ") + "\n"
        fputs(line, stderr)
    }

    private func describe(main: String, tee: (device: String, active: Bool)?) {
        statusLock.lock()
        mainDescription = main
        teeDescription = tee
        statusLock.unlock()
    }

    private func updateRoutes(startup: Bool) throws {
        guard !timing.stopped.load(ordering: .relaxed) else { return }
        let mainID = AudioDevice.find(config.audioOut)
        let teeID = config.blackhole ? AudioDevice.find("BlackHole 2ch") : nil
        // Dispose mismatched routes first, including when the default becomes the tee.
        if main?.device.id != mainID { Self.close(&main) }
        if tee?.device.id != teeID || (teeID != nil && teeID == mainID) { Self.close(&tee) }

        let mainStatus = refresh(&main, id: mainID, stats: mainStats, synchronized: true)
        if startup, main == nil { throw PlayerError.device(mainStatus) }

        var teeStatus: (device: String, active: Bool)?
        if config.blackhole {
            if teeID != nil && teeID == mainID {
                teeStatus = ("shares the selected output", false)
            } else {
                let status = refresh(&tee, id: teeID, stats: teeStats, synchronized: false)
                if startup, tee == nil { throw PlayerError.device("BlackHole 2ch: \(status)") }
                teeStatus = (status, tee != nil)
            }
        }
        describe(main: mainStatus, tee: teeStatus)
    }

    private func refresh(
        _ output: inout AudioHALOutput?, id: AudioDeviceID?, stats: AudioRenderStats, synchronized: Bool
    ) -> String {
        guard let id, var device = AudioDevice(id: id) else {
            Self.close(&output)
            stats.addedDelay.store(0, ordering: .relaxed)
            stats.unavoidableLag.store(0, ordering: .relaxed)
            stats.scheduledLateness.store(0, ordering: .relaxed)
            stats.jitterMargin.store(0, ordering: .relaxed)
            let match = synchronized ? config.audioOut ?? "system default output" : "BlackHole 2ch"
            return "\(match) unavailable"
        }
        // Re-request the buffer on a new device. Honor subsequent hardware buffer changes.
        if output == nil {
            device.requestBuffer(config.audioBuffer)
            if let updated = AudioDevice(id: id) { device = updated }
        }
        if let current = output, current.device.configurationMatches(device) {
            current.updateLatency(device)
        } else {
            Self.close(&output)
            stats.addedDelay.store(0, ordering: .relaxed)
            stats.unavoidableLag.store(0, ordering: .relaxed)
            stats.scheduledLateness.store(0, ordering: .relaxed)
            stats.jitterMargin.store(0, ordering: .relaxed)
            do {
                output = try AudioHALOutput(
                    device: device, ring: ring, timing: timing, stats: stats, synchronized: synchronized)
            } catch {
                return "\(device.name): \(error.localizedDescription)"
            }
        }
        return device.description
    }

    private static func close(_ output: inout AudioHALOutput?) {
        // Keep the callback context alive until CoreAudio stops calling into it.
        output?.stop()
        output = nil
    }

    public static func addedDelay(
        videoDelay: Double, trim: Double, callbackAge: Double, outputLatency: Double
    ) -> Double {
        max(0, videoDelay + trim - callbackAge - outputLatency)
    }

    fileprivate static func playbackDelay(
        bufferFrames: Int, rate: Double, targetDelay: Double, callbackAge: Double, outputLatency: Double,
        jitterMargin: Double
    ) -> Double {
        max(Double(bufferFrames) / rate + jitterMargin,
            addedDelay(videoDelay: targetDelay, trim: 0, callbackAge: callbackAge, outputLatency: outputLatency))
    }

    static func selftest() -> Bool {
        let epsilon = 1e-8
        guard abs(addedDelay(videoDelay: 0.060, trim: 0.004, callbackAge: 0.020, outputLatency: 0.010)
                    - 0.034) < epsilon,
              abs(addedDelay(videoDelay: 0.060, trim: -0.004, callbackAge: 0.020, outputLatency: 0.010)
                    - 0.026) < epsilon,
              addedDelay(videoDelay: 0.012, trim: -0.004, callbackAge: 0.010, outputLatency: 0.010) == 0
        else { return false }

        let ring = AudioFrameRing(capacity: 4)
        for start in [0, 4] {
            for n in start..<(start + 4) {
                ring.append(pts: 1 + Double(n) / 48_000, left: Float(n), right: -Float(n))
            }
            ring.publish(rate: 48_000, age: 0.02, newSegment: start == 0 ? 0 : nil)
            guard let window = ring.window(), window.range == start..<(start + 4) else { return false }
            for n in window.range {
                guard let sample = ring.read(n),
                      abs(sample.pts - (1 + Double(n) / 48_000)) < epsilon,
                      sample.left == Float(n), sample.right == -Float(n)
                else { return false }
            }
        }
        guard ring.read(0) == nil else { return false }

        let rate = 48_000.0
        let frequency = 1000.0
        let tone = AudioFrameRing(capacity: 131_072)
        for n in 0..<100_000 {
            let sample = Float(sin(2 * .pi * frequency * Double(n) / rate))
            tone.append(pts: Double(n) / rate, left: sample, right: sample)
        }
        tone.publish(rate: rate, age: 0, newSegment: 0)
        for ratio in [0.995, 1.005] {
            var previous: Float = 0
            var first: Double?
            var last = 0.0
            var periods = 0
            for n in 0..<96_000 {
                let phase = Double(n) * ratio
                let i = Int(phase)
                guard let x = tone.read(i), let y = tone.read(i + 1) else { return false }
                let current = audioInterpolate(x.left, y.left, phase: phase - Double(i))
                if previous < 0, current >= 0 {
                    let crossing = Double(n - 1) + Double(-previous / (current - previous))
                    if first == nil { first = crossing } else { periods += 1 }
                    last = crossing
                }
                previous = current
            }
            guard let first, periods > 0 else { return false }
            let measured = Double(periods) * rate / (last - first)
            guard abs(measured / frequency - 1) <= 0.005 + 1e-7 else { return false }
        }
        return AudioTiming.selftest() && AudioPCMInput.selftest()
            && AudioRingReader.selftest() && AudioRingReader.jitterSelftest()
    }
}

private final class AudioTiming: Sendable {
    let stopped = Atomic<Bool>(false)
    private let videoDelay = Atomic<UInt64>(Double.nan.bitPattern)
    private let pendingVideoDelay = Atomic<UInt64>(Double.nan.bitPattern)
    let trim: Atomic<UInt64>

    init(trim: Double) { self.trim = Atomic(trim.bitPattern) }

    func setVideoDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let previous = Double(bitPattern: videoDelay.load(ordering: .relaxed))
        let deadband = 0.002
        let change = abs(seconds - previous)
        if change < deadband {
            pendingVideoDelay.store(Double.nan.bitPattern, ordering: .relaxed)
            return
        }
        // A single present-grid step at 240 Hz is 4.17 ms. Confirm nearby
        // changes with the next median so alternating steps do not move the target.
        if change < 0.005 {
            let pending = Double(bitPattern: pendingVideoDelay.load(ordering: .relaxed))
            guard abs(seconds - pending) < deadband else {
                pendingVideoDelay.store(seconds.bitPattern, ordering: .relaxed)
                return
            }
        }
        pendingVideoDelay.store(Double.nan.bitPattern, ordering: .relaxed)
        videoDelay.store(seconds.bitPattern, ordering: .relaxed)
    }

    func playbackVideoDelay(at now: Double, firstArrival: Double) -> Double? {
        let value = Double(bitPattern: videoDelay.load(ordering: .relaxed))
        if value.isFinite { return value }
        return now - firstArrival >= 1 ? 0 : nil
    }

    static func selftest() -> Bool {
        let timing = AudioTiming(trim: 0)
        let first = 10.0
        guard timing.playbackVideoDelay(at: first + 0.999, firstArrival: first) == nil,
              timing.playbackVideoDelay(at: first + 1, firstArrival: first) == 0 else { return false }
        timing.setVideoDelay(0.020)
        for sample in [0.021, 0.020 + 1 / 240.0, 0.020, 0.020 + 1 / 240.0] {
            timing.setVideoDelay(sample)
            guard timing.playbackVideoDelay(at: first, firstArrival: first) == 0.020 else { return false }
        }
        let persistent = 0.020 + 1 / 240.0
        timing.setVideoDelay(persistent)
        return timing.playbackVideoDelay(at: first, firstArrival: first) == persistent
    }
}

private final class AudioRenderStats: Sendable {
    let addedDelay = Atomic<UInt64>(0)
    let unavoidableLag = Atomic<UInt64>(0)
    let scheduledLateness = Atomic<UInt64>(0)
    let jitterMargin = Atomic<UInt64>(0)
    let underruns = Atomic<Int>(0)
    let drops = Atomic<Int>(0)
    // Silence rendered because the ring ran out of audio, including a source that never resumes.
    let dryMicros = Atomic<Int>(0)
    let dryNow = Atomic<Bool>(false)
    let report = AudioUnderrunReport()

    var dryMs: Double { Double(dryMicros.load(ordering: .relaxed)) / 1000 }

    var jitterMarginMs: Double { Double(bitPattern: jitterMargin.load(ordering: .relaxed)) * 1000 }
}

// Single-slot handoff from each HAL callback to the route queue. Keep the first
// snapshot pending until the rate-limited logger can read it.
private final class AudioUnderrunReport: Sendable {
    private let pending = Atomic<Bool>(false)
    private let extra = Atomic<UInt64>(0)
    private let age = Atomic<UInt64>(0)
    private let latency = Atomic<UInt64>(0)
    private let videoDelay = Atomic<UInt64>(0)
    private let lateness = Atomic<UInt64>(0)

    func record(extra: Double, age: Double, latency: Double, videoDelay: Double, lateness: Double) {
        guard !pending.load(ordering: .acquiring) else { return }
        self.extra.store(extra.bitPattern, ordering: .relaxed)
        self.age.store(age.bitPattern, ordering: .relaxed)
        self.latency.store(latency.bitPattern, ordering: .relaxed)
        self.videoDelay.store(videoDelay.bitPattern, ordering: .relaxed)
        self.lateness.store(lateness.bitPattern, ordering: .relaxed)
        pending.store(true, ordering: .releasing)
    }

    func take(label: String) -> String? {
        guard pending.load(ordering: .acquiring) else { return nil }
        let line = String(
            format: "%@ extra %.2f ms, A %.2f ms, L %.2f ms, V %.2f ms, chunk lateness %.2f ms",
            label,
            Double(bitPattern: extra.load(ordering: .relaxed)) * 1000,
            Double(bitPattern: age.load(ordering: .relaxed)) * 1000,
            Double(bitPattern: latency.load(ordering: .relaxed)) * 1000,
            Double(bitPattern: videoDelay.load(ordering: .relaxed)) * 1000,
            Double(bitPattern: lateness.load(ordering: .relaxed)) * 1000)
        pending.store(false, ordering: .releasing)
        return line
    }
}

private struct AudioFrame {
    var pts: Double
    var left: Float
    var right: Float
}

private struct AudioFrameSlot: ~Copyable {
    let sequence = Atomic<Int>(0)
    let pts = Atomic<UInt64>(0)
    let stereo = Atomic<UInt64>(0)
}

private struct AudioJitterPeak {
    static let observationWindow = 3.0
    static let headroom = 0.002
    static let minimumMargin = 0.006
    static let maximumMargin = 0.030
    static let maximumPeak = maximumMargin - headroom
    private static let decayPerSecond = 0.001

    var peak = 0.0
    var releaseAt = 0.0

    func value(at now: Double) -> Double {
        max(0, peak - max(0, now - releaseAt) * Self.decayPerSecond)
    }

    // Peak-hold for the callback-side shortfall: a new maximum is held for the observation
    // window, then decays like the capture-side peak. O(1), no allocation, callback-thread only.
    mutating func observe(_ shortfall: Double, at now: Double) {
        guard shortfall > 0 else { return }
        if shortfall >= value(at: now) {
            peak = min(Self.maximumPeak, shortfall)
            releaseAt = now + Self.observationWindow
        }
    }

    static func margin(for peak: Double) -> Double {
        min(maximumMargin, max(minimumMargin, peak + headroom))
    }
}

// A single producer publishes each chunk to both independent readers. A stalled reader
// can lose old frames but cannot block the producer or the other reader. Atomic payloads
// and the twice-checked sequence make reads safe even if the writer laps a reader.
private final class AudioFrameRing: @unchecked Sendable {
    struct Window {
        var range: Range<Int>
        var segment: Int
        var rate: Double
        var age: Double
        var firstArrival: Double
        var chunkLateness: Double
        var jitterPeak: AudioJitterPeak
    }

    private let slots: UnsafeMutablePointer<AudioFrameSlot>
    private let capacity: Int
    private let mask: Int
    private let version = Atomic<Int>(0)
    private let head = Atomic<Int>(0)
    private let segment = Atomic<Int>(0)
    private let rate = Atomic<UInt64>(0)
    private let age = Atomic<UInt64>(0)
    private let firstArrival = Atomic<UInt64>(0)
    private let chunkLateness = Atomic<UInt64>(0)
    private let jitterPeak = Atomic<UInt64>(0)
    private let jitterReleaseAt = Atomic<UInt64>(0)
    private var jitterHistory = AudioPeakWindow(capacity: 4096)
    private var packetAgeFloor = AudioPeakWindow(capacity: 4096)
    private var captureJitter = AudioJitterPeak()
    private(set) var next = 0  // producer only

    init(capacity: Int) {
        precondition(capacity > 0 && capacity.nonzeroBitCount == 1)
        self.capacity = capacity
        mask = capacity - 1
        slots = .allocate(capacity: capacity)
        for i in 0..<capacity { (slots + i).initialize(to: AudioFrameSlot()) }
    }

    deinit {
        slots.deinitialize(count: capacity)
        slots.deallocate()
    }

    func append(pts: Double, left: Float, right: Float) {
        let slot = slots + (next & mask)
        slot.pointee.sequence.store(0, ordering: .sequentiallyConsistent)
        slot.pointee.pts.store(pts.bitPattern, ordering: .sequentiallyConsistent)
        let stereo = UInt64(left.bitPattern) | (UInt64(right.bitPattern) << 32)
        slot.pointee.stereo.store(stereo, ordering: .sequentiallyConsistent)
        slot.pointee.sequence.store(next + 1, ordering: .sequentiallyConsistent)
        next += 1
    }

    func publish(rate: Double, age: Double, newSegment: Int?,
                 arrival: Double = 0, packetAge: Double = 0) {
        // The recent minimum tracks normal transport delay separately from the
        // conservative absolute age used for sync.
        let normalAge = -packetAgeFloor.observe(age: -packetAge, at: arrival,
                                                over: AudioJitterPeak.observationWindow).age
        let chunkLateness = max(0, packetAge - normalAge)
        let recent = jitterHistory.observe(age: min(chunkLateness, AudioJitterPeak.maximumPeak),
                                           at: arrival, over: AudioJitterPeak.observationWindow)
        // Keep the previous peak's gradual release when it ages out of the window.
        if recent.age >= captureJitter.value(at: arrival) {
            captureJitter = AudioJitterPeak(peak: recent.age,
                                           releaseAt: recent.arrival + AudioJitterPeak.observationWindow)
        }
        version.wrappingAdd(1, ordering: .sequentiallyConsistent)
        if let newSegment { segment.store(newSegment, ordering: .sequentiallyConsistent) }
        if head.load(ordering: .sequentiallyConsistent) == 0 {
            firstArrival.store(arrival.bitPattern, ordering: .sequentiallyConsistent)
        }
        self.rate.store(rate.bitPattern, ordering: .sequentiallyConsistent)
        self.age.store(age.bitPattern, ordering: .sequentiallyConsistent)
        self.chunkLateness.store(chunkLateness.bitPattern, ordering: .sequentiallyConsistent)
        jitterPeak.store(captureJitter.peak.bitPattern, ordering: .sequentiallyConsistent)
        jitterReleaseAt.store(captureJitter.releaseAt.bitPattern, ordering: .sequentiallyConsistent)
        head.store(next, ordering: .sequentiallyConsistent)
        version.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    func window() -> Window? {
        for _ in 0..<3 {
            let before = version.load(ordering: .sequentiallyConsistent)
            guard before & 1 == 0 else { continue }
            let end = head.load(ordering: .sequentiallyConsistent)
            let segment = segment.load(ordering: .sequentiallyConsistent)
            let start = max(end - capacity, segment)
            let rate = Double(bitPattern: self.rate.load(ordering: .sequentiallyConsistent))
            let age = Double(bitPattern: self.age.load(ordering: .sequentiallyConsistent))
            let firstArrival = Double(bitPattern: self.firstArrival.load(ordering: .sequentiallyConsistent))
            let chunkLateness = Double(bitPattern: self.chunkLateness.load(ordering: .sequentiallyConsistent))
            let jitterPeak = AudioJitterPeak(
                peak: Double(bitPattern: self.jitterPeak.load(ordering: .sequentiallyConsistent)),
                releaseAt: Double(bitPattern: self.jitterReleaseAt.load(ordering: .sequentiallyConsistent)))
            if before == version.load(ordering: .sequentiallyConsistent), start < end {
                return Window(range: start..<end, segment: segment, rate: rate, age: age,
                              firstArrival: firstArrival, chunkLateness: chunkLateness, jitterPeak: jitterPeak)
            }
        }
        return nil
    }

    func read(_ index: Int) -> AudioFrame? {
        let slot = slots + (index & mask)
        let sequence = index + 1
        guard slot.pointee.sequence.load(ordering: .sequentiallyConsistent) == sequence
        else { return nil }
        let pts = slot.pointee.pts.load(ordering: .sequentiallyConsistent)
        let stereo = slot.pointee.stereo.load(ordering: .sequentiallyConsistent)
        guard slot.pointee.sequence.load(ordering: .sequentiallyConsistent) == sequence
        else { return nil }
        return AudioFrame(pts: Double(bitPattern: pts),
                          left: Float(bitPattern: UInt32(truncatingIfNeeded: stereo)),
                          right: Float(bitPattern: UInt32(stereo >> 32)))
    }

    func phase(at pts: Double, in range: Range<Int>) -> Double? {
        var low = range.lowerBound
        var high = range.upperBound
        while low < high {
            let mid = low + (high - low) / 2
            guard let sample = read(mid) else { return nil }
            if sample.pts <= pts { low = mid + 1 } else { high = mid }
        }
        if low == range.lowerBound { return Double(low) }
        guard let x = read(low - 1) else { return nil }
        if low == range.upperBound { return pts > x.pts ? Double(low) : Double(low - 1) }
        guard let y = read(low) else { return nil }
        return Double(low - 1) + (pts - x.pts) / (y.pts - x.pts)
    }
}

private func audioInterpolate(_ a: Float, _ b: Float, phase: Double) -> Float {
    a + (b - a) * Float(phase)
}

private struct PCMFormat {
    let rate: Double
    let channels: Int
    let planes: Int
    let stride: Int
    let width: Int
    let bits: Int
    let flags: AudioFormatFlags
    private let scale: Double
    private let mask: UInt64
    private let sign: UInt64
    private let shift: Int

    init?(_ format: AudioStreamBasicDescription) {
        let channels = Int(format.mChannelsPerFrame)
        let stride = Int(format.mBytesPerFrame)
        let bits = Int(format.mBitsPerChannel)
        let flags = format.mFormatFlags
        let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
        let samplesPerPlaneFrame = planar ? 1 : channels
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mSampleRate.isFinite, format.mSampleRate > 0,
              channels > 0, stride > 0, stride % samplesPerPlaneFrame == 0
        else { return nil }

        let width = stride / samplesPerPlaneFrame
        guard (1...8).contains(width), (1...(width * 8)).contains(bits) else { return nil }
        if flags & kAudioFormatFlagIsFloat != 0 {
            guard bits == 32 || bits == 64 else { return nil }
        }
        let fraction = Int((flags & kLinearPCMFormatFlagsSampleFractionMask)
            >> kLinearPCMFormatFlagsSampleFractionShift)
        self.rate = format.mSampleRate
        self.channels = channels
        self.planes = planar ? channels : 1
        self.stride = stride
        self.width = width
        self.bits = bits
        self.flags = flags
        scale = exp2(Double(fraction == 0 ? bits - 1 : fraction))
        mask = UInt64.max >> (64 - bits)
        sign = UInt64(1) << (bits - 1)
        shift = flags & kAudioFormatFlagIsAlignedHigh != 0 ? width * 8 - bits : 0
    }

    func sample(_ source: UnsafeRawPointer) -> Float {
        let bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        let raw: UInt64
        switch width {
        case 1:
            raw = UInt64(source.load(as: UInt8.self))
        case 2:
            let value = source.loadUnaligned(as: UInt16.self)
            raw = UInt64(bigEndian ? UInt16(bigEndian: value) : UInt16(littleEndian: value))
        case 4:
            let value = source.loadUnaligned(as: UInt32.self)
            raw = UInt64(bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value))
        case 8:
            let value = source.loadUnaligned(as: UInt64.self)
            raw = bigEndian ? UInt64(bigEndian: value) : UInt64(littleEndian: value)
        default:
            var value: UInt64 = 0
            for byte in 0..<width {
                let offset = bigEndian ? byte : (width - 1 - byte)
                value = (value << 8) | UInt64(source.load(fromByteOffset: offset, as: UInt8.self))
            }
            raw = value
        }

        let value = (raw >> shift) & mask
        if flags & kAudioFormatFlagIsFloat != 0 {
            let sample = bits == 32 ? Float(bitPattern: UInt32(value)) : Float(Double(bitPattern: value))
            return sample.isFinite ? sample : 0
        }
        if flags & kAudioFormatFlagIsSignedInteger != 0 {
            let extended = Int64(bitPattern: (value ^ sign) &- sign)
            return Float(Double(extended) / scale)
        }
        return Float((Double(value) - Double(sign)) / scale)
    }
}

private struct AudioPeakWindow {
    struct Peak {
        var arrival = 0.0
        var age = 0.0
    }

    private var peaks: [Peak]
    private var first = 0
    private var end = 0

    init(capacity: Int) {
        precondition(capacity > 0 && capacity.nonzeroBitCount == 1)
        peaks = Array(repeating: Peak(), count: capacity)
    }

    mutating func observe(age: Double, at arrival: Double, over duration: Double) -> Peak {
        let mask = peaks.count - 1
        // Newer peaks supersede smaller ones. The oldest surviving sample is the maximum.
        while first < end && peaks[first & mask].arrival < arrival - duration { first += 1 }
        while first < end && peaks[(end - 1) & mask].age <= age { end -= 1 }
        if end - first == peaks.count {
            // Preserve a conservative peak even if tiny chunks fill the history.
            let oldest = peaks[first & mask].age
            first += 1
            peaks[first & mask].age = oldest
        }
        peaks[end & mask] = Peak(arrival: arrival, age: age)
        end += 1
        return peaks[first & mask]
    }
}

private struct AudioCaptureAge {
    private var history = AudioPeakWindow(capacity: 1024)
    private var lastArrival: Double?
    private var heldAge = 0.0

    mutating func observe(age: Double, at arrival: Double) -> Double {
        let peak = history.observe(age: age, at: arrival, over: 1)
        let elapsed = max(0, arrival - (lastArrival ?? arrival))
        heldAge = max(peak.age, heldAge * exp(-elapsed / 2))
        lastArrival = arrival
        return heldAge
    }
}

// Reuse storage even when CoreMedia delivers a fragmented or non-interleaved buffer.
private final class AudioPCMInput {
    private static let maxPlanes = 256
    private static let scratchBytes = 262_144
    private let buffers = AudioBufferList.allocate(maximumBuffers: maxPlanes)
    private let scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchBytes, alignment: 16)
    private var nextPTS = -Double.infinity
    private var previousRate = 0.0
    private var captureAge = AudioCaptureAge()

    deinit {
        buffers.unsafeMutablePointer.deallocate()
        scratch.deallocate()
    }

    func write(_ chunk: AudioChunk, into ring: AudioFrameRing) -> Int {
        let count = CMSampleBufferGetNumSamples(chunk.sample)
        guard count > 0, count <= Int(Int32.max), chunk.pts.isFinite,
              let description = CMSampleBufferGetFormatDescription(chunk.sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = PCMFormat(asbd.pointee), format.planes <= Self.maxPlanes else { return count }
        let period = 1 / format.rate
        let reset = format.rate != previousRate || abs(chunk.pts - nextPTS) > max(0.003, 4 * period)
        // Keep PTS strictly increasing within a segment despite small packet overlaps.
        let pts = reset ? chunk.pts : max(chunk.pts, nextPTS - period * 0.5)
        let start = ring.next
        let limit = Self.scratchBytes / (format.stride * format.planes)
        guard limit > 0 else { return count }
        let planar = format.flags & kAudioFormatFlagIsNonInterleaved != 0
        var moved = 0
        while moved < count {
            let batch = min(count - moved, limit)
            let planeBytes = batch * format.stride
            buffers.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(format.planes)
            for plane in 0..<format.planes {
                buffers[plane] = AudioBuffer(mNumberChannels: UInt32(planar ? 1 : format.channels),
                                             mDataByteSize: UInt32(planeBytes),
                                             mData: scratch + plane * planeBytes)
            }
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                chunk.sample, at: Int32(moved), frameCount: Int32(batch), into: buffers.unsafeMutablePointer) == noErr
            else { break }
            let left = UnsafeRawPointer(scratch)
            let right = left + (format.channels == 1 ? 0 : (planar ? planeBytes : format.width))
            for i in 0..<batch {
                let offset = i * format.stride
                ring.append(pts: pts + Double(moved + i) * period,
                            left: format.sample(left + offset), right: format.sample(right + offset))
            }
            moved += batch
        }
        if moved > 0 {
            let arrival = chunk.arrival.isFinite ? chunk.arrival : hostNow()
            let observedAge = max(0, arrival - chunk.pts)
            let age = captureAge.observe(age: observedAge, at: arrival)
            nextPTS = pts + Double(moved) * period
            previousRate = format.rate
            ring.publish(rate: format.rate, age: age, newSegment: reset ? start : nil,
                         arrival: arrival, packetAge: observedAge)
        }
        return count - moved
    }

    static func selftest() -> Bool {
        let rate = 48_000.0
        let ring = AudioFrameRing(capacity: 8)
        let input = AudioPCMInput()
        let integerBytes: [UInt8] = [0, 0x80, 0, 0x40, 0, 0x20, 0, 0xc0]
        let planarBytes: [UInt8] = [0, 0, 0x80, 0xbe, 0, 0, 0, 0x3f,
                                    0, 0, 0x80, 0x3e, 0, 0, 0, 0xbf]
        let bigEndianBytes: [UInt8] = [0x80, 0, 0, 0, 0x40, 0, 0, 0,
                                      0x20, 0, 0, 0, 0xc0, 0, 0, 0]
        let signed = kAudioFormatFlagIsSignedInteger
        let packed = kAudioFormatFlagIsPacked
        let planar = kAudioFormatFlagIsNonInterleaved
        let inputs = [
            (integerBytes, signed | packed, 4, 16, Float(-1), Float(0.5), Float(0.25), Float(-0.5)),
            (planarBytes, kAudioFormatFlagIsFloat | packed | planar, 4, 32, -0.25, 0.25, 0.5, -0.5),
            (bigEndianBytes, signed | kAudioFormatFlagIsAlignedHigh | kAudioFormatFlagIsBigEndian,
             8, 24, -1, 0.5, 0.25, -0.5)
        ]
        for (i, test) in inputs.enumerated() {
            let (bytes, flags, stride, bits, l0, r0, l1, r1) = test
            var format = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                mBytesPerPacket: UInt32(stride), mFramesPerPacket: 1, mBytesPerFrame: UInt32(stride),
                mChannelsPerFrame: 2, mBitsPerChannel: UInt32(bits), mReserved: 0)
            var description: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
                                                  magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                  formatDescriptionOut: &description) == noErr,
                  let description else { return false }
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
                  let block else { return false }
            let copied = bytes.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: $0.count)
            }
            var sample: CMSampleBuffer?
            let pts = CMTime(value: Int64(i * 48_000), timescale: 48_000)
            guard copied == noErr,
                  CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 2,
                    presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
                  let sample, input.write(AudioChunk(pts: Double(i), arrival: Double(i) + 0.01, sample: sample),
                                          into: ring) == 0,
                  let x = ring.read(i * 2), let y = ring.read(i * 2 + 1),
                  x.left == l0, x.right == r0, y.left == l1, y.right == r1,
                  abs(y.pts - (Double(i) + 1 / rate)) < 1e-9
            else { return false }
        }
        return true
    }
}

private struct AudioDevice {
    let id: AudioDeviceID
    let name: String
    let nominalRate: Double
    let actualRate: Double
    let buffer: UInt32
    let streams: [AudioStreamID]
    let channels: UInt32
    let dataSource: UInt32?
    let safety: UInt32
    let deviceLatency: UInt32
    let streamLatency: UInt32

    var downstreamLatency: Double { (Double(deviceLatency) + Double(streamLatency)) / actualRate }
    var totalLatency: Double { downstreamLatency + (Double(safety) + Double(buffer)) / actualRate }
    var description: String {
        String(format: "%@, %.1f Hz, %u frames, L estimate %.2f ms",
               name, actualRate, buffer, totalLatency * 1000)
    }

    init?(id: AudioDeviceID) {
        let streams = Self.streams(id)
        guard !streams.isEmpty,
              Self.get(id, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1,
              let nominal = Self.get(id, kAudioDevicePropertyNominalSampleRate, initial: 0.0),
              nominal.isFinite, nominal > 0,
              let buffer = Self.get(id, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0)),
              buffer > 0
        else { return nil }

        self.id = id
        self.name = Self.name(id) ?? "output \(id)"
        self.nominalRate = nominal
        let actual = Self.get(id, kAudioDevicePropertyActualSampleRate, initial: 0.0) ?? 0
        self.actualRate = actual.isFinite && actual > 0 ? actual : nominal
        self.buffer = buffer
        self.streams = streams

        let output = kAudioObjectPropertyScopeOutput
        var channelCount: UInt32 = 0
        var selectedStreamLatency: UInt32 = 0
        for stream in streams {
            let format = Self.get(stream, kAudioStreamPropertyVirtualFormat,
                                  initial: AudioStreamBasicDescription())
            let count = format?.mChannelsPerFrame ?? 0
            let start = Self.get(stream, kAudioStreamPropertyStartingChannel, initial: UInt32(0))
                ?? (channelCount + 1)
            channelCount += count
            if count > 0, start <= 2 {
                let latency = Self.get(stream, kAudioStreamPropertyLatency, initial: UInt32(0)) ?? 0
                selectedStreamLatency = max(selectedStreamLatency, latency)
            }
        }
        guard channelCount > 0 else { return nil }
        channels = min(2, channelCount)
        dataSource = Self.get(id, kAudioDevicePropertyDataSource, scope: output, initial: UInt32(0))
        safety = Self.get(id, kAudioDevicePropertySafetyOffset, scope: output, initial: UInt32(0)) ?? 0
        deviceLatency = Self.get(id, kAudioDevicePropertyLatency, scope: output, initial: UInt32(0)) ?? 0
        streamLatency = selectedStreamLatency
    }

    func configurationMatches(_ other: AudioDevice) -> Bool {
        id == other.id && nominalRate == other.nominalRate && buffer == other.buffer
            && streams == other.streams && channels == other.channels && dataSource == other.dataSource
    }

    func requestBuffer(_ requested: Int) {
        var address = Self.address(kAudioDevicePropertyBufferFrameSize)
        var writable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &writable) == noErr, writable.boolValue
        else { return }
        var count = UInt32(clamping: requested)
        if let range = Self.get(id, kAudioDevicePropertyBufferFrameSizeRange, initial: AudioValueRange()),
           range.mMinimum >= 1, range.mMaximum <= Double(UInt32.max),
           range.mMinimum <= range.mMaximum {
            count = min(max(count, UInt32(range.mMinimum.rounded(.up))), UInt32(range.mMaximum.rounded(.down)))
        }
        guard count != buffer else { return }
        _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &count)
    }

    static func find(_ match: String?) -> AudioDeviceID? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let match else {
            let id = get(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0))
            return id == kAudioObjectUnknown ? nil : id
        }
        let devices = ids(system, address(kAudioHardwarePropertyDevices))
        return devices.first { id in
            guard let name = name(id), name.localizedCaseInsensitiveContains(match),
                  get(id, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1
            else { return false }
            return !streams(id).isEmpty
        }
    }

    private static func name(_ id: AudioDeviceID) -> String? {
        get(id, kAudioObjectPropertyName, initial: nil as Unmanaged<CFString>?)
            .flatMap { $0?.takeRetainedValue() as String? }
    }

    private static func streams(_ id: AudioDeviceID) -> [AudioStreamID] {
        ids(id, address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput))
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T>(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T
    ) -> T? {
        var address = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    private static func ids(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var property = property
        var size: UInt32 = 0
        let width = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr,
              Int(size) >= width, Int(size) % width == 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / width)
        let status = ids.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(id, &property, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        return Array(ids.prefix(Int(size) / width))
    }
}

private final class AudioHALOutput {
    let device: AudioDevice
    private let ring: AudioFrameRing
    private let timing: AudioTiming
    private let stats: AudioRenderStats
    private let synchronized: Bool
    private let actualRate = Atomic<UInt64>(0)
    private let downstreamLatency = Atomic<UInt64>(0)
    private let totalLatency = Atomic<UInt64>(0)
    private let stopping = Atomic<Bool>(false)
    private var reader = AudioRingReader()
    private var hasPlayed = false
    private var inUnderrun = false
    private var unit: AudioUnit?

    init(device: AudioDevice, ring: AudioFrameRing, timing: AudioTiming,
         stats: AudioRenderStats, synchronized: Bool) throws {
        self.device = device
        self.ring = ring
        self.timing = timing
        self.stats = stats
        self.synchronized = synchronized
        updateLatency(device)

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw PlayerError.device("AUHAL component unavailable")
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), "create AUHAL")
        guard let instance else { throw PlayerError.device("AUHAL returned no instance") }

        do {
            var enabled: UInt32 = 1
            var disabled: UInt32 = 0
            try Self.set(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enabled)
            try Self.set(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disabled)
            var id = device.id
            try Self.set(instance, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id)
            var format = AudioStreamBasicDescription(
                mSampleRate: device.nominalRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: device.channels, mBitsPerChannel: 32, mReserved: 0)
            try Self.set(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format)

            var callback = AURenderCallbackStruct(
                inputProc: { context, flags, time, _, count, data in
                    Unmanaged<AudioHALOutput>.fromOpaque(context).takeUnretainedValue()
                        .render(flags, time.pointee, count, data)
                },
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try Self.set(instance, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback)
            try Self.check(AudioUnitInitialize(instance), "initialize AUHAL")
            try Self.check(AudioOutputUnitStart(instance), "start AUHAL")
            unit = instance
        } catch {
            stopping.store(true, ordering: .relaxed)
            Self.dispose(instance)
            stats.dryNow.store(false, ordering: .relaxed)
            throw error
        }
    }

    deinit { stop() }

    func stop() {
        guard let unit else { return }
        stopping.store(true, ordering: .relaxed)
        Self.dispose(unit)
        stats.dryNow.store(false, ordering: .relaxed)
        self.unit = nil
    }

    func updateLatency(_ device: AudioDevice) {
        actualRate.store(device.actualRate.bitPattern, ordering: .relaxed)
        downstreamLatency.store(device.downstreamLatency.bitPattern, ordering: .relaxed)
        totalLatency.store(device.totalLatency.bitPattern, ordering: .relaxed)
    }

    private func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: AudioTimeStamp,
        _ count: UInt32, _ data: UnsafeMutablePointer<AudioBufferList>?
    ) -> OSStatus {
        guard count > 0, let data else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        let channels = Int(device.channels)
        guard buffers.count == channels, buffers[0].mDataByteSize >= count * 4,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
        var right: UnsafeMutablePointer<Float>?
        if channels == 2 {
            guard buffers[1].mDataByteSize >= count * 4,
                  let plane = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
            right = plane
        }

        let frames = Int(count)
        left.update(repeating: 0, count: frames)
        right?.update(repeating: 0, count: frames)
        let now = hostNow()
        guard !isStopping else {
            stats.dryNow.store(false, ordering: .relaxed)
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }

        let rate = Double(bitPattern: actualRate.load(ordering: .relaxed))
        guard let window = ring.window(),
              let videoDelay = timing.playbackVideoDelay(at: now, firstArrival: window.firstArrival) else {
            _ = recordDry(hasPlayed ? frames : 0, at: rate)
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }
        let fullLatency = Double(bitPattern: totalLatency.load(ordering: .relaxed))
        let trim = Double(bitPattern: timing.trim.load(ordering: .relaxed))
        let targetDelay = synchronized ? videoDelay + trim : 0
        let jitterMargin = reader.jitterMargin(for: window, at: now)
        let extra = AudioOut.playbackDelay(bufferFrames: max(frames, Int(device.buffer)), rate: rate,
                                           targetDelay: targetDelay, callbackAge: window.age,
                                           outputLatency: fullLatency, jitterMargin: jitterMargin)
        stats.addedDelay.store(extra.bitPattern, ordering: .relaxed)
        stats.jitterMargin.store(jitterMargin.bitPattern, ordering: .relaxed)
        if synchronized {
            let rawLag = window.age + fullLatency - targetDelay
            stats.unavoidableLag.store(max(0, rawLag).bitPattern, ordering: .relaxed)
            stats.scheduledLateness.store(max(0, rawLag + extra).bitPattern, ordering: .relaxed)
        }

        // The timestamp is the hardware handoff of frame zero. Its lead already
        // accounts for buffer and safety frames. Add those only without host time.
        let acousticTime: Double
        if timestamp.mFlags.contains(.hostTimeValid), timestamp.mHostTime != 0 {
            acousticTime = hostSeconds(ticks: timestamp.mHostTime)
                + Double(bitPattern: downstreamLatency.load(ordering: .relaxed))
        } else {
            acousticTime = now + fullLatency
        }
        let sourceTime = acousticTime - (window.age + fullLatency + extra)
        let result = reader.render(ring, window: window, target: sourceTime, rate: rate,
                                   frames: frames, left: left, right: right)
        // Continuing silence should not drive the adaptive margin to its cap.
        if !inUnderrun {
            reader.observeHeadroom(in: ring, window: window, requiredEnd: result.requiredEnd, extra: extra,
                                   bufferTime: Double(max(frames, Int(device.buffer))) / rate, at: now)
        }
        if result.wrote {
            flags.pointee.remove(.unitRenderAction_OutputIsSilence)
        } else {
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
        }
        if recordDry(result.missingFrames, at: rate) {
            let lateness = reader.noteUnderrun(window: window, at: now)
            stats.jitterMargin.store(reader.jitterMargin(for: window, at: now).bitPattern, ordering: .relaxed)
            stats.report.record(extra: extra, age: window.age, latency: fullLatency, videoDelay: videoDelay,
                                lateness: lateness)
        }
        if result.wrote {
            hasPlayed = true
            if !result.underrun { inUnderrun = false }
        }
        if result.drops > 0 { stats.drops.wrappingAdd(result.drops, ordering: .relaxed) }
        return noErr
    }

    private var isStopping: Bool {
        stopping.load(ordering: .relaxed) || timing.stopped.load(ordering: .relaxed)
    }

    private func recordDry(_ missingFrames: Int, at rate: Double) -> Bool {
        let dry = missingFrames > 0 && !isStopping
        stats.dryNow.store(dry, ordering: .relaxed)
        guard dry else { return false }
        stats.dryMicros.wrappingAdd(Int((Double(missingFrames) / rate * 1e6).rounded()), ordering: .relaxed)
        guard hasPlayed, !inUnderrun else { return false }
        inUnderrun = true
        stats.underruns.wrappingAdd(1, ordering: .relaxed)
        return true
    }

    private static func dispose(_ unit: AudioUnit) {
        _ = AudioOutputUnitStop(unit)
        _ = AudioUnitUninitialize(unit)
        _ = AudioComponentInstanceDispose(unit)
    }

    private static func set<T>(
        _ instance: AudioUnit, _ property: AudioUnitPropertyID,
        _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: inout T
    ) throws {
        let status = withUnsafePointer(to: &value) {
            AudioUnitSetProperty(instance, property, scope, element, $0, UInt32(MemoryLayout<T>.size))
        }
        try check(status, "set AUHAL property \(property)")
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw PlayerError.device("\(operation) (OSStatus \(status))") }
    }
}

private struct AudioRingReader {
    private var phase: Double?
    private var segment: Int?
    private var anchored = false
    private var speed = 1.0
    private var jitterFeedback = AudioJitterPeak()
    private var callbackPeak = AudioJitterPeak()

    func jitterMargin(for window: AudioFrameRing.Window, at now: Double) -> Double {
        AudioJitterPeak.margin(for: max(window.jitterPeak.value(at: now), jitterFeedback.value(at: now),
                                        callbackPeak.value(at: now)))
    }

    // Headroom = end of the newest available sample minus the newest sample this callback
    // needs (negative = underrun). Chunk arrival stamps can look on time while chunks are
    // emitted late, so measure it here every callback. The shortfall is expressed as the
    // margin that would have made headroom zero: actual extra delay minus the buffer, minus headroom.
    mutating func observeHeadroom(in ring: AudioFrameRing, window: AudioFrameRing.Window, requiredEnd: Double,
                                  extra: Double, bufferTime: Double, at now: Double) {
        guard let last = ring.read(window.range.upperBound - 1) else { return }
        let headroom = last.pts + 1 / window.rate - requiredEnd
        callbackPeak.observe(extra - bufferTime - headroom, at: now)
    }

    mutating func noteUnderrun(window: AudioFrameRing.Window, at now: Double) -> Double {
        let peak = max(window.chunkLateness, callbackPeak.value(at: now),
                       window.jitterPeak.value(at: now), jitterFeedback.value(at: now),
                       AudioJitterPeak.minimumMargin - AudioJitterPeak.headroom)
        jitterFeedback = AudioJitterPeak(peak: min(AudioJitterPeak.maximumPeak, peak * 1.5), releaseAt: now)
        return window.chunkLateness
    }

    static func jitterSelftest() -> Bool {
        jitterPolicySelftest()
            && jitterSelftest(jitterMs: [0, 2, 9, 1, 0, 9, 0, 6, 0, 0, 0, 0], burstTest: false)
            && jitterSelftest(jitterMs: [0, 0, 12, 0, 12, 1, 0, 12, 0, 4, 0, 12], burstTest: true)
            && jitterSelftest(jitterMs: [0, 3, 9, 1, 0, 9, 2, 0, 6, 0, 9, 4], burstTest: false,
                              chunkFrames: 1024, reportedLateness: 0.0003)
    }

    private static func jitterPolicySelftest() -> Bool {
        let rate = 48_000.0
        let ring = AudioFrameRing(capacity: 4)
        var main = AudioRingReader()
        let tee = AudioRingReader()
        ring.append(pts: 1, left: 1, right: 1)
        ring.publish(rate: rate, age: 0.020, newSegment: 0, arrival: 1.020, packetAge: 0.020)
        ring.append(pts: 1.5, left: 1, right: 1)
        ring.publish(rate: rate, age: 0.020, newSegment: nil, arrival: 1.520, packetAge: 0.020)
        guard let initial = ring.window(), main.jitterMargin(for: initial, at: 1) == 0.006 else { return false }

        ring.append(pts: 2, left: 1, right: 1)
        ring.publish(rate: rate, age: 0.032, newSegment: nil, arrival: 2.032, packetAge: 0.032)
        ring.append(pts: 3, left: 1, right: 1)
        ring.publish(rate: rate, age: 0.032, newSegment: nil, arrival: 3.021, packetAge: 0.021)
        guard let window = ring.window(),
              abs(main.jitterMargin(for: window, at: 5.032) - 0.014) < 1e-9,
              abs(main.jitterMargin(for: window, at: 6.032) - 0.013) < 1e-9 else { return false }

        let underrunTime = 3.021
        _ = main.noteUnderrun(window: window, at: underrunTime)
        guard abs(main.jitterMargin(for: window, at: underrunTime) - 0.020) < 1e-9,
              abs(main.jitterMargin(for: window, at: underrunTime + 1) - 0.019) < 1e-9,
              abs(tee.jitterMargin(for: window, at: underrunTime) - 0.014) < 1e-9 else { return false }
        _ = main.noteUnderrun(window: window, at: underrunTime)
        _ = main.noteUnderrun(window: window, at: underrunTime)
        return main.jitterMargin(for: window, at: underrunTime) == 0.030
    }

    // reportedLateness models a producer (FileSource) whose arrival stamps look on time by pts while
    // the chunks are emitted late: only the callback-side headroom can see that jitter.
    private static func jitterSelftest(jitterMs: [Double], burstTest: Bool, chunkFrames: Int = 8192,
                                       reportedLateness: Double? = nil) -> Bool {
        let rate = 48_000.0
        let frames = 128
        let outputLead = burstTest ? Double(frames) / rate : 0
        let ring = AudioFrameRing(capacity: 65_536)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        samples.initialize(repeating: 0, count: frames)
        defer { samples.deallocate() }
        var main = AudioRingReader()
        var tee = AudioRingReader()
        var nextChunk = 0
        var captureAge = AudioCaptureAge()
        var mainFailures = 0
        var teeFailures = 0
        for frame in stride(from: 0, to: Int(20 * rate), by: frames) {
            let now = Double(frame) / rate
            while true {
                let jitter = jitterMs[(nextChunk / chunkFrames) % jitterMs.count] / 1000
                let arrival = Double(nextChunk) / rate + jitter
                guard arrival <= now else { break }
                let end = nextChunk + chunkFrames
                for n in nextChunk..<end {
                    ring.append(pts: Double(n) / rate, left: 1, right: 1)
                }
                // A low capture-age estimate isolates the delay floor during timer bursts.
                let seen = reportedLateness ?? jitter
                let age = burstTest ? 0.0004 : captureAge.observe(age: seen, at: arrival)
                ring.publish(rate: rate, age: age, newSegment: nextChunk == 0 ? 0 : nil,
                             arrival: arrival, packetAge: seen)
                nextChunk = end
            }
            guard let window = ring.window() else { continue }
            let mainDelay = AudioOut.playbackDelay(bufferFrames: frames, rate: rate, targetDelay: 0.012,
                                                   callbackAge: window.age, outputLatency: 0.010,
                                                   jitterMargin: main.jitterMargin(for: window, at: now))
            let teeDelay = AudioOut.playbackDelay(bufferFrames: frames, rate: rate, targetDelay: 0,
                                                  callbackAge: window.age, outputLatency: 0.003,
                                                  jitterMargin: tee.jitterMargin(for: window, at: now))
            let primary = main.render(ring, window: window, target: now + outputLead - window.age - mainDelay,
                                      rate: rate, frames: frames, left: samples, right: nil)
            let mirror = tee.render(ring, window: window, target: now + outputLead - window.age - teeDelay,
                                    rate: rate, frames: frames, left: samples, right: nil)
            main.observeHeadroom(in: ring, window: window, requiredEnd: primary.requiredEnd,
                                 extra: mainDelay, bufferTime: Double(frames) / rate, at: now)
            tee.observeHeadroom(in: ring, window: window, requiredEnd: mirror.requiredEnd,
                                extra: teeDelay, bufferTime: Double(frames) / rate, at: now)
            if primary.underrun { _ = main.noteUnderrun(window: window, at: now) }
            if mirror.underrun { _ = tee.noteUnderrun(window: window, at: now) }
            if now >= 1 {
                if primary.underrun || !primary.wrote { mainFailures += 1 }
                if mirror.underrun || !mirror.wrote { teeFailures += 1 }
            }
        }
        print("jitter selftest chunk \(chunkFrames) burst \(burstTest) after warmup — underrun or silent callbacks "
              + "(main \(mainFailures), tee \(teeFailures))")
        return mainFailures == 0 && teeFailures == 0
    }

    struct RenderResult {
        let wrote: Bool
        let missingFrames: Int
        let drops: Int
        let requiredEnd: Double
        var underrun: Bool { missingFrames > 0 }
    }

    mutating func render(
        _ ring: AudioFrameRing, window: AudioFrameRing.Window, target: Double, rate: Double,
        frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?
    ) -> RenderResult {
        let end = window.range.upperBound
        let first = max(Int(phase ?? Double(window.range.lowerBound)), window.range.lowerBound)
        var drops = phase.map { max(0, first - Int($0)) } ?? 0
        var position = drops > 0 ? Double(first) : phase ?? Double(first)
        if drops > 0 || segment != window.segment {
            anchored = false
            segment = window.segment
        }

        let catchUp = 0.020
        let currentPTS = ring.read(first).map { $0.pts + (position - Double(first)) / window.rate }
        if !anchored || currentPTS.map({ target - $0 > catchUp }) == true {
            anchored = false
            if first < end, let start = ring.phase(at: target, in: first..<end) {
                let next = max(position, start)
                drops += Int(next) - first
                position = next
            }
            speed = 1
        }

        let index = Int(position)
        let duration = Double(frames) / rate
        let targetEnd = target + duration
        guard index < end, let current = ring.read(index) else {
            var requiredEnd = targetEnd
            if anchored, let last = ring.read(end - 1) {
                requiredEnd = last.pts + (position - Double(end - 1)) / window.rate + duration * speed
            }
            phase = Double(index)
            anchored = false
            return RenderResult(wrote: false, missingFrames: frames, drops: drops, requiredEnd: requiredEnd)
        }
        let pts = current.pts + (position - Double(index)) / window.rate
        let error = target - pts
        let offset: Int
        if error < 0 && (!anchored || error < -catchUp) {
            // Delay increases and capture gaps can leave an unfilled prefix.
            offset = Int(min(Double(frames), ceil(-error * rate)))
            if offset == frames {
                phase = position
                anchored = false
                return RenderResult(wrote: false, missingFrames: 0, drops: drops, requiredEnd: targetEnd)
            }
        } else {
            offset = 0
        }

        // Time-domain fill error: actual queued duration minus the queue needed
        // for the target PTS. The slow correction matches the two running clocks.
        let fillError = error + Double(offset) / rate
        let desiredSpeed = 1 + min(0.005, max(-0.005, fillError * 0.25))
        speed += (desiredSpeed - speed) * min(1, 4 * duration)
        let step = window.rate / rate * speed
        let requiredEnd = anchored ? pts + Double(frames - offset) * step / window.rate : targetEnd

        for i in offset..<frames {
            let index = Int(position)
            guard index < end, let x = ring.read(index) else {
                phase = Double(index)
                anchored = false
                return RenderResult(wrote: i > offset, missingFrames: frames - i,
                                    drops: drops, requiredEnd: requiredEnd)
            }
            let y = index + 1 < end ? ring.read(index + 1) ?? x : x
            let fraction = position - Double(index)
            let l = audioInterpolate(x.left, y.left, phase: fraction)
            let r = audioInterpolate(x.right, y.right, phase: fraction)
            if let right {
                left[i] = l
                right[i] = r
            } else {
                left[i] = 0.5 * l + 0.5 * r
            }
            position = min(Double(end), position + step)
        }
        phase = position
        anchored = true
        return RenderResult(wrote: true, missingFrames: 0, drops: drops, requiredEnd: requiredEnd)
    }

    static func selftest() -> Bool {
        let rate = 1000.0
        let ring = AudioFrameRing(capacity: 128)
        for n in 0..<64 {
            ring.append(pts: Double(n) / rate, left: Float(n), right: -Float(n))
        }
        ring.publish(rate: rate, age: 0, newSegment: 0)
        guard let initial = ring.window() else { return false }

        let left = UnsafeMutablePointer<Float>.allocate(capacity: 4)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 4)
        left.initialize(repeating: 0, count: 4)
        right.initialize(repeating: 0, count: 4)
        defer { left.deallocate(); right.deallocate() }
        var primary = AudioRingReader()
        var tee = AudioRingReader()
        let early = primary.render(ring, window: initial, target: -0.010, rate: rate / 2,
                                   frames: 4, left: left, right: right)
        guard !early.wrote, !early.underrun, abs(early.requiredEnd + 0.002) < 1e-9 else { return false }
        let ready = primary.render(ring, window: initial, target: 0.002, rate: rate,
                                   frames: 4, left: left, right: right)
        guard ready.wrote, !ready.underrun, ready.drops == 2, left[0] == 2, right[3] == -5
        else { return false }
        let catchUp = primary.render(ring, window: initial, target: 0.040, rate: rate,
                                     frames: 4, left: left, right: right)
        guard catchUp.wrote, !catchUp.underrun, catchUp.drops == 34, left[0] == 40 else { return false }
        let independent = tee.render(ring, window: initial, target: 0.001, rate: rate,
                                     frames: 4, left: left, right: right)
        guard independent.wrote, !independent.underrun, left[0] == 1 else { return false }
        let dry = primary.render(ring, window: initial, target: 0.100, rate: rate,
                                 frames: 4, left: left, right: right)
        guard !dry.wrote, dry.missingFrames == 4 else { return false }

        var partialReader = AudioRingReader()
        _ = partialReader.render(ring, window: initial, target: 0.061, rate: rate,
                                 frames: 2, left: left, right: right)
        let partial = partialReader.render(ring, window: initial, target: 0.060, rate: rate / 2,
                                           frames: 4, left: left, right: right)
        guard partial.wrote, partial.missingFrames == 3,
              abs(partial.requiredEnd - 0.071) < 0.00001 else { return false }

        for n in 0..<4 {
            ring.append(pts: 0.050 + Double(n) / rate, left: Float(n + 100), right: 0)
        }
        ring.publish(rate: rate, age: 0, newSegment: 64)
        guard let resumed = ring.window() else { return false }
        let recovered = primary.render(ring, window: resumed, target: 0.050, rate: rate,
                                       frames: 4, left: left, right: right)
        return recovered.wrote && !recovered.underrun && left[0] == 100 && left[3] == 103
    }
}
