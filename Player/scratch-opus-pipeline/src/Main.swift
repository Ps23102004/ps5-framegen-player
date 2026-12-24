// Owner: Sonnet. CLI, wiring, keys, shutdown.
import AppKit
import Foundation

private final class Wire: @unchecked Sendable {
    var pipeline: Pipeline?
    var signals: [DispatchSourceSignal] = []
    var keyMonitor: Any?
    var hud: DispatchSourceTimer?
}

@main
struct PlayerMain {
    static func main() {
        do {
            let c = try Config.parse(Array(CommandLine.arguments.dropFirst()))
            if c.help { print(Config.usage); exit(0) }
            if let t = c.test { try Tests.run(t, config: c); exit(0) }
            try run(c)
        } catch {
            fputs("error: \(error)\n", stderr)
            if case PlayerError.usage = error { fputs("run with --help for usage\n", stderr) }
            exit(error is PlayerError ? 2 : 1)
        }
    }

    static func run(_ c: Config) throws {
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
        func stop(_ code: Int32 = 0) {
            guard !stopped else { return }
            stopped = true
            audio?.stop()   // first: intentional shutdown silence must not count as a dropout (Astra r5)
            source.stop(); pipeline.stop(); presenter.stop(); stream?.stop(); trace.close()
            exit(code)
        }
        for s in [SIGINT, SIGTERM] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { stop() }
            src.resume()
            wire.signals.append(src)
        }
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

        fputs("source: \(source.description)\n", stderr)
        let sink: (Frame) -> Void = { pipeline.ingest($0) }
        let audioSink: (AudioChunk) -> Void = { pipeline.ingestAudio($0) }
        if let ls = source as? LiveSource {
            // Live capture starts off the main thread: permission prompts and startRunning() can take seconds (or hang), and
            // the main run loop must stay free for Ctrl-C / SIGTERM and key events. `--seconds` is armed only after start
            // succeeded, and only here: FileSource enforces --seconds itself from its playback origin and calls onFinished.
            DispatchQueue(label: "player.source-start", qos: .userInitiated).async {
                do {
                    try ls.start(video: sink, audio: audioSink)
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
        case "a": return .audioTrim(big ? 10 : 1)
        case "z": return .audioTrim(big ? -10 : -1)
        default: return nil
        }
    }
}
