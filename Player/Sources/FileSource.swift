// Owner: Sonnet. File input for tests and replay.
// Decode thread (AVAssetReader, 420v IOSurface buffers, colour attachments kept) -> bounded rolling pool
// (blocks the DECODE thread when full) -> strict DispatchSourceTimer emitting at absolute host deadlines:
//   --pace 60: slot n at t0 + n/60, --pace 30: t0 + n/30, --pace native: t0 + (file PTS - start).
// Frame.arrival = actual emit host time, Frame.pts = the scheduled deadline, so arrival - pts = emit lateness.
// Audio track -> 48 kHz float32 stereo AudioChunks emitted at their host time on a separate thread.
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

final class FileSource: Source, @unchecked Sendable {
    private struct Entry {
        var seq: UInt64
        var deadline: Double
        var image: CVPixelBuffer
        var format: CMFormatDescription?
    }

    private let c: Config
    private let asset: AVURLAsset
    private let videoTrack: AVAssetTrack
    private let jitterQ = DispatchQueue(label: "file.jitter", qos: .userInteractive)
    private let videoDescription: CMFormatDescription?
    private let audioTrack: AVAssetTrack?
    private let rate: Double?                 // pace slots per second; nil = native PTS
    private let nominalFPS: Double
    private let base: Double                  // file timeline start (video track start), seconds
    private let span: Double                  // video track duration, one loop in native pace
    private let summary: String
    private let depth = 12                    // decoded frames held ahead of the emitter

    // pool: ring of decoded frames, guarded by `lock` (decode thread pushes, emit queue pops, both briefly)
    private let lock = NSCondition()          // guards pool state; decode thread waits on it while the pool is full
    private var ring: [Entry] = []
    private var eosTotal: UInt64?             // set when a non-looping stream is fully decoded
    private var stopped = false
    private var loopFrames: [Int] = []        // frames decoded per completed loop
    private var decodeError: String?
    private let sleeper = DispatchSemaphore(value: 0)   // wakes sleeping threads on stop

    // emit side (emitQueue only, except `stat*` under statLock)
    private let emitQueue = DispatchQueue(label: "file.emit", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var videoOut: ((Frame) -> Void)?
    private var t0 = 0.0
    private var nextSeq: UInt64 = 0
    private var slotDeadline = 0.0
    private let statLock = NSLock()
    private var emitted = 0, late = 0, missing = 0, stale = 0
    private var sumLate = 0.0, maxLate = 0.0
    private var latenessRing = [Double](repeating: 0, count: 1 << 16)
    private var maxDepth = 0, decoded = 0, loops = 0
    private var firstEmit = 0.0, lastEmit = 0.0
    private(set) var finished = false
    /// Optional extra (not part of `Source`): called once when a non-looping file ends or `seconds` elapsed.
    var onFinished: (() -> Void)?

    var description: String { summary }

    init(_ c: Config) throws {
        self.c = c
        guard let path = c.clip else { throw PlayerError.usage("--source file needs --clip PATH") }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw PlayerError.io("cannot read clip '\(url.path)'") }
        let a = AVURLAsset(url: url)
        asset = a   // tracks must come from the same asset instance the readers use
        let loaded: (AVAssetTrack, AVAssetTrack?, Double, Double, Double, Int, Int, CMFormatDescription?)
        loaded = try Self.blocking {
            guard let v = try await a.loadTracks(withMediaType: .video).first else { throw PlayerError.format("'\(url.lastPathComponent)' has no video track") }
            let au = try await a.loadTracks(withMediaType: .audio).first
            let (fps, range, size, descs) = try await v.load(.nominalFrameRate, .timeRange, .naturalSize, .formatDescriptions)
            return (v, au, Double(fps), range.start.seconds, range.duration.seconds, Int(size.width), Int(size.height), descs.first)
        }
        videoTrack = loaded.0
        videoDescription = loaded.7
        audioTrack = c.audio ? loaded.1 : nil
        nominalFPS = loaded.2 > 0 ? loaded.2 : 30
        base = loaded.3
        span = loaded.4
        switch c.pace {
        case .fps60: rate = 60
        case .fps30: rate = 30
        case .native: rate = nil
        }
        ring.reserveCapacity(depth + 4)
        summary = "file '\(url.lastPathComponent)' \(loaded.5)x\(loaded.6) \(String(format: "%.3f", nominalFPS)) fps nominal, "
            + String(format: "%.2f s", span) + ", pace \(c.pace.rawValue)" + (c.loop ? ", loop" : "")
            + (audioTrack != nil ? ", audio" : (loaded.1 != nil ? ", audio off" : ", no audio track"))
    }

