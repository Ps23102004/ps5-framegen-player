// Build: xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 research/probes/capture_probe.swift -o research/probes/capture_probe
// CSV goes to stdout by default. --csv writes a new file. Progress and the report go to stderr.
// --seconds budgets the open periods and the 5 s gaps. Session startup and teardown add overhead.
import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import QuartzCore

private let deviceName = "Elgato 4K S"
private let closedGap = 5.0
private let gridPeriod = 1001.0 / 60_000.0

private struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Options {
    var seconds = 600.0
    var cycles = 5
    var video = true
    var audio = true
    var csv: String?

    var openSeconds: Double { (seconds - Double(cycles - 1) * closedGap) / Double(cycles) }

    init(_ arguments: [String]) throws {
        guard arguments.count.isMultiple(of: 2) else { throw ProbeError("Expected a value for every flag") }
        for index in stride(from: 0, to: arguments.count, by: 2) {
            let option = arguments[index]
            let value = arguments[index + 1]
            switch option {
            case "--seconds":
                guard let seconds = Double(value), seconds.isFinite, seconds > 0 else {
                    throw ProbeError("--seconds requires a finite positive number")
                }
                self.seconds = seconds
            case "--cycles":
                guard let cycles = Int(value), cycles > 0 else { throw ProbeError("--cycles requires a positive integer") }
                self.cycles = cycles
            case "--video", "--audio":
                guard value == "0" || value == "1" else { throw ProbeError("\(option) requires 1 or 0") }
                if option == "--video" { video = value == "1" } else { audio = value == "1" }
            case "--csv":
                guard !value.isEmpty else { throw ProbeError("--csv requires a path") }
                csv = value
            default:
                throw ProbeError("Unknown flag \(option)")
            }
        }
        guard video || audio else { throw ProbeError("Enable video, audio, or both") }
        guard openSeconds > 0 else { throw ProbeError("--seconds must leave time for capture after the 5 s gaps") }
    }
}

private func report(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func fourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
    if bytes.allSatisfy({ (32..<127).contains($0) }) {
        return String(decoding: bytes, as: UTF8.self)
    }
    return String(format: "0x%08X", code)
}

private func decimal(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "n/a" }
    return String(format: "%.3f", value)
}

private func csvNumber(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "" }
    return String(value)
}

private func durationText(_ time: CMTime) -> String {
    time.isNumeric ? "\(time.value)/\(time.timescale)" : "n/a"
}

private final class CSVLog {
    enum Field: String, CaseIterable {
        case event, arrival_s, width, height, fourcc, max_fps, min_duration_s, max_duration_s
        case luma_mad, cadence, grid_elapsed_s, grid_phase_ms, audio_frames, audio_gap, audio_interval_s
    }

    private let file: FileHandle
    private let closesFile: Bool
    private let queue = DispatchQueue(label: "capture-probe.csv", qos: .utility)
    private var pending = Data()
    private var error: Error?

    init(path: String?) throws {
        if let path {
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
            guard descriptor >= 0 else {
                throw ProbeError("Cannot create \(path): \(String(cString: strerror(errno)))")
            }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            closesFile = true
        } else {
            file = .standardOutput
            closesFile = false
        }
        let header = ["kind", "cycle", "host_s"] + Field.allCases.map(\.rawValue)
        pending.append(contentsOf: (header.joined(separator: ",") + "\n").utf8)
    }

    func row(_ kind: String, cycle: Int, host: Double?, _ fields: [Field: String], message: String? = nil) {
        queue.async {
            if let message { report(message) }
            guard self.error == nil else { return }
            let values = [kind, String(cycle), csvNumber(host)] + Field.allCases.map { fields[$0] ?? "" }
            let escaped = values.map { value in
                value.contains(",") || value.contains("\"") ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
            }
            self.pending.append(contentsOf: (escaped.joined(separator: ",") + "\n").utf8)
            if self.pending.count >= 64 * 1024 { self.flush() }
        }
    }

    private func flush() {
        do { try file.write(contentsOf: pending) } catch { self.error = error }
        pending.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        try queue.sync {
            if error == nil { flush() }
            if closesFile { try file.close() }
            if let error { throw error }
        }
    }
}

private struct VideoFormat: Equatable {
    let width: Int
    let height: Int
    let code: FourCharCode

