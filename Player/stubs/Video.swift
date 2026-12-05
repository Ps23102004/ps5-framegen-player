// Owner: Sol. Replace this whole file.
import Foundation
final class Video: @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("Video (Sol)") }
    /// done(real picture, mean abs luma difference vs previous delivered frame at low res, 0..255)
    func prepare(_ f: Frame, done: @escaping (Picture, Double) -> Void) { fatalError("not implemented: Sol") }
}