    // MARK: start / stop

    func start(video: @escaping (Frame) -> Void, audio: @escaping (AudioChunk) -> Void) throws {
        videoOut = video
        // Let the decoder fill the pool before slot 0.
        t0 = hostNow() + 0.5
        slotDeadline = t0
        let dec = Thread { [self] in decodeLoop() }
        dec.name = "file.decode"; dec.qualityOfService = .userInitiated; dec.stackSize = 1 << 20
        dec.start()
        if let at = audioTrack {
            let a = Thread { [self] in audioLoop(at, emit: audio) }
            a.name = "file.audio"; a.qualityOfService = .userInteractive
            a.start()
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: emitQueue)
        t.setEventHandler { [self] in tick() }
        timer = t
        arm(t0)
        t.resume()
        Self.log("start: \(summary); slot 0 in 0.5 s")
    }

    func stop() {
        lock.lock(); let was = stopped; stopped = true; lock.unlock()
        guard !was else { return }
        lock.lock(); lock.broadcast(); lock.unlock()
        for _ in 0..<4 { sleeper.signal() }
        timer?.cancel()
        emitQueue.sync { timer = nil; videoOut = nil }
        lock.lock(); ring.removeAll(keepingCapacity: true); lock.unlock()
        Self.log("stopped. \(stats)")
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    // MARK: decode thread

    /// 10-bit x420 for HDR (tagged or --hdr forced) or 10-bit clips (keeps HDR10 precision, like a card sending x420), else 8-bit 420v.
    private var decodeFormat: OSType {
        HDR.decodeTenBit(videoDescription) ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    private func makeReader(video: Bool) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = video
            ? [kCVPixelBufferPixelFormatTypeKey as String: decodeFormat,
               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
               kCVPixelBufferMetalCompatibilityKey as String: true]
            : LiveSource.pcmSettings
        let out = AVAssetReaderTrackOutput(track: video ? videoTrack : audioTrack!, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { throw PlayerError.io("cannot read \(video ? "video" : "audio") track") }
        reader.add(out)
        guard reader.startReading() else {
            throw PlayerError.io("AVAssetReader failed to start: \(reader.error?.localizedDescription ?? "unknown")")
        }
        return (reader, out)
    }

    private func decodeLoop() {
        var seq: UInt64 = 0
        var loopOffset = 0.0
        var loop = 0
        outer: while !isStopped {
            let reader: AVAssetReader, out: AVAssetReaderTrackOutput
            do { (reader, out) = try makeReader(video: true) } catch {
                lock.lock(); decodeError = "\(error)"; eosTotal = seq; lock.unlock(); Self.log("DECODE ERROR: \(error)"); break
            }
            var framesThisLoop = 0
            var lastEnd = 0.0
            while true {
                lock.lock()                                   // pool full: the decode thread sleeps here
                while ring.count >= depth && !stopped { lock.wait() }
                let quit = stopped
                lock.unlock()
                if quit { reader.cancelReading(); break outer }
                guard let sb = out.copyNextSampleBuffer() else { break }
                guard let img = CMSampleBufferGetImageBuffer(sb) else { continue }
                let pts = sb.presentationTimeStamp.seconds
                let dur = sb.duration.isNumeric && sb.duration.seconds > 0 ? sb.duration.seconds : 1 / nominalFPS
                lastEnd = pts - base + dur
                let deadline = rate.map { t0 + Double(seq) / $0 } ?? (t0 + loopOffset + (pts - base))
                lock.lock()
                ring.append(Entry(seq: seq, deadline: deadline, image: img, format: CMSampleBufferGetFormatDescription(sb)))
                decoded += 1
                statLock.lock(); maxDepth = max(maxDepth, ring.count); statLock.unlock()
                lock.unlock()
                seq += 1; framesThisLoop += 1
            }
            if reader.status == .failed {
                Self.log("DECODE ERROR: \(reader.error?.localizedDescription ?? "reader failed")")
                lock.lock(); decodeError = reader.error?.localizedDescription; lock.unlock()
            }
            lock.lock(); loopFrames.append(framesThisLoop); lock.unlock()
            statLock.lock(); loops += 1; statLock.unlock()
            if !c.loop || framesThisLoop == 0 { break }
            // Seamless: the next reader is built while the emitter drains the pool (depth frames of slack).
            loopOffset += max(lastEnd, span)
            loop += 1
        }
        lock.lock(); eosTotal = seq; lock.unlock()
        _ = loop
    }

    // MARK: audio thread

    private func audioLoop(_ track: AVAssetTrack, emit: @escaping (AudioChunk) -> Void) {
        // One strict one-shot timer re-armed per chunk; its handler wakes this thread (stop() also signals `sleeper`).
        let wake = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "file.audio.timer", qos: .userInteractive))
        wake.setEventHandler { [sleeper] in sleeper.signal() }
        wake.schedule(deadline: .distantFuture)
        wake.resume()
        defer { wake.cancel() }

        var loop = 0
        var reader: AVAssetReader?
        var out: AVAssetReaderTrackOutput?
        var first: CMSampleBuffer?            // already-read first chunk of a pre-opened reader
        var offset = 0.0
        // The NEXT loop's reader is opened (and its first chunk decoded) on a background thread 2 s before the current
        // loop ends, so the seam chunk is just a hand-over, not a reader open (which measured up to 200 ms when it ran
        // at the seam, concurrently with the video thread's own reader open).
        final class Prepared: @unchecked Sendable {
            var reader: AVAssetReader?, out: AVAssetReaderTrackOutput?, first: CMSampleBuffer?, error: Error?
            let done = DispatchSemaphore(value: 0)
        }
        var prepared: Prepared?
        func prepareNext() -> Prepared {
            let p = Prepared()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do { (p.reader, p.out) = try makeReader(video: false); p.first = p.out!.copyNextSampleBuffer() } catch { p.error = error }
                p.done.signal()
            }
            return p
        }
        func fetch() -> (CMSampleBuffer, Double)? {
            while !isStopped {
                if reader == nil {
                    if let p = prepared {
                        p.done.wait(); prepared = nil
                        if let e = p.error { Self.log("AUDIO ERROR: \(e)"); return nil }
                        reader = p.reader; out = p.out; first = p.first
                    } else {
                        do { (reader, out) = try makeReader(video: false) } catch { Self.log("AUDIO ERROR: \(error)"); return nil }
                    }
                    if let r = rate {      // paced: frames before this loop / rate; native: whole loops of video span
                        lock.lock()
                        let done = loopFrames.prefix(loop).reduce(0, +)
                        let known = loopFrames.count >= loop
                        lock.unlock()
                        offset = Double(known ? done : Int(span * nominalFPS) * loop) / r
                    } else { offset = span * Double(loop) }
                }
                if let sb = first ?? out!.copyNextSampleBuffer() {
                    first = nil
                    // 2 s before the loop ends: open the next reader in the background (kept short: an idle reader holds decoded audio)
                    if c.loop && prepared == nil && sb.presentationTimeStamp.seconds - base >= span - 2.0 { prepared = prepareNext() }
                    return (sb, t0 + offset + (sb.presentationTimeStamp.seconds - base))
                }
                reader = nil; out = nil
                if !c.loop { return nil }
                loop += 1
            }
            return nil
        }

