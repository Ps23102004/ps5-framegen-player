// Owner: Opus. Cadence, epochs, slot timers, cancellation, audio video-delay feed, trace and summary.
//
// Threading: all state lives on the serial `q` ("pipeline"). The only cross-queue state is `epoch` and the
// slot-timer table, guarded by `gate` (held for microseconds: epoch bump + invalidate + submit, or timer
// check + submit). Holding `gate` across presenter.submit makes "no stale predicted submit after a newer real"
// strict regardless of how the Presenter orders invalidate/submit internally.
//
// Strength: Motion has no strength setter in the frozen contract and computes alpha = slot.fraction * c.strength.
// The Pipeline therefore keeps the live strength itself and passes fraction = (k/f) * (strength / c.strength),
// so alpha = (k/f) * strength. The slot's due time is unaffected. If c.strength == 0 the multiplier is 0
// and [ ] cannot raise it (needs a Motion setter to fix).
import Dispatch
import CoreVideo
import Foundation
import ImageIO
import Metal

// MARK: - Online cadence detector (port of research/probes/cadence_ref.py + a 1:1 lock for 30-slot input)

struct Cadence {
    enum State: String { case unknown = "UNKNOWN", locked22 = "LOCKED_2_2", pass60 = "PASSTHROUGH_60", locked11 = "LOCKED_1_1" }
    enum Mode { case twoTwo, oneOne }      // 60-slot input (2:2 expected) or 30-slot input (1:1 expected)
    struct Flags: OptionSet {
        let rawValue: Int
        static let first = Flags(rawValue: 1), timeReset = Flags(rawValue: 2), gap = Flags(rawValue: 4)
        static let latePromotion = Flags(rawValue: 8), sceneCut = Flags(rawValue: 16), isStatic = Flags(rawValue: 32)
        static let phaseFlip = Flags(rawValue: 64), stateChange = Flags(rawValue: 128), phaseNew = Flags(rawValue: 256), dupPhaseNew = Flags(rawValue: 512)
    }
    struct Step { var verdict: Verdict; var state: State; var from: State; var flags: Flags }
    struct Counters {
        var timeResets = 0, timestampAnomalies = 0, droppedSlots = 0, latePromotions = 0, midBandFrames = 0
        var sceneCuts = 0, staticFrames = 0, phaseFlips = 0, repeatedFrames = 0, stateChanges = 0, phaseNew = 0, dupPhaseNew = 0
    }

    // cadence_ref PARAMS (starting values, not fitted on real capture yet)
    static let tFloor = 0.02, kLo = 2.0, kMotion = 0.5, rBoot = 4.0, cutAbs = 20.0, cutK = 4.0
    static let lockRun = 8, passWindow = 12, passNew = 10, passExitDups = 4, maxViolations = 6, staticRun = 5
    static let resetGap = 0.5
    // 1:1 additions: bootstrap dup also needs d <= boot11Max (no alternation to lean on); unlock when more than
    // multi11Max of the last 8 distinct intervals spanned more than one slot.
    static let boot11Max = 1.0, multi11Max = 2
    // LOCKED_2_2 low-motion rule (lead, fix round 1): at the expected-new phase a frame whose MAD exceeds
    // dupK x median(dup-phase MAD) + dupAdd is distinct, even if the global noise floor calls it LOW.
    static let dupK = 2.0, dupAdd = 0.3
    static let rescueNewShare = 0.5        // duplicate-phase rescue also needs d >= this x the last distinct MAD
    static let modeSplit = 0.025           // slot interval below this = 60-slot input
    static let initialPeriod = 2 * 1001.0 / 60000

    private(set) var state = State.unknown
    private(set) var mode = Mode.twoTwo
    private(set) var period = Cadence.initialPeriod
    private(set) var c = Counters()
    private var slotIv = MedianRing(16)    // raw delivered intervals -> capture slot length
    private var periodIv = MedianRing(8)   // valid distinct-arrival intervals -> game frame period
    private var lastNewD = 0.0             // MAD of the last distinct frame
    private var dupPhase = MedianRing(16)  // MAD of duplicates at the expected-duplicate phase while LOCKED_2_2
    private var noiseMean = 0.0, noiseDev = 0.0, noiseN = 0
    private var motion = 0.0, motionN = 0
    private var prevT: Double? = nil, prevD: Double? = nil
    private var lastNewT = 0.0
    private var slots = 0                  // capture slots since the last distinct verdict
    private var lastNew = true, prevMidDup = false
    private var altRun = 0, dupRun = 0, run11 = 0
    private var win = BitRing(32)          // (new, violation) for 2:2
    private var win11 = BitRing(8)         // "multi-slot interval" for 1:1

    private(set) var slot = 1001.0 / 60000   // capture slot length (median of recent delivered intervals)

    func thresholds() -> (lo: Double, hi: Double)? {
        guard noiseN >= 8 else { return nil }
        let lo = max(Self.tFloor, Self.kLo * (noiseMean + 4 * noiseDev))
        return (lo, max(2 * lo, motionN >= 4 ? Self.kMotion * motion : 0))
    }

    /// One delivered frame: host arrival t (s) and luma MAD d vs the previous delivered frame.
    mutating func step(_ t: Double, _ d: Double) -> Step {
        var fl = Flags()
        let from = state
        guard let pt = prevT else {
            prevT = t; lastNewT = t; slots = 0; prevD = nil
            return Step(verdict: Verdict(distinct: true, locked: false, cut: false, period: period), state: state, from: from, flags: [.first])
        }
        let dt = t - pt
        prevT = t
        if dt > 0 && dt <= Self.resetGap { slotIv.push(dt); slot = slotIv.median() ?? slot }
        let s = slot
        let m: Mode = s < Self.modeSplit ? .twoTwo : .oneOne
        if m != mode { mode = m; enter(.unknown, &fl) }

        var n = 1
        if dt > Self.resetGap {
            c.timeResets += 1; fl.insert(.timeReset); enter(.unknown, &fl)
        } else if dt <= 0.5 * s {
            c.timestampAnomalies += 1
        } else {
            n = max(1, Int((dt / s).rounded()))
            if n > 1 { c.droppedSlots += n - 1; fl.insert(.gap) }
        }
        slots += n
        let expectNew = slots % 2 == 0

        enum Band { case low, mid, high }
        let band: Band
        if d <= Self.tFloor { band = .low }
        else if let th = thresholds() { band = d <= th.lo ? .low : d >= th.hi ? .high : .mid }
        else if let p = prevD, d * Self.rBoot <= p, mode == .twoTwo || d <= Self.boot11Max { band = .low }
        else { band = .high }

        var new: Bool, promoted = false
        if mode == .twoTwo {
            switch band {
            case .high: new = true
            case .low:
                new = false
                if state == .locked22 && expectNew && n == 1 && dupPhase.count >= 4, let m = dupPhase.median(),
                   d > Self.dupK * m + Self.dupAdd {
                    new = true; c.phaseNew += 1; fl.insert(.phaseNew)
                } else if state == .locked22 && prevMidDup && expectNew && n == 1 {
                    new = true; promoted = true; c.latePromotions += 1; fl.insert(.latePromotion)
                }
            case .mid:
                c.midBandFrames += 1
                new = state == .locked22 ? expectNew : true
            }
        } else {
            new = band != .low
            if band == .mid { c.midBandFrames += 1 }
        }
        // Item 6 (Fable round 2): the same rule at the duplicate phase. A frame there that clearly exceeds the
        // duplicate level is a real frame (slow 60-distinct content after a 2:2 lock): show it, keep it out of the
        // duplicate/noise statistics.
        // The duplicate level is learned only while LOCKED_2_2, but applies in every 60-slot state (UNKNOWN and
        // PASSTHROUGH_60 too), so slow 60-distinct content is not called duplicate by an encoded-noise floor.
        // Where 2:2 predicts a duplicate (or there is no phase), the bar is also above the largest recent
        // duplicate: encoded duplicates have a long tail (colourA: median 0.11, max 0.83 codes), and a false
        // distinct here costs the midpoint and breaks the next pair's gap.
        if mode == .twoTwo && !new && n == 1 && dupPhase.count >= 4,
           let m = dupPhase.median(), d > max(Self.dupK * m + Self.dupAdd, dupPhase.maxValue + Self.dupAdd),
           d >= Self.rescueNewShare * lastNewD {   // round 4: slow 60-distinct has similar MAD at both phases
            new = true; c.dupPhaseNew += 1; fl.insert(.dupPhaseNew)
        }
        prevMidDup = band == .mid && !new

        let dupPhaseFrame = state == .locked22 && !expectNew && !new && n == 1
        if dupPhaseFrame { dupPhase.push(d) }
        // noise floor learns from clear duplicates only (while LOCKED_2_2: only at the duplicate phase)
        if !new && band == .low && n == 1 && (state != .locked22 || dupPhaseFrame) {
            noiseN += 1
            let a = 1 / Double(min(noiseN, 32))
            noiseMean += (d - noiseMean) * a
            noiseDev += (abs(d - noiseMean) - noiseDev) * a
        }
        if new && !promoted && n == 1 {
            if band == .high && motionN >= 4 && d >= max(Self.cutAbs, Self.cutK * motion) {
                c.sceneCuts += 1; fl.insert(.sceneCut)    // not fed into motion
            } else {
                motionN += 1
                motion += (d - motion) / Double(min(motionN, 16))
            }
        }

        dupRun = new ? 0 : dupRun + 1
        let isStatic = dupRun >= Self.staticRun
        if isStatic { c.staticFrames += 1; fl.insert(.isStatic) }
        if mode == .twoTwo {
            let violation = n == 1 && new == lastNew      // 2:2 means verdicts alternate
            if state == .locked22 && n == 1 && !isStatic {
                if new && !expectNew && !promoted { c.phaseFlips += 1; fl.insert(.phaseFlip) }
                else if !new && expectNew { c.repeatedFrames += 1 }
            }
            altRun = n == 1 && !violation ? altRun + 1 : 0
            win.push(new, violation && !isStatic)
        }
        let slotsAtNew = slots
        if new {
            let expected = mode == .twoTwo ? 2 : 1
            if slotsAtNew == expected && !fl.contains(.timeReset) {
                periodIv.push(t - lastNewT)
                period = periodIv.median() ?? period
            }
            lastNewT = t
            slots = 0
        }
        lastNew = new; prevD = d
        if new { lastNewD = d }

        if !isStatic {                                    // a static screen freezes the state
            if mode == .twoTwo {
                let full = win.count >= Self.passWindow
                let news = win.countA(last: Self.passWindow)
                let fewNew = full && news <= Self.passWindow - Self.passExitDups
                switch state {
                case .unknown:
                    if altRun >= Self.lockRun { enter(.locked22, &fl) }
                    else if full && news >= Self.passNew { enter(.pass60, &fl) }
                case .locked22:
                    if full && news >= Self.passNew { enter(.pass60, &fl) }
                    else if fewNew && win.countB(last: win.count) >= Self.maxViolations { enter(.unknown, &fl) }
                case .pass60:
                    if fewNew { enter(.unknown, &fl) }
                case .locked11:
                    enter(.unknown, &fl)
                }
            } else if new {
                let single = slotsAtNew == 1
                win11.push(!single, false)
                run11 = single ? run11 + 1 : 0
                switch state {
                case .unknown: if run11 >= Self.lockRun { enter(.locked11, &fl) }
                case .locked11: if win11.countA(last: 8) > Self.multi11Max { enter(.unknown, &fl) }
                default: enter(.unknown, &fl)
                }
            }
        }
        let locked = state == .locked22 || state == .locked11
        return Step(verdict: Verdict(distinct: new, locked: locked, cut: fl.contains(.sceneCut), period: period),
                    state: state, from: from, flags: fl)
    }

