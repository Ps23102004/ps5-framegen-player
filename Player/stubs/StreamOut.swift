// Owner: Sonnet. Replace this whole file (Syphon server: PS5 Capture).
import Foundation
final class StreamOut: @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("StreamOut (Sonnet)") }
    func publish(_ p: Picture) {}
    func stop() {}
}
