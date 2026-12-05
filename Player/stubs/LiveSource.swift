// Owner: Sonnet. Replace this whole file.
import Foundation
final class LiveSource: Source, @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("LiveSource (Sonnet)") }
    func start(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws {}
    func stop() {}
    var description: String { "live" }
}