    private mutating func enter(_ s: State, _ fl: inout Flags) {
        if s != state { fl.insert(.stateChange); c.stateChanges += 1; state = s }
        win.clear(); win11.clear(); altRun = 0; run11 = 0
    }
}

/// Fixed-capacity ring of two flags per entry; no allocation after init.
struct BitRing {
    private var a: [UInt8]
    private var head = 0
    private(set) var count = 0
    init(_ cap: Int) { a = Array(repeating: 0, count: cap) }
    mutating func push(_ x: Bool, _ y: Bool) {
        a[(head + count) % a.count] = (x ? 1 : 0) | (y ? 2 : 0)
        if count < a.count { count += 1 } else { head = (head + 1) % a.count }
    }
    mutating func clear() { head = 0; count = 0 }
    private func tally(_ bit: UInt8, _ k: Int) -> Int {
        var n = 0
        for i in max(0, count - k)..<count where a[(head + i) % a.count] & bit != 0 { n += 1 }
        return n
    }
    func countA(last k: Int) -> Int { tally(1, k) }
    func countB(last k: Int) -> Int { tally(2, k) }
}

/// Fixed-capacity ring of doubles with an allocation-free median (insertion sort into a preallocated scratch).
struct MedianRing {
    private var buf: [Double], scratch: [Double]
    private var head = 0
    private(set) var count = 0
    init(_ cap: Int) { buf = Array(repeating: 0, count: cap); scratch = buf }
    mutating func push(_ v: Double) {
        buf[(head + count) % buf.count] = v
        if count < buf.count { count += 1 } else { head = (head + 1) % buf.count }
    }
    mutating func median() -> Double? {
        guard count > 0 else { return nil }
        for i in 0..<count {
            let v = buf[(head + i) % buf.count]
            var j = i
            while j > 0 && scratch[j - 1] > v { scratch[j] = scratch[j - 1]; j -= 1 }
            scratch[j] = v
        }
        return count % 2 == 1 ? scratch[count / 2] : (scratch[count / 2 - 1] + scratch[count / 2]) / 2
    }
    var values: [Double] { (0..<count).map { buf[(head + $0) % buf.count] } }   // summary only
    func quantile(_ q: Double) -> Double? {
        guard count > 0 else { return nil }
        let v = values.sorted()
        return v[min(v.count - 1, Int(Double(v.count - 1) * q))]
    }
    var maxValue: Double { var m = -Double.infinity; for i in 0..<count { m = max(m, buf[(head + i) % buf.count]) }; return m }
}

// MARK: - Pipeline

final class Pipeline: @unchecked Sendable {
    /// Generation pause after a failed full-step verify (round 2: 0.5 s, lock kept; was 1 s plus a relock).
    static let verifySuppress = 0.5
    /// q-hop allowance after a slot's due time (ready later than due is already a miss).
    static let hopAllowance = 0.002
    private let c: Config
    private let video: Video, motion: Motion, presenter: Presenter, stream: StreamOut?, audio: AudioOut?, log: Trace
    private let q = DispatchQueue(label: "pipeline", qos: .userInteractive)
    private let timerQ = DispatchQueue(label: "pipeline.slots", qos: .userInteractive)

    private struct Stats {
        var delivered = 0, distinct = 0, duplicates = 0, dupShown = 0, dupHeld = 0, dupAfterMidpoint = 0, cuts = 0, lockGains = 0, lockLosses = 0
        var predictCalls = 0, slotsRequested = 0, ready = 0, armed = 0
        var missLate = 0, missNotReady = 0, missNoTimer = 0, notPresented = 0, superseded = 0, staleReady = 0, evicted = 0
        var syphonCalls = 0, staleCapture = 0, suppressions = 0, verifySkips = 0, restores = 0, faults = 0, motionHold = 0, otherEnd = 0
        var skipUnlocked = 0, skipCut = 0, skipGap = 0, skipSuppressed = 0, skipNoPrev = 0, whipHolds = 0
        var realShown = 0, predShown = 0, noPresentedTime = 0
    }
    /// One prediction slot from request to its single trace row. pending: asked Motion; armed: timer set;
    /// submitted: handed to the Presenter; done: row written.
    private enum SlotState { case pending, armed, submitted, done }
    private struct SlotRec {
        var epoch: UInt64 = 0, srcID: UInt64 = 0
        var arrival = 0.0, period = 0.0, fraction = 0.0, due = 0.0, alpha = 0.0, ready = 0.0, motionMs = 0.0
        var state = SlotState.done
        var shown = false                     // ended presented (finish reason "")
    }
    private final class SlotTimer {
        let source: DispatchSourceTimer; var pic: Picture?; var rec = 0
        init(_ s: DispatchSourceTimer) { source = s }
    }

