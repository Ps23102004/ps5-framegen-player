// Owner: Sonnet. Replace this whole file.
import Foundation
final class FileSource: Source, @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("FileSource (Sonnet)") }
    func start(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws {}
    func stop() {}
    var description: String { "file" }
}