    init(_ description: CMFormatDescription) {
        let size = CMVideoFormatDescriptionGetDimensions(description)
        width = Int(size.width)
        height = Int(size.height)
        code = CMFormatDescriptionGetMediaSubType(description)
    }

    init(_ buffer: CVPixelBuffer) {
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
        code = CVPixelBufferGetPixelFormatType(buffer)
    }

    var fields: [CSVLog.Field: String] {
        [.width: String(width), .height: String(height), .fourcc: fourCC(code)]
    }

    var text: String { "\(width)x\(height) \(fourCC(code))" }
}

private struct ActiveFormat: Equatable {
    let format: AVCaptureDevice.Format
    let minDuration: CMTime
    let maxDuration: CMTime

    var video: VideoFormat { VideoFormat(format.formatDescription) }
    var maxFPS: Double? { format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.format == rhs.format
            && CMTimeCompare(lhs.minDuration, rhs.minDuration) == 0
            && CMTimeCompare(lhs.maxDuration, rhs.maxDuration) == 0
    }
}

private final class FormatMonitor {
    private let device: AVCaptureDevice
    private let log: CSVLog
    private let lock = NSLock()
    private var observations: [NSKeyValueObservation] = []
    private var cycle = 1
    private var baseline: ActiveFormat?
    private var previous: ActiveFormat?
    private var changes = 0

    init(device: AVCaptureDevice, log: CSVLog) {
        self.device = device
        self.log = log
        sample("before")
        // The AVFoundation SDK documents KVO for these properties. Use the notified
        // value when available so a quickly reversed change can still be recorded.
        observations = [
            device.observe(\.activeFormat, options: [.new]) { [weak self] _, change in
                self?.sample("observe_format", format: change.newValue)
            },
            device.observe(\.activeVideoMinFrameDuration, options: [.new]) { [weak self] _, change in
                self?.sample("observe_min_duration", minDuration: change.newValue)
            },
            device.observe(\.activeVideoMaxFrameDuration, options: [.new]) { [weak self] _, change in
                self?.sample("observe_max_duration", maxDuration: change.newValue)
            }
        ]
    }

    func begin(cycle: Int) {
        lock.withLock { self.cycle = cycle }
        if cycle != 1 { sample("before") }
    }

    func sample(_ stage: String, format: AVCaptureDevice.Format? = nil,
                minDuration: CMTime? = nil, maxDuration: CMTime? = nil) {
        let now = CACurrentMediaTime()
        let state = ActiveFormat(format: format ?? device.activeFormat,
                                 minDuration: minDuration ?? device.activeVideoMinFrameDuration,
                                 maxDuration: maxDuration ?? device.activeVideoMaxFrameDuration)
        lock.withLock {
            if baseline == nil { baseline = state }
            let changed = state != previous && state != baseline
            let restored = state != previous && state == baseline && previous != nil
            if changed { changes += 1 }
            previous = state
            let event = changed ? "FORMAT CHANGE" : restored ? "returned_to_baseline" : stage
            var fields = state.video.fields
            fields[.event] = event
            let maxFPS = state.maxFPS
            fields[.max_fps] = csvNumber(maxFPS)
            fields[.min_duration_s] = csvNumber(state.minDuration.seconds)
            fields[.max_duration_s] = csvNumber(state.maxDuration.seconds)
            let message = "Active cycle \(cycle) \(stage) host=\(now): \(state.video.text), max \(decimal(maxFPS)) fps, "
                + "min/max duration \(durationText(state.minDuration)) to \(durationText(state.maxDuration)) s"
                + (changed || restored ? " [\(event)]" : "")
            log.row("active", cycle: cycle, host: now, fields, message: message)
        }
    }

    func finish() -> Int {
        observations.forEach { $0.invalidate() }
        return lock.withLock { changes }
    }
}

private func hostTimestamp(_ pts: CMTime, session: AVCaptureSession?) -> Double? {
    // AVCaptureSession.h documents that capture output PTS uses this clock.
    guard pts.isNumeric, let clock = session?.synchronizationClock else { return nil }
    let seconds = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()).seconds
    return seconds.isFinite ? seconds : nil
}

private struct LumaSampler {
    private var previous: [UInt8] = []