    // q state
    private var det = Cadence()
    private var prevDistinct: Frame?
    private var prevGrid: [UInt8] = []          // q: raw luma grid of the previous distinct frame (whip detector, interp only)
    /// Measured on the owner's PQ footage (5 segments, 1872 moving pairs, MAD of the two frames the in-between spans):
    /// > 10 caught 78 of the 109 worst in-betweens (artifact > 40000 ppm) and 20 clean ones; fires on ~1% of live frames.
    /// PS5_WHIP overrides for tuning. ponytail: SDR (PS5 HDR off) uses the same codes, not re-measured.
    static let whipMAD: Double = Double(ProcessInfo.processInfo.environment["PS5_WHIP"] ?? "") ?? 10
    private var lastReal: Picture?            // one retained reference, for R / gen-off restore
    private var restoredEpoch: UInt64 = 0, restoredID: UInt64 = .max
    private var genOn: Bool
    // Interpolation mode (2026-11-29): the in-between of B and C is shown first, then C (deferred by half a game period +
    // the motion budget). Only for frames that generate; others are shown on arrival as before.
    private var interpOn: Bool
    private var interpEpoch: UInt64 = 0          // q: epoch whose real C is shown after its own in-between (by design)
    private var deferred: [Picture] = []         // gate: deferred real frames waiting for their time, due ascending
                                                 // (2 at once when the budget is over half a period, e.g. vtof at 30 fps)
    private lazy var realTimer: DispatchSourceTimer = {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: timerQ)
        t.setEventHandler { [weak self] in self?.fireDeferred() }
        t.resume()
        return t
    }()
    private var factor: Int
    private var strength: Double
    private var trimMs: Double
    private var suppressedUntil = -Double.infinity
    private var generatedForPrev = false
    private var hudNoPT = 0                   // noPresentedTime at the start of the HUD window
    private var lastMidEpoch: UInt64 = .max     // epoch of the last midpoint reported shown
    private var verifyBits: UInt8 = 0         // last 4 verify verdicts, bit set = bad
    private var stopped = false
    private var recs = [SlotRec](repeating: SlotRec(), count: 64)
    private var recNext = 0
    private var cur: [Int] = []               // slot records of the current generation epoch
    private var slotEpoch: UInt64 = 0         // epoch for which predict() was last issued
    private var motionBase: [String: Int] = [:]  // Motion.stats when predict() was issued
    private var epochArrival = 0.0            // arrival of the current epoch's distinct frame
    private var st = Stats()
    private var ptsIDs = [UInt64](repeating: .max, count: 64), ptsVals = [Double](repeating: 0, count: 64)
    private var vRing = MedianRing(32)
    private var lastVTime = 0.0
    private var latHUD = MedianRing(240)      // rolling window for the HUD, reset on sync toggle
    // Even pacing (2026-11-29, measured live: 3/5-refresh alternation instead of 4/4). A real picture reaches the glass
    // lagReal after its arrival (prep + commit + vsync); a predicted one lagPred after its due time (submit + vsync).
    // Slots are due at arrival + (lagReal - lagPred) + k * period / f, so real -> predicted -> real are spaced evenly.
    private var lagReal = MedianRing(120), lagPred = MedianRing(120)
    private var paceOffset = 0.0, pacePeriod = 1.0 / 30
    private var ages = MedianRing(240), lastPacedT = 0.0
    private var paced: [(f: Frame, pic: Picture, mad: Double, t: Double)] = []
    private lazy var pacer: DispatchSourceTimer = {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.setEventHandler { [weak self] in self?.drainPaced() }
        t.resume()
        return t
    }()
    // HUD "what am I getting" line (on q): source size, measured capture / game / on-screen rates, pacing evenness.
    private var srcW = 0, srcH = 0, lastShownPr = 0.0, evenHit = 0, evenAll = 0
    private var rateMark = (t: 0.0, delivered: 0, distinct: 0, shown: 0), rates = (cap: 0.0, game: 0.0, screen: 0.0, even: Double.nan)
    private var latReal = MedianRing(8192), latPred = MedianRing(8192), latePred = MedianRing(8192)

    // gate state (shared with timerQ)
    private let gate = NSLock()
    private var epoch: UInt64 = 0
    private var timers: [SlotTimer] = []
    private var predSubmitted = 0, timerStale = 0
    private let genLock = NSLock()             // orders capture stamps against sourceFault's advance + reset enqueue
    private var captureGen: UInt64 = 0         // guarded by genLock
    private var acceptedGen: UInt64 = 0        // q-owned: generation the cadence state belongs to

    init(_ c: Config, video: Video, motion: Motion, present: Presenter, stream: StreamOut?, audio: AudioOut?, log: Trace) {
        self.c = c; self.video = video; self.motion = motion; self.presenter = present
        self.stream = stream; self.audio = audio; self.log = log
        genOn = c.gen > 1
        interpOn = c.interp
        motion.setInterpolate(c.interp)
        factor = c.gen > 1 ? c.gen : 2
        strength = c.strength
        trimMs = c.audioTrimMs
        cur.reserveCapacity(4)
        present.onDiscard = { [weak self] p, why in self?.discarded(p, why) }
        for i in 0..<8 {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: timerQ)
            t.setEventHandler { [weak self] in self?.fire(i) }
            t.resume()
            timers.append(SlotTimer(t))
        }
    }

    // MARK: inputs

    func ingest(_ f: Frame) {
        genLock.lock(); let gen = captureGen; genLock.unlock()
        video.prepare(f) { [weak self] pic, mad in
            guard let self else { pic.lease.release(); return }
            self.q.async {
                // Round 5 (Astra P2): a conversion started before a capture fault must not re-enter as the new first real.
                guard gen == self.acceptedGen else { self.st.staleCapture += 1; pic.lease.release(); return }
                self.onPrepared(f, pic, mad)
            }
        }
    }

    func ingestAudio(_ a: AudioChunk) { audio?.push(a) }

    func apply(_ a: Action) {
        if case .quit = a { stop(); return }
        q.async { [self] in
            switch a {
            case .toggleGen: genOn.toggle(); if !genOn { restoreReal() }
            case .setFactor(let n):
                if n == 1 { genOn = false; restoreReal() } else if n == 2 || n == 4 { factor = n; genOn = true }
            case .strength(let d): strength = min(2, max(0, strength + d))
            case .realOnly: genOn = false; restoreReal()
            case .toggleSync: presenter.apply(a); latHUD = MedianRing(240); hudNoPT = st.noPresentedTime   // new window per sync mode
            case .toggleHUD, .cycleEDR: presenter.apply(a)
            case .audioTrim(let ms): trimMs += ms; audio?.trim(ms / 1000)
            case .snapshot: snap.arm(6, dir: c.out)
            case .toggleInterp: interpOn.toggle(); motion.setInterpolate(interpOn)
                fputs("mode: \(interpOn ? "INTERPOLATE (in-between of two real frames, +1 frame delay)" : "PREDICT (ahead of the newest frame)")\n", stderr)
            case .quit: break
            }
        }
    }

    func stop() {
        let first = q.sync { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            gate.lock()
            epoch += 1
            cancelArmedLocked()
            gate.unlock()
            for t in timers { t.source.cancel() }
            pacer.cancel()
            realTimer.cancel()
            gate.lock(); for p in deferred { p.lease.release() }; deferred.removeAll(); gate.unlock()
            for h in paced { h.pic.lease.release() }
            paced.removeAll()
            for i in recs.indices where recs[i].state != .done { finish(i, "stopped") }   // one row per slot, even at exit
            lastReal?.lease.release(); lastReal = nil
            prevDistinct = nil; prevGrid = []
            cur.removeAll(keepingCapacity: true)
            return true
        }
        if first, c.test == nil { fputs(summary + "\n" + hudLine + "\n", stderr) }   // the owner gets the numbers after Esc
    }

    /// Capture fault (LiveSource.onFault via Main): drop all in-flight work and history; the cadence detector
    /// restarts cold, so the next delivered frame goes through as a distinct real.
    func sourceFault(_ reason: String) {
        // The advance and the reset enqueue happen under genLock: any capture stamped with the new generation is
        // stamped after this, so its completion reaches q after the reset (Astra r5 P2).
        genLock.lock(); defer { genLock.unlock() }
        captureGen += 1
        let gen = captureGen
        q.async { [self] in
            acceptedGen = gen
            guard !stopped else { return }
            for h in paced { h.pic.lease.release() }   // pre-fault frames must not replay into the reset detector (Astra P2)
            paced.removeAll()
            gate.lock()
            epoch += 1
            cancelArmedLocked()
            presenter.invalidate(epoch)
            motion.invalidate(epoch)
            for p in deferred { p.lease.release() }; deferred.removeAll()   // pre-fault reals must not come back (Astra P1)
            gate.unlock()
            endSlots(hostNow())
            prevDistinct = nil; prevGrid = []
            lastReal?.lease.release(); lastReal = nil
            det = Cadence()
            generatedForPrev = false
            st.faults += 1
            var e = Event(epoch: epoch); e.arrival = hostNow(); e.missReason = "source fault: \(reason)"
            log.record(e)
        }
    }

    /// Does this slot hold same-epoch duplicates? pending/armed: still possible (expireSlots retires hopeless ones);
    /// submitted: until the Presenter reports shown or discarded, however late (round 6, Astra r5 P1); done: only if shown.
    private static func slotHolds(_ s: SlotState, shown: Bool) -> Bool {
        switch s {
        case .pending, .armed, .submitted: return true
        case .done: return shown
        }
    }

    /// Presenter terminal discard (round 6): a submitted prediction that will never be shown ends its slot, so it
    /// stops holding duplicates. Does not own a reference.
    func discarded(_ p: Picture, _ why: String) {
        guard p.kind == .predicted else { return }
        let ep = p.epoch, due = p.due
        q.async { [self] in
            if let i = findRec(ep, due), recs[i].state == .submitted || recs[i].state == .armed { finish(i, "presenter \(why)") }
        }
    }

    /// Presenter `shown` target. Does not own a reference: reads fields only.
    private let snap = Snapshot()

    func shown(_ p: Picture, _ presented: Double?) {
        snap.offer(p)
        // --syphon-generated: publish exactly what reached the screen, while the Presenter still owns the lease
        // (StreamOut retains its own reference). Default mode publishes every capture in onPrepared instead.
        let pubGen = c.syphonGenerated && stream != nil
        if pubGen { stream?.publish(p) }
        let kind = p.kind, ep = p.epoch, id = p.id, arrival = p.arrival, due = p.due, ready = p.ready
        let fraction = p.fraction, alpha = p.alpha
        let ci = presenter.commitInfo(epoch: ep, id: id, fraction: fraction)   // lead: commit time + drawable wait from the Presenter
        q.async { [self] in
            if pubGen { st.syphonCalls += 1 }
            if kind == .real { st.realShown += 1 } else { st.predShown += 1 }
            if presented == nil { st.noPresentedTime += 1 }
            if let pr = presented ?? ci.map({ $0.commit + 0.5 * presenter.measuredRefresh }) {
                let rf = presenter.measuredRefresh, nominal = (pacePeriod / Double(genOn ? factor : 1) / rf).rounded()
                if lastShownPr > 0, pr > lastShownPr { evenAll += 1; if ((pr - lastShownPr) / rf).rounded() == nominal { evenHit += 1 } }
                lastShownPr = pr
            }
            if kind == .predicted {
                lastMidEpoch = ep                          // observed: a midpoint of epoch ep reached the screen
                // The slot's single trace row (fraction = k/f as requested, not Motion's strength-scaled value).
                if let i = findRec(ep, due) { finish(i, presented == nil ? "no presentedTime" : "", presented: presented, commit: ci) }
                if let pr = presented { latPred.push(pr - arrival); latePred.push(pr - due) }
                if let pr = presented ?? ci.map({ $0.commit + 0.5 * presenter.measuredRefresh }) { lagPred.push(pr - due); updatePace() }
                return
            }
            if ep == lastMidEpoch && ep != interpEpoch { st.dupAfterMidpoint += 1 }   // must be 0 (interp: C follows its in-between by design)
            var e = Event(srcID: id, arrival: arrival, epoch: ep, kind: kind, fraction: fraction, alpha: alpha, due: due, ready: ready)
            e.presented = presented
            if let ci { e.commit = ci.commit; e.drawableWait = ci.drawableWait }
            e.audioTrimMs = trimMs
            log.record(e)
            // V needs a glass time: without presentedTime use commit + half a refresh (item 10).
            guard let pr = presented ?? ci.map({ $0.commit + 0.5 * presenter.measuredRefresh }),
                  !(ep == restoredEpoch && id == restoredID) else { return }   // a restore re-shows an old frame
            if presented != nil { latReal.push(pr - arrival); latHUD.push(pr - arrival) }   // latency: measured presentedTime only
            lagReal.push(pr - due); updatePace()   // due = when the real picture was handled (arrival, or paced time)
            let k = Int(id % 64)
            if ptsIDs[k] == id, ptsVals[k].isFinite { vRing.push(pr - ptsVals[k]) }
            let now = hostNow()
            if now - lastVTime >= 0.5, vRing.count >= 3, let v = vRing.median() {
                lastVTime = now
                audio?.setVideoDelay(v)
            }
        }
    }

    // MARK: real frames

    /// --pacing (2026-11-29, live: the card delivers 4K frames 7-23 ms after their capture time, so real frames shown on
    /// arrival land unevenly). Each prepared frame is handled at its capture time + pacer delay (p90 of recent frame ages
    /// + 1 ms, capped 12 ms after arrival), in order; slot times follow from that, so real and predicted pictures sit on
    /// the capture clock. Off: handled on arrival as before.
    private func onPrepared(_ f: Frame, _ pic: Picture, _ mad: Double) {
        if stopped { pic.lease.release(); return }
        guard c.pacing, f.pts.isFinite, f.pts > 0 else { process(f, pic, mad, base: f.arrival); return }
        ages.push(f.arrival - f.pts)
        let delay = ages.count >= 30 ? (ages.quantile(0.9) ?? 0) + 0.001 : 0
        let t = max(lastPacedT, min(f.pts + delay, f.arrival + 0.012), f.arrival)
        lastPacedT = t
        paced.append((f, pic, mad, t))
        drainPaced()
    }

    /// On q: handle every paced frame whose time has come, then arm the pacer for the next one.
    private func drainPaced() {
        while let h = paced.first, hostNow() >= h.t - 0.0003 {
            paced.removeFirst()
            if stopped { h.pic.lease.release(); continue }
            process(h.f, h.pic, h.mad, base: max(h.t, h.f.arrival))
        }
        if let h = paced.first {
            pacer.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, h.t) * 1e9)), repeating: .never, leeway: .nanoseconds(0))
        }
    }

    private func process(_ f0: Frame, _ pic: Picture, _ mad: Double, base: Double) {
        var f = f0
        f.arrival = base   // the time this frame is handled (paced or arrival); f0.arrival stays the real arrival in the trace
        // Round 5 (Astra P1): default Syphon feed = every prepared capture, once, before any local hold decision.
        if !c.syphonGenerated, let so = stream { so.publish(pic); st.syphonCalls += 1 }
        let s = det.step(f.arrival, mad)
        let v = s.verdict
        st.delivered += 1
        srcW = CVPixelBufferGetWidth(f.image); srcH = CVPixelBufferGetHeight(f.image)
        if st.delivered == 1 { motion.prewarm(width: CVPixelBufferGetWidth(f.image), height: CVPixelBufferGetHeight(f.image)) }  // lead integration
        if s.flags.contains(.stateChange) { traceLock(s, f) }
        if v.cut { st.cuts += 1 }
        let now = hostNow()
        expireSlots(now)
        var ev = Event(srcID: f.id, pts: f.pts, arrival: f0.arrival, distinct: v.distinct, locked: v.locked, cut: v.cut,
                       period: v.period, epoch: epoch, kind: .real, due: f.arrival, ready: pic.ready)
        ev.audioTrimMs = trimMs
        ev.audioUnderruns = audio?.underruns ?? 0
        ev.missReason = String(format: "mad=%.3f", mad)   // ingest rows: luma MAD (not a miss)
        let k = Int(f.id % 64)
        guard v.distinct else {
            st.duplicates += 1
            // A duplicate is skipped only inside an epoch we predicted for, before its period ends (the 2:2 midpoint
            // the prediction replaces). Otherwise it is shown as a real picture of the same epoch: no frame the
            // detector misjudges as a duplicate is ever lost, and Syphon keeps capture rate.
            // Round 4 (Fable r3 #1, lead rule): hold while any slot of this epoch is alive (pending/armed/submitted)
            // OR ended shown, at any time in the epoch; the duplicate is shown as real only if every slot missed.
            // Otherwise B follows its own midpoint (B, mid, B, C). Cost: in a static stretch after motion the midpoint
            // stays on screen until the next distinct frame instead of snapping back to B.
            let held = (interpEpoch == epoch && epoch != 0) || (slotEpoch == epoch && cur.contains { Self.slotHolds(recs[$0].state, shown: recs[$0].shown) })
            if held {
                st.dupHeld += 1
                ev.missReason = String(format: "held mad=%.3f", mad)
                pic.lease.release()
            } else {
                st.dupShown += 1
                var p = pic
                p.due = f.arrival
                gate.lock()
                p.epoch = epoch
                p.lease.retain()
                presenter.submit(p)
                gate.unlock()
                lastReal?.lease.release()
                lastReal = p
                ptsIDs[k] = f.id; ptsVals[k] = f.pts
            }
            log.record(ev)
            return
        }
        st.distinct += 1

        // Interpolation: decide now (before the real is shown) whether this frame gets an in-between; verify is not used.
        // Interpolation runs at 2x only: at 4x the real C (+38 ms) would land after the next frame's arrival (Astra P1).
        // deferReal: C waits for its time (cadence and gen allow an in-between). interpGen: the in-between is really made.
        // A camera whip (raw luma MAD vs the previous distinct frame above whipMAD) moves further than the block search
        // reaches and shatters the in-between (boxes, ghost copies): C keeps its time, B simply stays up (native 30 fps).
        let deferReal = interpOn && genOn && factor > 1
            && Self.shouldGenerate(v, gap: prevDistinct.map { f.arrival - $0.arrival }, factor: 2, enabled: true, suppressed: now < suppressedUntil)
        var whip = Double.nan
        if interpOn {
            let g = LumaGrid.grid(f.image, rowStep: 8, colStep: 4)   // 0.33 ms at 4K
            whip = LumaGrid.mad(prevGrid, g)   // nan on the first frame, after a size change or after interp was off
            prevGrid = g
        } else { prevGrid = [] }               // a grid from before an I toggle never pairs with a later frame (Astra P2)
        let interpGen = deferReal && whip <= Self.whipMAD   // nan (first pair, after a reset or an I toggle): no in-between (Astra re-check P2)
        if deferReal && !interpGen { st.whipHolds += 1; ev.missReason += String(format: " whip=%.1f: no in-between", whip) }
        // The in-between is shown interpDelta after C's arrival (motion budget; replay ready p99: block 14 ms, vtof 22 ms).
        // Capped at period - 5 ms: the next distinct frame starts a new epoch that drops an in-between not yet on screen
        // (one 240 Hz refresh + margin), so a larger --deadline-ms would lose every in-between (Astra P1).
        let wantDelta = c.deadlineMs > 0 ? c.deadlineMs / 1000 : (c.motion == .vtof ? 0.022 : 0.015)
        let interpDelta = v.period > 0.01 ? min(wantDelta, v.period - 0.005) : wantDelta

        // Real wins: new epoch, invalidate older work, show B now (interpolation: after its in-between).
        var p = pic
        p.due = f.arrival
        gate.lock()
        epoch += 1
        cancelArmedLocked()
        presenter.invalidate(epoch)      // lead fix: Presenter drops epochs below the value passed
        motion.invalidate(epoch)         // lead integration: Motion skips slots of older epochs
        // Previous reals still waiting are re-tagged to the new epoch so the invalidation above cannot erase them
        // (Astra P1). They keep their own time only if this frame is deferred too and the newest is due at least 2 ms
        // before this frame's in-between (budget over half a period); otherwise all are shown now, in order, before
        // this frame's pictures (never keep an older one while showing a newer one).
        let keepUntil = deferReal ? f.arrival + interpDelta - 0.002 : -Double.infinity
        for i in deferred.indices { deferred[i].epoch = epoch }
        if let last = deferred.last, last.due > keepUntil {
            for old in deferred { presenter.submit(old) }
            deferred.removeAll()
        }
        p.epoch = epoch
        p.lease.retain()                 // our lastReal reference
        if deferReal {
            p.due = f.arrival + interpDelta + v.period / 2
            deferred.append(p)           // keeps the callback's reference until fireDeferred submits it
            let next = deferred[0].due
            realTimer.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, next) * 1e9)), repeating: .never, leeway: .nanoseconds(0))
            interpEpoch = epoch
        } else {
            presenter.submit(p)          // consumes the callback's reference
        }
        gate.unlock()
        lastReal?.lease.release()
        lastReal = p
        epochArrival = f.arrival
        endSlots(now)
        ptsIDs[k] = f.id; ptsVals[k] = f.pts
        ev.epoch = epoch
        log.record(ev)

        // Verify the previous pair's full-step forecast against this C.
        // Verify policy (lead, rounds 3-4): a picture-quality verdict, never a cadence one. A bad verdict skips
        // generation for this distinct frame; 2 bad of the last 4 verdicts pause for verifySuppress. Every verdict
        // outside a pause is observed, including ones that arrive right after a skip (Fable r3 #3).
        var skipThis = false
        let verdict = interpOn ? nil : motion.verify(f)
        if c.verify, !interpOn, now >= suppressedUntil {
            switch Self.verifyPolicy(verdict, &verifyBits) {
            case .none: break
            case .skipNext:
                skipThis = true; st.verifySkips += 1
                var e = Event(srcID: f.id, arrival: f0.arrival, epoch: epoch); e.missReason = "verify bad: skip 1"
                log.record(e)
            case .pause:
                suppressedUntil = now + Self.verifySuppress; st.suppressions += 1
                var e = Event(srcID: f.id, arrival: f0.arrival, epoch: epoch); e.missReason = "suppress 0.5s (verify x2)"
                log.record(e)
            }
        }

        let gap = prevDistinct.map { f.arrival - $0.arrival }
        let suppressed = now < suppressedUntil || skipThis
        generatedForPrev = false
        if interpOn ? interpGen : Self.shouldGenerate(v, gap: gap, factor: factor, enabled: genOn, suppressed: suppressed), let a = prevDistinct {
            let genFactor = interpOn ? 2 : factor
            let fN = Double(genFactor)
            pacePeriod = v.period
            let mult = c.strength > 0 ? strength / c.strength : 0
            var slots: [(fraction: Double, due: Double)] = []
            slots.reserveCapacity(genFactor - 1)
            for k in 1..<genFactor {
                let fr = Double(k) / fN
                let due = interpOn ? f.arrival + interpDelta - v.period / 2 + Double(k) * v.period / fN   // in-betweens of B..C before C
                                   : f.arrival + paceOffset + Double(k) * v.period / fN
                slots.append((interpOn ? fr : fr * mult, due))   // strength never moves the in-between's time (Astra P2)
                let i = newRec()
                recs[i] = SlotRec(epoch: epoch, srcID: f.id, arrival: f.arrival, period: v.period, fraction: fr, due: due, state: .pending)
                cur.append(i)
            }
            slotEpoch = epoch
            motionBase = motion.stats
            st.predictCalls += 1; st.slotsRequested += genFactor - 1
            generatedForPrev = true
            motion.predict(a, f, epoch: epoch, slots: slots, interpolate: interpOn) { [weak self] pic in
                guard let self else { pic.lease.release(); return }
                self.q.async { self.onReady(pic) }
            }
        } else if genOn && factor > 1 {
            if !v.locked { st.skipUnlocked += 1 }
            else if v.cut { st.skipCut += 1 }
            else if suppressed { st.skipSuppressed += 1 }
            else if gap == nil { st.skipNoPrev += 1 }
            else { st.skipGap += 1 }
        }
        prevDistinct = f
    }

    /// On q. Clamped so a slot never moves more than a quarter period late (prediction deadline and holds stay sane).
    private func updatePace() {
        guard lagReal.count >= 8, lagPred.count >= 8, let r = lagReal.median(), let p = lagPred.median() else { return }
        paceOffset = min(max(r - p, 0), 0.25 * pacePeriod / Double(max(factor, 2)))
    }

    enum VerifyAction { case none, skipNext, pause }
    /// Pure verify policy over the last 4 verdicts (bit set = bad): nil = no verdict; a bad verdict skips one frame,
    /// or pauses when it makes 2 bad of the last 4 (window cleared after a pause).
    static func verifyPolicy(_ ok: Bool?, _ bits: inout UInt8) -> VerifyAction {
        guard let ok else { return .none }
        bits = ((bits << 1) | (ok ? 0 : 1)) & 0xF
        if ok { return .none }
        if bits.nonzeroBitCount >= 2 { bits = 0; return .pause }
        return .skipNext
    }

    /// Generation gate for distinct frame B with arrival gap A->B. Pure: used by the pipeline and the selftest.
    static func shouldGenerate(_ v: Verdict, gap: Double?, factor: Int, enabled: Bool, suppressed: Bool) -> Bool {
        guard enabled, factor == 2 || factor == 4, v.distinct, v.locked, !v.cut, !suppressed, let g = gap else { return false }
        return abs(g - v.period) <= 0.25 * v.period
    }

    // MARK: predicted frames

    private func onReady(_ p: Picture) {
        guard !stopped, p.epoch == epoch, p.epoch == slotEpoch, let i = findRec(p.epoch, p.due), recs[i].state == .pending else {
            st.staleReady += 1; p.lease.release(); return    // its slot row was already written (not ready / superseded)
        }
        st.ready += 1
        recs[i].alpha = p.alpha; recs[i].ready = p.ready; recs[i].motionMs = motion.lastMotionMs
        // Never arm a picture that finished after its due time (Astra #3); the 2 ms covers only the q hop.
        if p.ready > p.due || hostNow() > p.due + 0.002 { finish(i, "late"); p.lease.release(); return }
        gate.lock()
        guard let t = timers.first(where: { $0.pic == nil }) else {
            gate.unlock()
            finish(i, "no timer"); p.lease.release()
            return
        }
        t.pic = p; t.rec = i
        t.source.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, p.due) * 1e9)), repeating: .never, leeway: .nanoseconds(0))
        gate.unlock()
        recs[i].state = .armed
        st.armed += 1
    }

    /// Slot timer (timerQ): submit if the epoch is still current, else drop.
    private func fire(_ i: Int) {
        gate.lock()
        let t = timers[i]
        guard let p = t.pic else { gate.unlock(); return }
        if p.epoch != epoch {
            t.pic = nil; timerStale += 1; gate.unlock()
            p.lease.release()
            return
        }
        if hostNow() < p.due - 0.0005 { gate.unlock(); return }   // early fire of a re-armed timer; the new deadline fires again
        t.pic = nil
        let rec = t.rec
        presenter.submit(p)              // consumes
        predSubmitted += 1
        gate.unlock()
        q.async { [self] in if recs[rec].state == .armed && recs[rec].epoch == p.epoch { recs[rec].state = .submitted } }
    }

    /// timerQ: the deferred real C reaches its time.
    private func fireDeferred() {
        gate.lock()
        let now = hostNow()
        while let p = deferred.first, now >= p.due - 0.0005 {
            deferred.removeFirst()
            if p.epoch == epoch { presenter.submit(p) } else { p.lease.release() }
        }
        if let p = deferred.first {
            realTimer.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, p.due) * 1e9)), repeating: .never, leeway: .nanoseconds(0))
        }
        gate.unlock()
    }

    /// Caller holds gate (on q). Drops armed predictions (they belong to an epoch that is being replaced).
    private func cancelArmedLocked() {
        for t in timers {
            if let p = t.pic { t.pic = nil; finish(t.rec, "superseded"); p.lease.release() }
        }
    }

    /// The current generation epoch ends: slots that never got a ready get their row.
    private func endSlots(_ now: Double) {
        let why = cur.contains(where: { recs[$0].state == .pending && recs[$0].due <= now }) ? noReadyReason() : "not ready"
        for i in cur where recs[i].state == .pending { finish(i, recs[i].due <= now ? why : "superseded") }
        cur.removeAll(keepingCapacity: true)
    }

    /// Round 5 (Astra P2): a slot whose prediction never calls back (Motion fallback, pool, GPU error) is a miss once
    /// its ready deadline (due) plus the q-hop allowance has passed, so it stops holding duplicates.
    private func expireSlots(_ now: Double) {
        guard cur.contains(where: { recs[$0].state == .pending && now > recs[$0].due + Self.hopAllowance }) else { return }
        let why = noReadyReason()
        for i in cur where recs[i].state == .pending && now > recs[i].due + Self.hopAllowance { finish(i, why) }
    }

    /// Motion gives no ready on a deliberate whole-frame hold or a skip; name it from its counters.
    private func noReadyReason() -> String {
        for (k, v) in motion.stats where k.hasPrefix("fallback") {   // skip_* (pool, engine, gpu error, stale) stay real misses
            if v > (motionBase[k] ?? 0) { return "motion \(k)" }
        }
        return "not ready"
    }

    private func newRec() -> Int {
        let i = recNext % recs.count
        recNext += 1
        if recs[i].state != .done { finish(i, "evicted") }
        return i
    }

    private func findRec(_ ep: UInt64, _ due: Double) -> Int? {
        recs.indices.first { recs[$0].state != .done && recs[$0].epoch == ep && abs(recs[$0].due - due) < 1e-6 }
    }

    /// Writes the slot's one trace row and counts its outcome ("" = presented).
    private func finish(_ i: Int, _ reason: String, presented: Double? = nil, commit: (commit: Double, drawableWait: Double)? = nil) {
        let r = recs[i]
        guard r.state != .done else { return }
        recs[i].state = .done
        recs[i].shown = reason.isEmpty || reason == "no presentedTime"
        switch reason {
        case "late": st.missLate += 1
        case "not ready": st.missNotReady += 1
        case "no timer": st.missNoTimer += 1
        case "not presented": st.notPresented += 1
        case "superseded": st.superseded += 1
        case "evicted": st.evicted += 1
        case "", "no presentedTime": break
        case _ where reason.hasPrefix("presenter "): st.notPresented += 1
        default: if reason.hasPrefix("motion ") { st.motionHold += 1 } else { st.otherEnd += 1 }
        }
        var e = Event(srcID: r.srcID, arrival: r.arrival, locked: true, period: r.period, epoch: r.epoch, kind: .predicted,
                      fraction: r.fraction, alpha: r.alpha, due: r.due, ready: r.ready)
        e.presented = presented
        if let commit { e.commit = commit.commit; e.drawableWait = commit.drawableWait }
        e.missReason = reason
        e.motionMs = r.motionMs
        e.audioTrimMs = trimMs
        log.record(e)
    }

    /// Cancel generation now and put the latest real back on screen (R, G off, factor 1).
    private func restoreReal() {
        gate.lock()
        epoch += 1
        cancelArmedLocked()
        presenter.invalidate(epoch)      // lead fix: Presenter drops epochs below the value passed
        motion.invalidate(epoch)         // lead integration: Motion skips slots of older epochs
        for p in deferred { p.lease.release() }; deferred.removeAll()   // lastReal (shown below) is the newest; never revive older ones (Astra P1)
        if var r = lastReal {
            r.lease.retain()
            r.epoch = epoch
            restoredEpoch = epoch; restoredID = r.id
            presenter.submit(r)
        }
        gate.unlock()
        endSlots(hostNow())
        st.restores += 1
    }

    private func traceLock(_ s: Cadence.Step, _ f: Frame) {
        let was = s.from == .locked22 || s.from == .locked11, now = s.verdict.locked
        if now && !was { st.lockGains += 1 }
        if was && !now { st.lockLosses += 1 }
        var e = Event(srcID: f.id, pts: f.pts, arrival: f.arrival, locked: now, period: s.verdict.period, epoch: epoch)
        e.missReason = "cadence \(s.from.rawValue)->\(s.state.rawValue)"
        log.record(e)
    }

    // MARK: reporting

    var counters: [String: Int] {
        q.sync {
            gate.lock(); let sub = predSubmitted, stale = timerStale; gate.unlock()
            let d = det.c
            return [
                "delivered": st.delivered, "distinct": st.distinct, "duplicates": st.duplicates, "dupShown": st.dupShown,
                "dupHeld": st.dupHeld, "dupAfterMidpoint": st.dupAfterMidpoint, "cuts": st.cuts, "notPresented": st.notPresented, "evicted": st.evicted, "phaseNew": d.phaseNew, "dupPhaseNew": d.dupPhaseNew,
                "lockGains": st.lockGains, "lockLosses": st.lockLosses, "predictCalls": st.predictCalls,
                "slotsRequested": st.slotsRequested, "ready": st.ready, "armed": st.armed, "predSubmitted": sub,
                "timerStale": stale, "missLate": st.missLate, "missNotReady": st.missNotReady, "missNoTimer": st.missNoTimer,
                "superseded": st.superseded, "staleReady": st.staleReady, "suppressions": st.suppressions,
                "restores": st.restores, "staleCapture": st.staleCapture, "syphonCalls": st.syphonCalls, "watchdogWarnings": presenter.watchdogFires, "resetRetirements": presenter.resetRetirements, "gpuFailures": presenter.gpuFailures, "verifySkips": st.verifySkips, "whipHolds": st.whipHolds, "faults": st.faults, "motionHold": st.motionHold, "slotOtherEnd": st.otherEnd, "skipUnlocked": st.skipUnlocked, "skipCut": st.skipCut, "skipGap": st.skipGap,
                "skipSuppressed": st.skipSuppressed, "skipNoPrev": st.skipNoPrev, "realShown": st.realShown,
                "predShown": st.predShown, "noPresentedTime": st.noPresentedTime,
                "droppedSlots": d.droppedSlots, "phaseFlips": d.phaseFlips, "latePromotions": d.latePromotions,
                "staticFrames": d.staticFrames, "timeResets": d.timeResets,
            ]
        }
    }

    /// HUD text: counters only, one q.sync, no dictionary, no sorting (safe at 4 Hz on a live pipeline).
    /// Round 5: the runbook numbers (TOMORROW step 3): rolling real arrival->presented p50/p99 over the last 240 real
    /// frames with a measured presentedTime (window resets on S), frames without presentedTime, misses, watchdog
    /// retires. The window is copied under q and sorted on the caller.
    var hudLine: String {
        let (line, win) = q.sync { () -> (String, [Double]) in
            gate.lock(); let sub = predSubmitted; gate.unlock()
            let now = hostNow(), shown = st.realShown + st.predShown, dt = now - rateMark.t
            if dt >= 1 {
                if rateMark.t > 0 {
                    rates = (Double(st.delivered - rateMark.delivered) / dt, Double(st.distinct - rateMark.distinct) / dt,
                             Double(shown - rateMark.shown) / dt, evenAll > 0 ? 100 * Double(evenHit) / Double(evenAll) : .nan)
                }
                rateMark = (now, st.delivered, st.distinct, shown); evenHit = 0; evenAll = 0
            }
            let hz = presenter.measuredRefresh > 0 ? 1 / presenter.measuredRefresh : 0
            let top = String(format: "CARD %dx%d at %.0f Hz | GAME %.1f fps | SHOWN %.0f fps (%@ evenly paced) | SCREEN %.0f Hz %@ | %@\n",
                             srcW, srcH, rates.cap, rates.game, rates.screen, rates.even.isNaN ? "--" : String(format: "%.0f%%", rates.even), hz,
                             HDR.display ? "HDR " + presenter.edrLabel : "SDR", interpOn ? "INTERPOLATE (I)" : "PREDICT (I)")
            let miss = st.missLate + st.missNotReady + st.missNoTimer + st.notPresented
            let l = "real \(st.realShown) pred \(st.predShown)/\(sub) misses \(miss) holds \(st.motionHold) " +
                "no presentedTime \(st.noPresentedTime - hudNoPT) retired \(presenter.resetRetirements) gpu fail \(presenter.gpuFailures) " +
                "| \(det.state.rawValue) gen \(genOn ? factor : 1)x motion \(String(format: "%.1f", motion.lastMotionMs)) ms " +
                "trim \(String(format: "%.0f", trimMs)) ms"
            return (top + "\u{1}" + l, latHUD.values)
        }
        let parts = line.split(separator: "\u{1}", maxSplits: 1).map(String.init)
        let (top, rest) = (parts[0], parts.count > 1 ? parts[1] : "")
        let s = win.sorted()
        guard !s.isEmpty else { return top + "real arrival->presented n/a | " + rest }
        func at(_ p: Double) -> Double { s[Int((Double(s.count - 1) * p).rounded())] * 1000 }
        return top + String(format: "real arrival->presented p50 %.2f p99 %.2f ms (n=%d) | ", at(0.5), at(0.99), s.count) + rest
    }

    var summary: String {
        let k = counters
        return q.sync {
            func pct(_ r: MedianRing) -> String {
                let s = r.values.sorted()
                guard !s.isEmpty else { return "n/a" }
                func at(_ p: Double) -> Double { s[Int((Double(s.count - 1) * p).rounded())] * 1000 }
                return String(format: "p50 %.2f p99 %.2f max %.2f ms (n=%d)", at(0.5), at(0.99), s.last! * 1000, s.count)
            }
            func n(_ key: String) -> Int { k[key] ?? 0 }
            let misses = n("missLate") + n("missNotReady") + n("missNoTimer") + n("notPresented") + n("motionHold")
            return """
            pipeline: delivered \(n("delivered")) distinct \(n("distinct")) duplicates \(n("duplicates")) (shown as real \(n("dupShown")), \
            held for a prediction \(n("dupHeld")), after own midpoint \(n("dupAfterMidpoint")) must be 0) cuts \(n("cuts")) static \(n("staticFrames")) phase-new \(n("phaseNew")) dup-phase-new \(n("dupPhaseNew")) \
            state \(det.state.rawValue) period \(String(format: "%.2f", det.period * 1000)) ms
              lock gains \(n("lockGains")) losses \(n("lockLosses")) suppressions \(n("suppressions")) verify skips \(n("verifySkips")) whip holds \(n("whipHolds")) restores \(n("restores")) \
            | dropped slots \(n("droppedSlots")) phase flips \(n("phaseFlips")) late promotions \(n("latePromotions"))
              predict calls \(n("predictCalls")) slots \(n("slotsRequested")) ready \(n("ready")) armed \(n("armed")) \
            submitted \(n("predSubmitted")) shown \(n("predShown"))
              misses \(misses): late \(n("missLate")) not ready \(n("missNotReady")) motion hold/skip \(n("motionHold")) no timer \(n("missNoTimer")) not presented \(n("notPresented")) \
            | superseded \(n("superseded")) stale ready \(n("staleReady")) timer stale \(n("timerStale")) evicted \(n("evicted"))
              skipped: unlocked \(n("skipUnlocked")) cut \(n("skipCut")) gap \(n("skipGap")) suppressed \(n("skipSuppressed"))
              real shown \(n("realShown")) predicted shown \(n("predShown")) no presentedTime \(n("noPresentedTime")) \
            watchdog warnings \(n("watchdogWarnings")) reset retirements \(n("resetRetirements")) gpu failures \(n("gpuFailures")) stale captures \(n("staleCapture"))
              syphon publish calls (real; generated-mode predictions counted by StreamOut) \(n("syphonCalls")) | \(stream?.stats ?? "syphon off")
              real arrival->presented \(pct(latReal))
              predicted arrival->presented \(pct(latPred))
              predicted due->presented \(pct(latePred))
            """
        }
    }

    // MARK: - Selftest (pure detector logic; no GPU, no other components)

    static func cadenceSelftest() -> Bool {
        var ok = true
        func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); ok = false } }
        let P = 1001.0 / 60000, NEW = 5.0, DUP = 0.05
        typealias R = (new: Bool, state: Cadence.State, flags: Cadence.Flags, eligible: Bool)

        final class H {
            var det = Cadence(); var t = 0.0; var lastNew = 0.0
            init(_ t0: Double = 0) { t = t0; _ = det.step(t0, 255); lastNew = t0 }
            func feed(_ pat: [(Int, Double)], slot: Double) -> [R] {
                pat.map { n, d -> R in
                    t += Double(n) * slot
                    let s = det.step(t, d)
                    var el = false
                    if s.verdict.distinct {
                        el = Pipeline.shouldGenerate(s.verdict, gap: t - lastNew, factor: 2, enabled: true, suppressed: false)
                        lastNew = t
                    }
                    return (s.verdict.distinct, s.state, s.flags, el)
                }
            }
        }
        let lock: [(Int, Double)] = Array([(1, NEW), (1, DUP)].repeated(30))

        print("cadence selftest")
        // 1. clean 2:2
        do {
            let h = H(); let r = h.feed(lock, slot: P)
            check(r.map(\.new) == Array([true, false].repeated(30)), "2:2 clean: verdicts")
            check(r[..<8].allSatisfy { $0.state == .unknown } && r[8...].allSatisfy { $0.state == .locked22 }, "2:2 clean: locked at the 9th diff")
            check(h.det.c.phaseFlips == 0 && h.det.c.stateChanges == 1, "2:2 clean: counters")
            check(abs(h.det.period - 2 * P) < 1e-9, "2:2 clean: period \(h.det.period)")
            check(r[9...].filter(\.new).allSatisfy(\.eligible) && !r[..<8].contains { $0.eligible }, "2:2 clean: generate only when locked")
            print("  1 clean 2:2 ok (locked at diff 9, period \(String(format: "%.3f", h.det.period * 1000)) ms)")
        }
        // 2a. dropped first copy: phase flips, lock kept, the broken pairs are not predicted
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed([(2, NEW), (1, NEW), (1, DUP)] + Array([(1, NEW), (1, DUP)].repeated(20)), slot: P)
            check(r[..<3].map(\.new) == [true, true, false], "drop a: verdicts by content")
            check(r[0].flags.contains(.gap) && r[1].flags.contains(.phaseFlip), "drop a: flags")
            check(h.det.c.droppedSlots == 1 && h.det.c.phaseFlips == 1, "drop a: counters")
            check(r.allSatisfy { $0.state == .locked22 }, "drop a: lock kept")
            check(!r[0].eligible && !r[1].eligible && r[3].eligible, "drop a: 3-slot and 1-slot pairs skipped, next pair predicted")
            print("  2a drop (first copy) ok")
        }
        // 2b. dropped second copy: no flip
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed([(1, NEW), (2, NEW), (1, DUP)] + Array([(1, NEW), (1, DUP)].repeated(20)), slot: P)
            check(r[..<3].map(\.new) == [true, true, false], "drop b: verdicts")
            check(h.det.c.droppedSlots == 1 && h.det.c.phaseFlips == 0 && r.allSatisfy { $0.state == .locked22 }, "drop b: counters/lock")
            check(r[0].eligible && r[1].eligible && r[3].eligible, "drop b: 2-slot pair across the dropped copy is still one game frame")
            print("  2b drop (second copy) ok")
        }
        // 3. 60-distinct menu after a lock, then back to 2:2
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed(Array(repeating: (1, NEW), count: 60), slot: P)
            check(r.allSatisfy(\.new), "60 fps: every frame new")
            let fp = r.firstIndex { $0.state == .pass60 }
            check(fp == 7, "60 fps: PASSTHROUGH_60 at the 8th frame, got \(fp.map { $0 + 1 } ?? -1)")
            check(r[0].eligible && !r[1...].contains { $0.eligible }, "60 fps: only the last 2-slot pair is predicted, no 1-slot pair ever")
            let r2 = h.feed(Array([(1, DUP), (1, NEW)].repeated(30)), slot: P)
            let tu = r2.firstIndex { $0.state == .unknown }, rl = r2.firstIndex { $0.state == .locked22 }
            check(tu == 6 && rl == 14, "60 -> 2:2: UNKNOWN at 7th, LOCKED at 15th, got \(tu.map { $0 + 1 } ?? -1), \(rl.map { $0 + 1 } ?? -1)")
            print("  3 60-distinct after lock ok (pass60 at frame 8, relock at 15)")
        }
        // 4. static scene, then motion resumes
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed(Array(repeating: (1, 0.0), count: 300), slot: P)
            check(!r.contains { $0.new } && r.allSatisfy { $0.state == .locked22 }, "static: all dup, state frozen")
            check(h.det.c.staticFrames == 297, "static: staticFrames \(h.det.c.staticFrames)")
            let r2 = h.feed(Array([(1, NEW), (1, DUP)].repeated(10)), slot: P)
            check(r2.map(\.new) == Array([true, false].repeated(10)) && r2.allSatisfy { $0.state == .locked22 }, "static: resumes at once")
            check(h.det.c.phaseFlips <= 1 && h.det.c.stateChanges == 1, "static: counters")
            check(!r2[0].eligible && r2[2].eligible, "static: first pair after static skipped (gap), then predicted")
            print("  4 static ok")
        }
        // 5. scene cut
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let th = h.det.thresholds()
            let r = h.feed([(1, 60.0)], slot: P)
            check(r[0].new && r[0].flags.contains(.sceneCut) && h.det.c.sceneCuts == 1 && !r[0].eligible, "cut: flagged, held")
            check(h.det.thresholds()! == th!, "cut: thresholds unchanged")
            let r2 = h.feed([(1, DUP), (1, NEW), (1, DUP)], slot: P)
            check(r2.map(\.new) == [false, true, false] && r2.allSatisfy { $0.state == .locked22 } && r2[1].eligible, "cut: cadence continues")
            print("  5 cut ok")
        }
        // 6. sustained 3:2-like cadence leaves the lock, never PASSTHROUGH_60
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed(Array([(1, NEW), (1, DUP), (1, DUP), (1, NEW), (1, DUP)].repeated(24)), slot: P)
            check(r.map(\.new) == Array([true, false, false, true, false].repeated(24)), "3:2: verdicts follow content")
            let left = r.firstIndex { $0.state != .locked22 }
            check(left == 27, "3:2: leaves lock at the 28th frame, got \(left.map { $0 + 1 } ?? -1)")
            check(r[(left ?? 0)...].allSatisfy { $0.state == .unknown && !$0.eligible }, "3:2: UNKNOWN after, no generation")
            print("  6 sustained 3:2 ok (unlocks at frame 28)")
        }
        // 7. a single 3:2 hiccup keeps the lock; only the 3-slot pair is skipped
        do {
            let h = H(); _ = h.feed(lock, slot: P)
            let r = h.feed([(1, NEW), (1, DUP), (1, DUP), (1, NEW), (1, DUP)] + Array([(1, NEW), (1, DUP)].repeated(10)), slot: P)
            check(r.map(\.new) == [true, false, false, true, false] + Array([true, false].repeated(10)), "hiccup: verdicts")
            check(r.allSatisfy { $0.state == .locked22 }, "hiccup: lock kept")
            check(r[0].eligible && !r[3].eligible && r[5].eligible, "hiccup: 3-slot pair skipped")
            print("  7 single 3:2 hiccup ok")
        }
        // 8. 1:1 at 30 Hz slots: lock after 8 single-slot intervals; a static repeat and a drop keep it
        do {
            let S = 2 * P
            let h = H(); let r = h.feed(Array(repeating: (1, NEW), count: 30), slot: S)
            check(r.allSatisfy(\.new), "1:1: every frame distinct")
            check(r[..<7].allSatisfy { $0.state == .unknown } && r[7...].allSatisfy { $0.state == .locked11 }, "1:1: locked at the 8th interval")
            check(!r[..<7].contains { $0.eligible } && r[7...].allSatisfy(\.eligible), "1:1: generate only when locked")
            check(abs(h.det.period - S) < 1e-9, "1:1: period \(h.det.period)")
            let r2 = h.feed(Array(repeating: (1, 0.0), count: 20) + Array(repeating: (1, NEW), count: 4), slot: S)
            check(!r2[..<20].contains { $0.new } && r2.allSatisfy { $0.state == .locked11 }, "1:1 static: dup, lock frozen")
            check(!r2[20].eligible && r2[21].eligible, "1:1 static: pair across the repeat skipped")
            let r3 = h.feed([(2, NEW), (1, NEW), (1, NEW)], slot: S)
            check(r3.allSatisfy { $0.state == .locked11 } && !r3[0].eligible && r3[1].eligible, "1:1 drop: lock kept, gap pair skipped")
            let r4 = h.feed(Array([(1, NEW), (2, NEW)].repeated(6)), slot: S)
            check(r4.last!.state == .unknown, "1:1 irregular (20 fps): unlocks")
            print("  8 1:1 at 30 Hz ok")
        }
        // 9. genuine 60-distinct input from cold start: must never generate
        do {
            let h = H(); let r = h.feed(Array(repeating: (1, NEW), count: 120), slot: P)
            check(r.allSatisfy(\.new) && !r.contains { $0.eligible || $0.state == .locked22 }, "60-distinct: no lock, no generation")
            check(r.last!.state == .pass60, "60-distinct: PASSTHROUGH_60")
            print("  9 60-distinct cold start ok (no generation)")
        }
        // 10. low-motion 2:2 with encoded duplicates (colourA-like): dups 0.1-0.8 (median ~0.3), distinct 1.0-3 after a clean lock.
        //     The global noise floor alone (lo ~2.5) would call every distinct frame a duplicate; the dup-phase rule must not.
        do {
            let dups = [0.1, 0.2, 0.3, 0.15, 0.25, 0.4, 0.6, 0.8], hiNew = [13.0, 14.0, 15.0], loNew = [1.0, 2.0, 3.0, 1.5, 1.2]
            let h = H()
            let r0 = h.feed((0..<30).flatMap { [(1, hiNew[$0 % 3]), (1, dups[$0 % 8])] }, slot: P)
            check(r0.map(\.new) == Array([true, false].repeated(30)), "low motion: clean lock first")
            let th = h.det.thresholds()?.lo ?? 0
            let r = h.feed((0..<40).flatMap { [(1, loNew[$0 % 5]), (1, dups[($0 + 3) % 8])] }, slot: P)
            check(r.map(\.new) == Array([true, false].repeated(40)), "low motion: every distinct frame found, every dup kept dup")
            if r.map(\.new) != Array([true, false].repeated(40)) { for (j, x) in r.enumerated() where x.new != (j % 2 == 0) { print("    frame \(j) new=\(x.new) state=\(x.state) flags=\(x.flags.rawValue)") } }
            check(r.allSatisfy { $0.state == .locked22 } && r.filter(\.new).allSatisfy(\.eligible), "low motion: lock kept, pairs predicted")
            check(th > 1.0 && h.det.c.phaseNew > 0, "low motion: noise floor lo \(th) above the distinct MADs, phase-new used \(h.det.c.phaseNew)")
            print(String(format: "  10 low-motion 2:2 ok (noise lo %.2f, phase-new %d of 40)", th, h.det.c.phaseNew))
        }
        // 11. slow 60-distinct content after a 2:2 lock (menu, slow pan): low MAD at BOTH phases. Every frame must be
        //     distinct (shown as real); the duplicate-phase ones must not feed the duplicate statistics.
        do {
            let dups = [0.1, 0.2, 0.3, 0.15, 0.25, 0.4, 0.6, 0.8]
            let h = H()
            _ = h.feed((0..<30).flatMap { [(1, 14.0), (1, dups[$0 % 8])] }, slot: P)
            let r = h.feed(Array(repeating: (1, 1.5), count: 24), slot: P)
            check(r.allSatisfy(\.new), "slow 60: every frame distinct, got \(r.map(\.new))")
            check(h.det.c.dupPhaseNew > 0, "slow 60: duplicate-phase rule used \(h.det.c.dupPhaseNew)")
            check(!r[1...].contains { $0.eligible }, "slow 60: 1-slot pairs never predicted")
            print("  11 slow 60-distinct after lock ok (dup-phase rule \(h.det.c.dupPhaseNew), state \(r.last!.state.rawValue))")
        }
        // 13. verify policy: a bad verdict skips one frame; 2 bad within the last 4 verdicts pause; nil is not a verdict.
        do {
            var b: UInt8 = 0
            let seq: [Bool?] = [false, true, false, nil, false, false, false, true, true, true, true, false, true, false]
            let got = seq.map { Pipeline.verifyPolicy($0, &b) }
            // 2 bad of the last 4 pause (alternating good/bad pauses too); a window older than 4 verdicts forgets.
            let want: [VerifyAction] = [.skipNext, .none, .pause, .none, .skipNext, .pause, .skipNext, .none, .none, .none,
                                        .none, .skipNext, .none, .pause]
            check(got == want, "verify policy: \(got)")
            print("  13 verify policy ok")
        }
        // 14. hold rule with a late Presenter outcome (Astra r5/r6 P1). There is no age-based retirement any more
        //     (round 7 removed sweep()): a submitted midpoint holds same-epoch duplicates until the Presenter decides.
        //     Outcome at +80 ms and at +1300 ms (a reset attachment slower than the old 1 s sweep), shown or discarded.
        do {
            var all = true
            for resolve in [0.080, 1.300] {
                for shownOutcome in [true, false] {
                    var st = SlotState.submitted, shown = false
                    for t in stride(from: 0.0025, through: 1.6, by: 1.0 / 60) {
                        if t > resolve { st = .done; shown = shownOutcome }
                        let holds = Pipeline.slotHolds(st, shown: shown)
                        // before the outcome: always held; after: held iff the midpoint was shown
                        if holds != (t <= resolve || shownOutcome) { all = false }
                    }
                }
            }
            check(all, "late outcome: duplicates held until the Presenter decides, then held iff shown")
            print("  14 hold rule with outcome at +80 ms and +1.3 s, shown and discarded ok")
        }
        // 12. host seconds -> DispatchTime deadline agree (slot timers)
        do {
            let a = DispatchTime(uptimeNanoseconds: UInt64(hostNow() * 1e9)).uptimeNanoseconds
            let b = DispatchTime.now().uptimeNanoseconds
            let err = abs(Double(b) - Double(a)) / 1e6
            check(err < 1, "clock: hostNow vs DispatchTime differ \(err) ms")
            print(String(format: "  12 hostNow vs DispatchTime: %.4f ms", err))
        }
        print(ok ? "cadence selftest ok: 14 cases" : "cadence selftest FAILED")
        return ok
    }
}

