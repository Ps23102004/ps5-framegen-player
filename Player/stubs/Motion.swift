// Owner: Opus. Replace this whole file.
import Foundation
final class Motion: @unchecked Sendable {
    init(_ c: Config) throws { throw PlayerError.notImplemented("Motion (Opus)") }
    /// Predict one Picture per slot between a (older) and b (newer); each slot is (fraction k/f, due host time).
    func predict(_ a: Frame, _ b: Frame, epoch: UInt64, slots: [(fraction: Double, due: Double)], ready: @escaping (Picture) -> Void) {
        fatalError("not implemented: Opus")
    }
    /// Latest completed verification verdict for the full-step forecast vs c; nil = none yet.
    func verify(_ c: Frame) -> Bool? { nil }
    var lastMotionMs: Double { 0 }
}