    mutating func reset() { previous.removeAll(keepingCapacity: true) }

    mutating func difference(_ buffer: CVPixelBuffer, format: VideoFormat) -> Double? {
        let step: Int
        let offset: Int
        switch format.code {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8Planar, kCVPixelFormatType_420YpCbCr8PlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_OneComponent8:
            (step, offset) = (1, 0)
        case kCVPixelFormatType_422YpCbCr8:
            (step, offset) = (2, 1)
        case kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8FullRange:
            (step, offset) = (2, 0)
        default:
            reset()
            return nil
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            reset()
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let address = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
        let strideBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        guard let address, format.width > 0, format.height > 0 else {
            reset()
            return nil
        }
        let count = ((format.width + 3) / 4) * ((format.height + 31) / 32)
        let comparable = previous.count == count
        if !comparable { previous = [UInt8](repeating: 0, count: count) }
        let base = address.assumingMemoryBound(to: UInt8.self)
        var index = 0
        var sum = 0
        for y in stride(from: 0, to: format.height, by: 32) {
            let row = base + y * strideBytes + offset
            for x in stride(from: 0, to: format.width, by: 4) {
                let value = row[x * step]
                sum += abs(Int(value) - Int(previous[index]))
                previous[index] = value
                index += 1
            }
        }
        // A negative value marks the first readable frame after a reset.
        return comparable ? Double(sum) / Double(count) : -1
    }
}

private final class VideoRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "capture-probe.video")
    let log: CSVLog
    weak var session: AVCaptureSession?
    var cycle = 0
    private var sampler = LumaSampler()
    private var baseline: VideoFormat?
    private var previousFormat: VideoFormat?
    private var firstPTS: Double?
    private var lastPTS: Double?
    private var firstInCycle: Double?
    private var lastInCycle: Double?
    private var framesInCycle = 0
    private var newInCycle = 0
    private var openSpan = 0.0
    private var openIntervals = 0
    private var openNew = 0
    private var gridOrigin: Double?
    private var minPhase = Double.infinity
    private var maxPhase = -Double.infinity
    private var lastPhase: Double?
    private(set) var frames = 0
    private(set) var newFrames = 0
    private(set) var duplicates = 0
    private(set) var unknown = 0
    private(set) var timingErrors = 0
    private(set) var formatErrors = 0
    private(set) var formatChanges = 0
    private(set) var jitter: [Double] = []
    private(set) var incompleteCycles = 0

    init(log: CSVLog) { self.log = log }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = CACurrentMediaTime()
        let host = hostTimestamp(CMSampleBufferGetPresentationTimeStamp(sample), session: session)
        frames += 1
        framesInCycle += 1
        if let host, lastPTS.map({ host > $0 }) ?? true {
            if firstPTS == nil { firstPTS = host }
            if firstInCycle == nil { firstInCycle = host }
            lastPTS = host
            lastInCycle = host
            jitter.append((arrival - host) * 1000)
        } else {
            timingErrors += 1
        }

        let buffer = CMSampleBufferGetImageBuffer(sample)
        let format = buffer.map(VideoFormat.init) ?? CMSampleBufferGetFormatDescription(sample).map(VideoFormat.init)
        var fields = format?.fields ?? [:]
        var message: String?
        fields[.arrival_s] = String(arrival)
        if let format {
            if baseline == nil { baseline = format }
            if format != previousFormat {
                sampler.reset()
                if format != baseline {
                    formatChanges += 1
                    fields[.event] = "DELIVERED FORMAT CHANGE"
                    message = "DELIVERED FORMAT CHANGE cycle \(cycle) host=\(host ?? arrival): \(format.text)"
                } else if previousFormat != nil {
                    fields[.event] = "returned_to_baseline"
                }
            }
            previousFormat = format
        } else {
            formatErrors += 1
        }
        if let format, let buffer, let difference = sampler.difference(buffer, format: format) {
            if difference >= 0 { fields[.luma_mad] = String(difference) }
            if difference == 0 {
                duplicates += 1
                fields[.cadence] = "dup"
            } else {
                newFrames += 1
                newInCycle += 1
                fields[.cadence] = difference < 0 ? "new_seed" : "new"
                if let host {
                    if gridOrigin == nil { gridOrigin = host }
                    let elapsed = host - (gridOrigin ?? host)
                    let phase = (elapsed - (elapsed / gridPeriod).rounded() * gridPeriod) * 1000
                    minPhase = min(minPhase, phase)
                    maxPhase = max(maxPhase, phase)
                    lastPhase = phase
                    fields[.grid_elapsed_s] = String(elapsed)
                    fields[.grid_phase_ms] = String(phase)
                }
            }
        } else {
            sampler.reset()
            unknown += 1
            fields[.cadence] = "unknown"
        }
        log.row("video", cycle: cycle, host: host, fields, message: message)
    }

    func closeCycle() {
        queue.sync {
            if let firstInCycle, let lastInCycle, lastInCycle > firstInCycle {
                openSpan += lastInCycle - firstInCycle
                openIntervals += framesInCycle - 1
                openNew += max(0, newInCycle - 1)
            } else {
                incompleteCycles += 1
            }
            firstInCycle = nil
            lastInCycle = nil
            framesInCycle = 0
            newInCycle = 0
            sampler.reset()
        }
    }

    func printRates() {
        let span = (lastPTS ?? 0) - (firstPTS ?? 0)
        let wholeRate = timingErrors == 0 && span > 0 ? Double(frames) / span : nil
        let wholeDistinct = wholeRate != nil && unknown == 0 ? Double(newFrames) / span : nil
        let openRate = timingErrors == 0 && openSpan > 0 ? Double(openIntervals) / openSpan : nil
        let openDistinct = openRate != nil && unknown == 0 ? Double(openNew) / openSpan : nil
        report("Whole-run delivered fps (frames / first-to-last PTS span, including gaps): \(decimal(wholeRate))")
        report("Whole-run distinct fps (same PTS span): \(decimal(wholeDistinct))")
        report("Open-cycle delivered fps (pooled frame intervals): \(decimal(openRate))")
        report("Open-cycle distinct fps (new transitions / pooled open PTS span): \(decimal(openDistinct))")
        report("Cadence: new=\(newFrames) (includes seeds), dup=\(duplicates), unknown=\(unknown)")
        report("59.94 Hz grid phase (nearest grid point, ms): first=\(decimal(gridOrigin.map { _ in 0 })), "
               + "last=\(decimal(lastPhase)), min=\(decimal(minPhase)), max=\(decimal(maxPhase))")
    }
}

