// Owner: Sonnet. CLI, wiring, keys, shutdown.
import AppKit
import AVFoundation
import Foundation

private final class Wire: @unchecked Sendable {
    var pipeline: Pipeline?
    var signals: [DispatchSourceSignal] = []
    var keyMonitor: Any?
    var hud: DispatchSourceTimer?
    var recordAudio: (AVCaptureSession, AnyObject, DispatchQueue)?   // --record's own sound session (kept alive)
}

/// Set by the early C signal handler (installed first thing in main) when SIGINT/SIGTERM arrives while the app is
/// still initializing, before the dispatch signal sources exist; checked at run()'s checkpoints.
private nonisolated(unsafe) var earlySignal: Int32 = 0

@main
struct PlayerMain {
    static func main() {
        do {
            let c = try Config.parse(Array(CommandLine.arguments.dropFirst()))
            if c.help { print(Config.usage); exit(0) }
            HDR.configure(c)
            if let t = c.test { try Tests.run(t, config: c); exit(0) }
            try run(c)
        } catch {
            fputs("error: \(error)\n", stderr)
            if case PlayerError.usage = error { fputs("run with --help for usage\n", stderr) }
            exit(error is PlayerError ? 2 : 1)
        }
    }

    static func run(_ c: Config) throws {
        if c.audioOnly { try runAudioOnly(c) }
        // Early latch for SIGINT/SIGTERM during initialization (here, not in main(): --test runs keep default Ctrl-C). Fable r7 P2.
        for s in [SIGINT, SIGTERM] { signal(s) { earlySignal = $0 } }
        try FileManager.default.createDirectory(atPath: c.out, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let trace = try Trace(path: "\(c.out)/trace-\(f.string(from: Date())).csv")
        let wire = Wire()
        if !c.headless { NSApplication.shared.setActivationPolicy(.regular) }

        let video = try Video(c)
        let motion = try Motion(c)
        let presenter = try Presenter(c) { wire.pipeline?.shown($0, $1) }
        let audio: AudioOut? = c.audio ? try AudioOut(c) : nil
        let stream: StreamOut? = c.syphon ? try StreamOut(c) : nil
        let pipeline = Pipeline(c, video: video, motion: motion, present: presenter, stream: stream, audio: audio, log: trace)
        wire.pipeline = pipeline
        let source: Source = c.source == .live ? try LiveSource(c) : try FileSource(c)

        var stopped = false
        let recorder = c.record.flatMap { InputRecorder(path: $0) }   // before stop(), which closes the file
        func stop(_ code: Int32 = 0) {
            guard !stopped else { return }
            stopped = true
            audio?.stop()   // first: intentional shutdown silence must not count as a dropout (Astra r5)
            source.stop(); recorder?.finish(); pipeline.stop(); presenter.stop(); stream?.stop(); trace.close()
            exit(code)
        }
        for s in [SIGINT, SIGTERM] {
            signal(s, SIG_IGN)
            // Off main, so Ctrl-C still works when main is stuck: clean stop on main, hard exit if it has not finished
            // in 5 s (the app-only display mode reverts on process exit). Fable r7 P2.
            let src = DispatchSource.makeSignalSource(signal: s, queue: .global(qos: .userInteractive))
            src.setEventHandler {
                DispatchQueue.main.async { stop() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    fputs("shutdown did not finish within 5 s of the signal; forcing exit\n", stderr); _exit(130)
                }
            }
            src.resume()
            wire.signals.append(src)
        }
        if earlySignal != 0 { stop() }                     // interrupted during initialization
        if !c.headless {
            wire.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                guard let a = action(for: e) else { return e }
                if case .quit = a { stop() } else { pipeline.apply(a) }
                return nil
            }
        }
        // lead integration: HUD text 4x a second from the pipeline summary; clean exit at end of a non-looping file
        let hud = DispatchSource.makeTimerSource(queue: .main)
        hud.schedule(deadline: .now() + 0.5, repeating: 0.25)
        hud.setEventHandler { presenter.setHUDText(pipeline.hudLine + (audio.map { "\n" + $0.status } ?? "")) }   // round 2: cheap hudLine, not summary
        hud.resume(); wire.hud = hud
        if let ls = source as? LiveSource {
            ls.onFault = { pipeline.sourceFault($0) }   // capture faults reset the pipeline
            // the first buffer was unusable (wrong format/size/HDR): nothing will ever be shown, so exit non-zero with the reason
            ls.onFatal = { msg in DispatchQueue.main.async { fputs("error: capture delivered unsupported video: \(msg)\n", stderr); stop(3) } }
        }
        if let fs = source as? FileSource { fs.onFinished = { DispatchQueue.main.async { stop() } } }
        if source is FileSource, !c.audio { recorder?.noAudio("--audio off") }

        fputs("source: \(source.description)\n", stderr)
        let sink: (Frame) -> Void = { recorder?.append($0); pipeline.ingest($0) }
        let audioSink: (AudioChunk) -> Void = { recorder?.appendAudio($0); pipeline.ingestAudio($0) }
        if let ls = source as? LiveSource {
            // Live capture starts off the main thread: permission prompts and startRunning() can take seconds (or hang), and
            // the main run loop must stay free for Ctrl-C / SIGTERM and key events. `--seconds` is armed only after start
            // succeeded, and only here: FileSource enforces --seconds itself from its playback origin and calls onFinished.
            DispatchQueue(label: "player.source-start", qos: .userInitiated).async {
                do {
                    try ls.start(video: sink, audio: audioSink)
                    // --record with --audio off (sound goes to the separate audio helper): the recorder gets its own sound session.
                    if let recorder, !c.audio {
                        do { wire.recordAudio = try LiveSource.startAudioOnly(c) { recorder.appendAudio($0) } }
                        catch { recorder.noAudio("sound session failed: \(error)") }
                    }
                } catch {
                    DispatchQueue.main.async {
                        fputs("error: \(error)\n", stderr)
                        stop(error is PlayerError ? 2 : 1)
                    }
                    return
                }
                guard c.seconds > 0 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + c.seconds) {
                    if ls.deliveredFrames == 0 {
                        fputs("error: --seconds \(c.seconds) run ended with zero usable frames from the capture card (HDCP off on the PS5? "
                            + "supported format/signal? see the [live] lines above). \(ls.stats)\n", stderr)
                        stop(3)
                    } else { stop() }
                }
            }
        } else {
            // FileSource: start on the main thread, the same thread as stop(), so a quick stop cannot race the startup.
            // Its decoder, audio and emit timer already run on their own threads.
            do { try source.start(video: sink, audio: audioSink) } catch {
                fputs("error: \(error)\n", stderr)
                stop(error is PlayerError ? 2 : 1)
            }
        }