        var next = fetch()
        while let (sb, host) = next {
            next = fetch()                                    // read ahead while this chunk waits for its time
            if isStopped { reader?.cancelReading(); return }
            if c.seconds > 0 && host - t0 >= c.seconds { reader?.cancelReading(); return }
            if host - hostNow() > 0 {                         // thread sleeps (mach_wait_until/semaphore timeouts overshoot ~9 ms here)
                wake.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(host * 1e9)), repeating: .never, leeway: .nanoseconds(0))
                sleeper.wait()
                if isStopped { reader?.cancelReading(); return }
            }
            emit(AudioChunk(pts: host, arrival: hostNow(), sample: sb))
        }
    }

    // MARK: emit (timer handler, emitQueue)

    private func arm(_ host: Double) {
        timer?.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, host) * 1e9)), repeating: .never, leeway: .nanoseconds(0))
    }

    private func tick() {
        let arrival = hostNow()                               // first thing: the emit time
        // 1. find this slot's frame; stale frames (decoded after their slot passed) are discarded.
        lock.lock()
        var staleNow = 0
        while let h = ring.first, h.seq < nextSeq { ring.removeFirst(); staleNow += 1 }
        let head = ring.first
        // native pace: the head frame may be due later than the predicted slot (VFR): re-arm without emitting.
        if rate == nil, let h = head, h.seq == nextSeq, h.deadline > slotDeadline + 0.0002 {
            if staleNow > 0 { lock.broadcast() }
            lock.unlock()
            slotDeadline = h.deadline
            arm(slotDeadline)
            return
        }
        let entry = (head?.seq == nextSeq) ? ring.removeFirst() : nil
        let eos = eosTotal
        if staleNow > 0 || entry != nil { lock.broadcast() }   // space freed: wake the decode thread
        lock.unlock()
        if staleNow > 0 { statLock.lock(); stale += staleNow; statLock.unlock() }

        // 2. emit or count the miss
        if let e = entry {
            let lateness = arrival - e.deadline
            statLock.lock()
            if emitted == 0 { firstEmit = arrival }
            lastEmit = arrival
            latenessRing[emitted & (latenessRing.count - 1)] = lateness
            emitted += 1
            sumLate += lateness; maxLate = max(maxLate, lateness)
            if lateness > 0.001 { late += 1 }
            statLock.unlock()
            if c.testJitterMs > 0 {   // simulated card wobble: deterministic per-frame delay, order kept (serial queue, delay < frame)
                var h = e.seq &* 0x9E3779B97F4A7C15; h ^= h >> 29
                let delay = c.testJitterMs / 1000 * Double(h & 0xFFFF) / 65535
                let out = videoOut, fr = Frame(id: e.seq, pts: e.deadline, arrival: 0, image: e.image, format: e.format)
                jitterQ.async { usleep(UInt32(delay * 1e6)); var f = fr; f.arrival = hostNow(); out?(f) }
            } else {
                videoOut?(Frame(id: e.seq, pts: e.deadline, arrival: arrival, image: e.image, format: e.format))
            }
            slotDeadline = e.deadline
        } else {
            let done = eos.map { nextSeq >= $0 } ?? false
            if done { finish(); return }
            statLock.lock(); missing += 1; statLock.unlock()
        }
        nextSeq += 1

        // 3. next slot
        // paced: exact rational slot; native: predict one nominal period after the previous slot (re-armed if the frame is later)
        slotDeadline = rate.map { t0 + Double(nextSeq) / $0 } ?? (slotDeadline + 1 / nominalFPS)
        if c.seconds > 0 && slotDeadline - t0 >= c.seconds { finish(); return }
        if let n = eos, nextSeq >= n { finish(); return }
        arm(slotDeadline)
    }

    private func finish() {
        timer?.cancel()
        statLock.lock(); finished = true; statLock.unlock()
        Self.log("finished. \(stats)")
        let cb = onFinished
        DispatchQueue.global().async { cb?() }
    }

    // MARK: stats

    var stats: String {
        statLock.lock(); defer { statLock.unlock() }
        let n = min(emitted, latenessRing.count)
        let sorted = latenessRing.prefix(n).sorted()
        func pct(_ p: Double) -> Double { n == 0 ? 0 : sorted[min(n - 1, Int(Double(n) * p))] * 1000 }
        let mean = emitted > 0 ? sumLate / Double(emitted) * 1000 : 0
        let span = lastEmit - firstEmit
        let fps = span > 0 && emitted > 1 ? Double(emitted - 1) / span : 0
        let err = decodeError.map { ", decode error: \($0)" } ?? ""
        return String(format: "file: emitted %d (%.3f /s), late>1ms %d, missing %d, stale %d, arrival-pts mean %.3f ms p50 %.3f p99 %.3f max %.3f, decoded %d, max pool %d/%d, loops done %d",
                      emitted, fps, late, missing, stale, mean, pct(0.5), pct(0.99), maxLate * 1000, decoded, maxDepth, depth, loops) + err
    }

    private static func log(_ s: String) { fputs("[file] \(s)\n", stderr) }

    /// Run an async load from the synchronous init.
    private static func blocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = ResultBox<T>(), sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try box.result!.get()
    }
}

private final class ResultBox<T>: @unchecked Sendable { var result: Result<T, Error>? }