private final class AudioRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "capture-probe.audio")
    let log: CSVLog
    weak var session: AVCaptureSession?
    var cycle = 0
    private var previous: (host: Double, duration: Double)?
    private var buffersInCycle = 0
    private(set) var buffers = 0
    private(set) var gaps = 0
    private(set) var timingErrors = 0
    private(set) var jitter: [Double] = []
    private(set) var incompleteCycles = 0

    init(log: CSVLog) { self.log = log }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = CACurrentMediaTime()
        let host = hostTimestamp(CMSampleBufferGetPresentationTimeStamp(sample), session: session)
        let frames = CMSampleBufferGetNumSamples(sample)
        let rate = CMSampleBufferGetFormatDescription(sample)
            .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate }
        let duration = rate.map { Double(frames) / $0 } ?? CMSampleBufferGetDuration(sample).seconds
        buffers += 1
        buffersInCycle += 1
        var fields: [CSVLog.Field: String] = [.arrival_s: String(arrival), .audio_frames: String(frames)]
        if let host, duration.isFinite, duration > 0, previous.map({ host > $0.host }) ?? true {
            if let previous {
                let interval = host - previous.host
                let gap = interval > 1.5 * previous.duration
                fields[.audio_interval_s] = String(interval)
                fields[.audio_gap] = gap ? "1" : "0"
                if gap { gaps += 1 }
            }
            previous = (host, duration)
            jitter.append((arrival - host) * 1000)
        } else {
            timingErrors += 1
            previous = nil
        }
        log.row("audio", cycle: cycle, host: host, fields)
    }

    func closeCycle() {
        queue.sync {
            if buffersInCycle < 2 { incompleteCycles += 1 }
            previous = nil
            buffersInCycle = 0
        }
    }
}