private extension Array {
    func repeated(_ n: Int) -> [Element] { (0..<n).flatMap { _ in self } }
}


// MARK: - P key snapshots (lead, 2026-11-29): the next N on-screen pictures, in order, as PNG. Under --hdr-display the
// pictures hold PQ values; a tone-mapped half-size preview is written next to each raw PNG.
final class Snapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var left = 0, index = 0, dir = "", stamp = ""
    private lazy var queue: MTLCommandQueue? = GPU.shared.makeQueue("snapshot")
    private let io = DispatchQueue(label: "snapshot.io", qos: .utility)

    func arm(_ n: Int, dir d: String) {
        let f = DateFormatter(); f.dateFormat = "HHmmss"
        lock.lock(); left = n; index = 0; dir = d + "/snapshots"; stamp = f.string(from: Date()); lock.unlock()
        try? FileManager.default.createDirectory(atPath: d + "/snapshots", withIntermediateDirectories: true)
        fputs("snapshot: saving the next \(n) on-screen pictures to \(d)/snapshots\n", stderr)
    }

    /// Called by Pipeline.shown on the presenter queue while the Presenter owns the lease.
    func offer(_ p: Picture) {
        lock.lock()
        guard left > 0 else { lock.unlock(); return }
        left -= 1; index += 1
        let name = String(format: "%@/%@_%d_%@_id%llu_alpha%.2f", dir, stamp, index, p.kind == .real ? "REAL" : "PREDICTED", p.id, p.alpha)
        lock.unlock()
        let t = p.texture, rowBytes = t.width * 4
        guard t.pixelFormat == .bgra8Unorm, let q = queue, let buf = q.device.makeBuffer(length: rowBytes * t.height, options: .storageModeShared),
              let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
        p.lease.retain()
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: t.width, height: t.height, depth: 1), to: buf, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * t.height)
        blit.endEncoding()
        let (w, h) = (t.width, t.height)
        cb.addCompletedHandler { [io] _ in
            p.lease.release()
            io.async {
                let px = buf.contents().assumingMemoryBound(to: UInt8.self)
                Snapshot.png(px, w, h, rowBytes, name + ".png")
                if HDR.display {   // PQ BT.2020 in the texture: half-size SDR preview with the player's own curve
                    let (hw, hh) = (w / 2, h / 2)
                    var out = [UInt8](repeating: 255, count: hw * hh * 4)
                    for y in 0..<hh { for x in 0..<hw {
                        let i = (2 * y * rowBytes) + 2 * x * 4
                        let e = SIMD3<Float>(Float(px[i + 2]), Float(px[i + 1]), Float(px[i])) / 255
                        let s = HDR.toSDR(e, transfer: 1, peak: HDR.peak, white: HDR.white)
                        let o = (y * hw + x) * 4
                        out[o] = UInt8(min(255, max(0, s.z * 255))); out[o + 1] = UInt8(min(255, max(0, s.y * 255))); out[o + 2] = UInt8(min(255, max(0, s.x * 255)))
                    } }
                    out.withUnsafeMutableBufferPointer { Snapshot.png($0.baseAddress!, hw, hh, hw * 4, name + "_sdrpreview.png") }
                }
                fputs("snapshot: wrote \(name).png\n", stderr)
            }
        }
        cb.commit()
    }

    private static func png(_ px: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int, _ rowBytes: Int, _ path: String) {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(data: px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info.rawValue), let img = ctx.makeImage(),
              let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    }
}
