// Owner: Sol. Replace this whole file.
import Foundation
final class Presenter: @unchecked Sendable {
    init(_ c: Config, shown: @escaping (Picture, Double?) -> Void) throws { throw PlayerError.notImplemented("Presenter (Sol)") }
    func invalidate(_ epoch: UInt64) {}
    func submit(_ p: Picture) {}
    func apply(_ a: Action) {}
    var measuredRefresh: Double { 0 }
    func stop() {}
}