        if c.headless { dispatchMain() }
        NSApp.activate()
        NSApp.run()
    }

    /// --audio-only: card sound -> output device, nothing else. Plays as early as it can (the TV/LG passthrough picture has
    /// no player delay); --audio-trim-ms shifts it. Runs until SIGINT/SIGTERM. Never returns.
    static func runAudioOnly(_ c: Config) throws -> Never {
        let audio = try AudioOut(c)
        audio.setVideoDelay(0)
        let (session, sink, q) = try LiveSource.startAudioOnly(c) { audio.push($0) }
        let status = DispatchSource.makeTimerSource(queue: .main)
        status.schedule(deadline: .now() + 5, repeating: 30)
        status.setEventHandler { fputs("audio only: \(audio.status)\n", stderr) }
        status.resume()
        var signals: [DispatchSourceSignal] = []
        for s in [SIGINT, SIGTERM] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler {
                audio.stop(); session.stopRunning()
                fputs("audio only: stopped\n", stderr)
                withExtendedLifetime((sink, q, signals, status)) {}
                exit(0)
            }
            src.resume(); signals.append(src)
        }
        dispatchMain()
    }

    /// A/Z: audio trim later/earlier by 1 ms (shift: 10 ms). [ ]: warp strength -/+ 0.1.
    static func action(for e: NSEvent) -> Action? {
        if e.keyCode == 53 { return .quit }
        let big = e.modifierFlags.contains(.shift)
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "g": return .toggleGen
        case "1": return .setFactor(1)
        case "2": return .setFactor(2)
        case "4": return .setFactor(4)
        case "[": return .strength(-0.1)
        case "]": return .strength(0.1)
        case "h": return .toggleHUD
        case "s": return .toggleSync
        case "r": return .realOnly
        case "p": return .snapshot
        case "i": return .toggleInterp
        case "b": return .cycleEDR
        case "a": return .audioTrim(big ? 10 : 1)
        case "z": return .audioTrim(big ? -10 : -1)
        default: return nil
        }
    }
}


