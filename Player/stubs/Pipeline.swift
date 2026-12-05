// Owner: Opus. Replace this whole file.
import Foundation
final class Pipeline: @unchecked Sendable {
    init(_ c: Config, video: Video, motion: Motion, present: Presenter, stream: StreamOut?, audio: AudioOut?, log: Trace) {
        fatalError("not implemented: Opus")
    }
    func ingest(_ f: Frame) {}
    func ingestAudio(_ a: AudioChunk) {}
    func apply(_ a: Action) {}
    func stop() {}
    /// Presenter's `shown` callback target (Main forwards it here): picture and OS presentedTime (host s) or nil.
    /// The Pipeline releases/consumes the picture's lease here as needed.
    func shown(_ p: Picture, _ presented: Double?) {}
}