private func printJitter(_ label: String, _ samples: [Double]) {
    let sorted = samples.sorted()
    func percentile(_ p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        return sorted[max(0, Int(ceil(Double(sorted.count) * p)) - 1)]
    }
    let p50 = decimal(percentile(0.50))
    let p99 = decimal(percentile(0.99))
    report("\(label) jitter (arrival − host PTS, ms): p50=\(p50), p99=\(p99), max=\(decimal(sorted.last))")
}

private func findDevice(_ media: AVMediaType, types: [AVCaptureDevice.DeviceType]) -> AVCaptureDevice? {
    AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: media, position: .unspecified)
        .devices.first { $0.localizedName.localizedCaseInsensitiveContains(deviceName) }
}

private func attach(_ device: AVCaptureDevice, to session: AVCaptureSession,
                    output: AVCaptureOutput, media: AVMediaType) throws {
    let alreadyAdded = session.inputs.contains {
        ($0 as? AVCaptureDeviceInput)?.device.uniqueID == device.uniqueID
    }
    let newInput = alreadyAdded ? nil : try AVCaptureDeviceInput(device: device)
    if let newInput {
        guard session.canAddInput(newInput) else { throw ProbeError("Cannot add \(media.rawValue) input") }
        session.addInput(newInput)
    }
    guard session.canAddOutput(output) else {
        if let newInput { session.removeInput(newInput) }
        throw ProbeError("Cannot add \(media.rawValue) output")
    }
    session.addOutput(output)
}

private func waitUntil(_ deadline: Double) {
    let remaining = deadline - CACurrentMediaTime()
    guard remaining > 0 else { return }
    // Keep the main run loop available to deliver system notifications during capture and gaps.
    let date = Date(timeIntervalSinceNow: remaining)
    let timer = Timer(fire: date, interval: 0, repeats: false) { _ in }
    RunLoop.current.add(timer, forMode: .default)
    RunLoop.current.run(until: date)
    timer.invalidate()
}

private func runCycle(_ cycle: Int, seconds: Double, monitor: FormatMonitor?,
                      video: (AVCaptureDevice?, VideoRecorder)?, audio: (AVCaptureDevice?, AudioRecorder)?) -> Bool {
    let session = AVCaptureSession()
    let videoOutput = AVCaptureVideoDataOutput()
    let audioOutput = AVCaptureAudioDataOutput()
    session.beginConfiguration()
    if let (device, recorder) = video, let device {
        // AVCaptureVideoDataOutput.h defines an empty dictionary as device-native.
        videoOutput.videoSettings = [:]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        do {
            try attach(device, to: session, output: videoOutput, media: .video)
            recorder.cycle = cycle
            recorder.session = session
            videoOutput.setSampleBufferDelegate(recorder, queue: recorder.queue)
        } catch {
            report("Cycle \(cycle) video setup: \(error.localizedDescription)")
        }
    }
    if let (device, recorder) = audio, let device {
        do {
            try attach(device, to: session, output: audioOutput, media: .audio)
            recorder.cycle = cycle
            recorder.session = session
            audioOutput.setSampleBufferDelegate(recorder, queue: recorder.queue)
        } catch {
            report("Cycle \(cycle) audio setup: \(error.localizedDescription)")
        }
    }
    session.commitConfiguration()
    defer {
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        audioOutput.setSampleBufferDelegate(nil, queue: nil)
        video?.1.closeCycle()
        audio?.1.closeCycle()
    }
    guard !session.outputs.isEmpty else { return false }

    session.startRunning()
    guard session.isRunning else {
        report("Cycle \(cycle): capture session failed to start")
        return false
    }
    defer { session.stopRunning() }
    let started = CACurrentMediaTime()
    let deadline = started + seconds
    monitor?.sample("during")
    var nextSample = started + 1
    while nextSample < deadline {
        waitUntil(nextSample)
        monitor?.sample("during")
        nextSample += 1
    }
    waitUntil(deadline)
    let finishedRunning = session.isRunning
    if !finishedRunning { report("Cycle \(cycle): capture session stopped early") }
    return finishedRunning
}

private func verdict(_ label: String, _ failures: [String], success: String) {
    let status = failures.isEmpty ? "PASS (\(success))" : "FAIL (\(failures.joined(separator: ", ")))"
    report("\(label) VERDICT: \(status)")
}

