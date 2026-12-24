// CSV trace. record() appends to a preallocated ring under a tiny lock (never blocks on disk);
// a background timer drains to the file. A full ring drops new events and counts them.
import Foundation

final class Trace: @unchecked Sendable {
    private let cap = 1 << 16
    private let lock = NSLock()
    private var ring: [Event]
    private var head = 0, count = 0, dropped = 0
    private let file: UnsafeMutablePointer<FILE>
    private let q = DispatchQueue(label: "trace.drain", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var closed = false

    init(path: String) throws {
        guard let f = fopen(path, "w") else { throw PlayerError.io("cannot open trace file \(path): \(String(cString: strerror(errno)))") }
        file = f
        ring = Array(repeating: Event(), count: cap)
        fputs(Event.csvHeader + "\n", f)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.drain() }
        t.resume()
        timer = t
    }

    func record(_ e: Event) {
        lock.lock()
        if count == cap { dropped += 1 } else { ring[(head + count) & (cap - 1)] = e; count += 1 }
        lock.unlock()
    }

    private func drain() {
        lock.lock()
        let n = count
        var out = [Event](); out.reserveCapacity(n)
        for k in 0..<n { out.append(ring[(head + k) & (cap - 1)]) }
        head = (head + n) & (cap - 1); count = 0
        lock.unlock()
        guard n > 0 else { return }
        var s = ""
        for e in out { s += e.csvLine; s += "\n" }
        fputs(s, file)
    }

    func close() {
        q.sync {
            guard !closed else { return }
            closed = true
            timer?.cancel(); timer = nil
            drain()
            lock.lock(); let d = dropped; lock.unlock()
            if d > 0 { fputs("# dropped \(d) events (ring full)\n", file) }
            fclose(file)
        }
    }
}
