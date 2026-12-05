// Owner: Sonnet. CLI, wiring, keys, shutdown.
import AppKit
import Foundation

private final class Wire: @unchecked Sendable {
    var pipeline: Pipeline?
    var signals: [DispatchSourceSignal] = []
    var keyMonitor: Any?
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
        func stop() {
            guard !stopped else { return }
            stopped = true
            source.stop(); pipeline.stop(); presenter.stop(); audio?.stop(); stream?.stop(); trace.close()
            exit(0)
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
        if c.seconds > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + c.seconds) { stop() } }

        fputs("source: \(source.description)\n", stderr)
        try source.start(video: { pipeline.ingest($0) }, audio: { pipeline.ingestAudio($0) })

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