private func run(_ options: Options) throws -> Int32 {
    let videoDevice = findDevice(.video, types: [.external])
    let audioDevice = options.audio
        ? findDevice(.audio, types: [.microphone, .external])
            ?? videoDevice?.linkedDevices.first { $0.hasMediaType(.audio) }
        : nil
    guard videoDevice != nil || audioDevice != nil else {
        print("\(deviceName) not found")
        return 0
    }

    let log = try CSVLog(path: options.csv)
    let video = VideoRecorder(log: log)
    let audio = AudioRecorder(log: log)
    let monitor = videoDevice.map { FormatMonitor(device: $0, log: log) }
    let mainDisplay = CGDisplayCopyDisplayMode(CGMainDisplayID())
    let cgRefresh = mainDisplay?.refreshRate
    let appKitRefresh = NSScreen.main.map { Double($0.maximumFramesPerSecond) }
    var sessionFailures = 0
    for cycle in 1...options.cycles {
        monitor?.begin(cycle: cycle)
        let ran = autoreleasepool {
            runCycle(cycle, seconds: options.openSeconds, monitor: monitor,
                     video: options.video ? (videoDevice, video) : nil,
                     audio: options.audio ? (audioDevice, audio) : nil)
        }
        if !ran { sessionFailures += 1 }
        monitor?.sample("after")
        if cycle < options.cycles { waitUntil(CACurrentMediaTime() + closedGap) }
    }
    let activeChanges = monitor?.finish()
    try log.finish()

    report("Active format-change events: \(activeChanges.map(String.init) ?? "n/a")")
    report("Delivered format-change events: \(video.formatChanges)")
    video.printRates()
    report("Main display refresh (Core Graphics): \(decimal(cgRefresh)) Hz (0 means unspecified)")
    report("Main screen maximum refresh (AppKit): \(decimal(appKitRefresh)) Hz")
    printJitter("Video", video.jitter)
    printJitter("Audio", audio.jitter)
    report("Audio gaps: \(audio.gaps) across \(audio.buffers) buffers")

    var videoFailures: [String] = []
    if !options.video { videoFailures.append("video disabled") }
    if videoDevice == nil { videoFailures.append("Elgato video device unavailable") }
    if let activeChanges, activeChanges > 0 { videoFailures.append("\(activeChanges) active format changes") }
    if video.formatChanges > 0 { videoFailures.append("\(video.formatChanges) delivered format changes") }
    if video.incompleteCycles > 0 { videoFailures.append("\(video.incompleteCycles) cycles without two timed frames") }
    if video.timingErrors > 0 { videoFailures.append("\(video.timingErrors) invalid or nonmonotonic PTS") }
    if video.formatErrors > 0 { videoFailures.append("\(video.formatErrors) missing delivered formats") }
    if options.video && sessionFailures > 0 { videoFailures.append("\(sessionFailures) unsuccessful sessions") }

    var audioFailures: [String] = []
    if !options.audio { audioFailures.append("audio disabled") }
    if options.audio && audioDevice == nil { audioFailures.append("Elgato audio device unavailable") }
    if audio.gaps > 0 { audioFailures.append("\(audio.gaps) audio gaps") }
    if audio.incompleteCycles > 0 { audioFailures.append("\(audio.incompleteCycles) cycles without two buffers") }
    if audio.timingErrors > 0 { audioFailures.append("\(audio.timingErrors) invalid audio timestamps or durations") }
    if options.audio && sessionFailures > 0 { audioFailures.append("\(sessionFailures) unsuccessful sessions") }

    report("OBS dropped frames and helper underruns are checked separately in OBS stats and the helper's own counters.")
    verdict("VIDEO", videoFailures, success: "active and delivered formats held")
    verdict("AUDIO", audioFailures, success: "no gaps between consecutive buffers within cycles")
    let failed = (options.video && !videoFailures.isEmpty) || (options.audio && !audioFailures.isEmpty)
        || (activeChanges ?? 0) > 0
    return failed ? 1 : 0
}

let arguments = Array(CommandLine.arguments.dropFirst())
let usage = "Usage: capture_probe [--seconds N] [--cycles K] [--video 1|0] [--audio 1|0] [--csv path]"
do {
    let options = try Options(arguments)
    exit(try run(options))
} catch {
    report(error.localizedDescription)
    report(usage)
    exit(2)
}