/// --record (lead, 2026-11-29): the raw capture feed to an HEVC .mov at 50 Mbit/s with the frames' own colour tags
/// (BT.2020/PQ under --hdr pq) plus the card's sound (AAC 256 kbit/s, same host clock), for posting or for offline
/// replay (--source file). Never blocks capture: frames are dropped (and counted) when the encoder is not ready.
/// Closes the file by itself when the disk has under 3 GB free (the Mac's own disk must never fill up).
final class InputRecorder: @unchecked Sendable {
    private let q = DispatchQueue(label: "record", qos: .utility)
    private let url: URL
    private var writer: AVAssetWriter?, input: AVAssetWriterInput?, adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioIn: AVAssetWriterInput?
    private var t0 = Double.nan, written = 0, dropped = 0, failed = false, closing = false, done = false
    private var audioWritten = 0, audioDropped = 0, lastAudio = Double.nan, lastDiskCheck = -Double.infinity
    private var waiters: [() -> Void] = []
    private var wantAudio = true   // false once we know no sound will come (no AAC track is created then)

    init?(path: String) {
        url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try? FileManager.default.removeItem(at: url)
    }

    func append(_ f: Frame) {
        q.async { [self] in
            guard !failed, !closing else { return }
            // Disk guard by time (every 2 s, also when appends fail) and before the file is created (Astra P2).
            if f.pts - lastDiskCheck >= 2 {
                lastDiskCheck = f.pts
                if diskLow() {
                    fputs("record: under 3 GB free on the disk: \(writer == nil ? "not recording" : "closing the file now") (game keeps running)\n", stderr)
                    if writer == nil { failed = true } else { close {} }
                    return
                }
            }
            if writer == nil && !start(f) { failed = true; return }
            if t0.isNaN { t0 = f.pts }
            // No sound at all 10 s into the file = no producer: finish the sound track so the writer never waits on it to
            // interleave and starts refusing video (Astra P1). A gap after sound has started never ends the track (Astra re-check P1).
            if audioIn != nil, lastAudio.isNaN, f.pts - t0 > 10 { finishAudio("no sound in the first 10 s") }
            guard let input, let adaptor, input.isReadyForMoreMediaData else { dropped += 1; return }
            let t = CMTime(seconds: f.pts - t0, preferredTimescale: 60000)
            if adaptor.append(f.image, withPresentationTime: t) { written += 1 } else { dropped += 1 }
        }
    }

    /// No sound will come (--audio off file source, or the sound session failed): video only. Safe from any thread.
    func noAudio(_ why: String) { q.async { [self] in finishAudio(why) } }

    /// On q.
    private func finishAudio(_ why: String) {
        guard wantAudio, !closing else { return }
        wantAudio = false
        audioIn?.markAsFinished(); audioIn = nil
        fputs("record: \(why): video only\n", stderr)
    }

    private func diskLow() -> Bool {
        let free = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return (free ?? .max) < 3_000_000_000
    }

