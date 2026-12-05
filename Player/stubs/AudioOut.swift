// Owner: Sol. Replace this whole file.
import Foundation
final class AudioOut: @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("AudioOut (Sol)") }
    func push(_ a: AudioChunk) {}
    func setVideoDelay(_ seconds: Double) {}
    func trim(_ seconds: Double) {}
    var underruns: Int { 0 }
    var dryMs: Double { 0 }
    var dryNow: Bool { false }
    var teeDryMs: Double { 0 }
    func stop() {}
}