    /// The card's sound (PCM from the capture session), retimed to the video's zero; sound before the first frame is skipped.
    func appendAudio(_ a: AudioChunk) {
        q.async { [self] in
            guard !failed, !closing, let audioIn, !t0.isNaN, a.pts >= t0 else { return }
            lastAudio = a.pts
            guard audioIn.isReadyForMoreMediaData else { audioDropped += 1; return }
            // Keep the buffer's own per-sample durations; only move its start to the video's zero (Astra P1).
            var n: CMItemCount = 0
            guard CMSampleBufferGetSampleTimingInfoArray(a.sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &n) == noErr, n > 0
            else { audioDropped += 1; return }
            var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: n)
            guard CMSampleBufferGetSampleTimingInfoArray(a.sample, entryCount: n, arrayToFill: &timing, entriesNeededOut: &n) == noErr
            else { audioDropped += 1; return }
            let first = timing[0].presentationTimeStamp, start = CMTime(seconds: a.pts - t0, preferredTimescale: 48000)
            for i in timing.indices {
                timing[i].presentationTimeStamp = start + (timing[i].presentationTimeStamp - first)
                timing[i].decodeTimeStamp = .invalid
            }
            var out: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: a.sample, sampleTimingEntryCount: n,
                                                        sampleTimingArray: &timing, sampleBufferOut: &out) == noErr,
                  let out, audioIn.append(out) else { audioDropped += 1; return }
            audioWritten += 1
        }
    }

    private func start(_ f: Frame) -> Bool {
        let w = CVPixelBufferGetWidth(f.image), h = CVPixelBufferGetHeight(f.image)
        let pq = HDR.mode == .pq || HDR.transfer(f.image, f.format) & 3 == 1
        let color: [String: Any] = pq
            ? [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
            : [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                       AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 50_000_000, AVVideoExpectedSourceFrameRateKey: 60],
                                       AVVideoColorPropertiesKey: color]
        guard let wr = try? AVAssetWriter(outputURL: url, fileType: .mov) else { fputs("record: cannot create \(url.path)\n", stderr); return false }
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        inp.expectsMediaDataInRealTime = true
        guard wr.canAdd(inp) else { fputs("record: writer refuses HEVC \(w)x\(h)\n", stderr); return false }
        wr.add(inp)
        let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                                                                      AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000])
        ai.expectsMediaDataInRealTime = true
        if wantAudio {
            if wr.canAdd(ai) { wr.add(ai); audioIn = ai } else { fputs("record: writer refuses AAC audio; video only\n", stderr) }
        }
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp, sourcePixelBufferAttributes: nil)
        guard wr.startWriting() else { fputs("record: \(wr.error?.localizedDescription ?? "start failed")\n", stderr); return false }
        wr.startSession(atSourceTime: .zero)
        writer = wr; input = inp
        fputs("record: writing \(w)x\(h) HEVC \(pq ? "BT.2020 PQ" : "BT.709") to \(url.path)\n", stderr)
        return true
    }

    /// Called from stop() on main; waits up to 5 s for the file to close.
    func finish() {
        let done = DispatchSemaphore(value: 0)
        q.async { [self] in close { done.signal() } }
        _ = done.wait(timeout: .now() + 5)
    }

    /// On q. Closes the file once; later frames and sound are ignored. Every caller's `then` runs when the file is
    /// really closed, so quitting during a disk-guard close still waits for it (Astra P1).
    private func close(_ then: @escaping () -> Void) {
        guard let writer, let input, !done else { then(); return }
        waiters.append(then)
        guard !closing else { return }
        closing = true
        input.markAsFinished(); audioIn?.markAsFinished()
        writer.finishWriting { [self] in
            q.async { [self] in
                done = true
                fputs("record: closed \(url.path): \(written) frames written, \(dropped) dropped, sound \(audioWritten) chunks "
                    + "(\(audioDropped) dropped), status \(writer.status.rawValue)\(writer.error.map { " \($0)" } ?? "")\n", stderr)
                let w = waiters; waiters.removeAll()
                for f in w { f() }
            }
        }
    }
}
