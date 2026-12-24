    private struct Stats {
        var delivered = 0, distinct = 0, duplicates = 0, dupShown = 0, dupHeld = 0, cuts = 0, lockGains = 0, lockLosses = 0
        var predictCalls = 0, slotsRequested = 0, ready = 0, armed = 0
        var missLate = 0, missNotReady = 0, missNoTimer = 0, notPresented = 0, superseded = 0, staleReady = 0, evicted = 0
        var suppressions = 0, restores = 0
        var skipUnlocked = 0, skipCut = 0, skipGap = 0, skipSuppressed = 0, skipNoPrev = 0
        var realShown = 0, predShown = 0, noPresentedTime = 0
    }
    /// One prediction slot from request to its single trace row. pending: asked Motion; armed: timer set;
    /// submitted: handed to the Presenter; done: row written.
    private enum SlotState { case pending, armed, submitted, done }
    private struct SlotRec {
        var epoch: UInt64 = 0, srcID: UInt64 = 0
        var arrival = 0.0, period = 0.0, fraction = 0.0, due = 0.0, alpha = 0.0, ready = 0.0, motionMs = 0.0
        var state = SlotState.done
    }
    private final class SlotTimer {
        let source: DispatchSourceTimer; var pic: Picture?; var rec = 0
        init(_ s: DispatchSourceTimer) { source = s }
    }

    // q state
    private var det = Cadence()
    private var prevDistinct: Frame?
    private var lastReal: Picture?            // one retained reference, for R / gen-off restore
    private var restoredEpoch: UInt64 = 0
    private var genOn: Bool
    private var factor: Int
    private var strength: Double
    private var trimMs: Double
    private var suppressedUntil = -Double.infinity
    private var generatedForPrev = false
    private var stopped = false
    private var recs = [SlotRec](repeating: SlotRec(), count: 64)
    private var recNext = 0
    private var cur: [Int] = []               // slot records of the current generation epoch
    private var slotEpoch: UInt64 = 0         // epoch for which predict() was last issued
    private var epochArrival = 0.0            // arrival of the current epoch's distinct frame
    private var st = Stats()
    private var ptsIDs = [UInt64](repeating: .max, count: 64), ptsVals = [Double](repeating: 0, count: 64)
    private var vRing = MedianRing(32)
    private var lastVTime = 0.0
    private var latReal = MedianRing(8192), latPred = MedianRing(8192), latePred = MedianRing(8192)

    // gate state (shared with timerQ)
    private let gate = NSLock()
    private var epoch: UInt64 = 0
    private var timers: [SlotTimer] = []
    private var predSubmitted = 0, timerStale = 0

    init(_ c: Config, video: Video, motion: Motion, present: Presenter, stream: StreamOut?, audio: AudioOut?, log: Trace) {
        self.c = c; self.video = video; self.motion = motion; self.presenter = present
        self.stream = stream; self.audio = audio; self.log = log
        genOn = c.gen > 1
        factor = c.gen > 1 ? c.gen : 2
        strength = c.strength
        trimMs = c.audioTrimMs
        cur.reserveCapacity(4)
        for i in 0..<8 {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: timerQ)
            t.setEventHandler { [weak self] in self?.fire(i) }
            t.resume()
            timers.append(SlotTimer(t))
        }
    }

    // MARK: inputs

    func ingest(_ f: Frame) {
        video.prepare(f) { [weak self] pic, mad in
            guard let self else { pic.lease.release(); return }
            self.q.async { self.onPrepared(f, pic, mad) }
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
            case .toggleSync, .toggleHUD: presenter.apply(a)
            case .audioTrim(let ms): trimMs += ms; audio?.trim(ms / 1000)
            case .quit: break
            }
        }
    }

    func stop() {
        q.sync {
            guard !stopped else { return }
            stopped = true
            gate.lock()
            epoch += 1
            cancelArmedLocked()
            gate.unlock()
            for t in timers { t.source.cancel() }
            lastReal?.lease.release(); lastReal = nil
            prevDistinct = nil
            cur.removeAll(keepingCapacity: true)
        }
    }

    /// Presenter `shown` target. Does not own a reference: reads fields only.
    func shown(_ p: Picture, _ presented: Double?) {
        let kind = p.kind, ep = p.epoch, id = p.id, arrival = p.arrival, due = p.due, ready = p.ready
        let fraction = p.fraction, alpha = p.alpha
        q.async { [self] in
            if kind == .real { st.realShown += 1 } else { st.predShown += 1 }
            if presented == nil { st.noPresentedTime += 1 }
            if kind == .predicted {
                // The slot's single trace row (fraction = k/f as requested, not Motion's strength-scaled value).
                if let i = findRec(ep, due) { finish(i, presented == nil ? "no presentedTime" : "", presented: presented) }
                if let pr = presented { latPred.push(pr - arrival); latePred.push(pr - due) }
                return
            }
            var e = Event(srcID: id, arrival: arrival, epoch: ep, kind: kind, fraction: fraction, alpha: alpha, due: due, ready: ready)
            e.presented = presented
            e.audioTrimMs = trimMs
            log.record(e)
            guard let pr = presented, ep != restoredEpoch || due > epochArrival else { return }
            latReal.push(pr - arrival)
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

    private func onPrepared(_ f: Frame, _ pic: Picture, _ mad: Double) {
        if stopped { pic.lease.release(); return }
        let s = det.step(f.arrival, mad)
        let v = s.verdict
        st.delivered += 1
        if st.delivered == 1 { motion.prewarm(width: CVPixelBufferGetWidth(f.image), height: CVPixelBufferGetHeight(f.image)) }  // lead integration
        if s.flags.contains(.stateChange) { traceLock(s, f) }
        if v.cut { st.cuts += 1 }
        let now = hostNow()
        sweep(now)
        var ev = Event(srcID: f.id, pts: f.pts, arrival: f.arrival, distinct: v.distinct, locked: v.locked, cut: v.cut,
                       period: v.period, epoch: epoch, kind: .real, due: f.arrival, ready: pic.ready)
        ev.audioTrimMs = trimMs
        ev.audioUnderruns = audio?.underruns ?? 0
        let k = Int(f.id % 64)
        guard v.distinct else {
            st.duplicates += 1
            // A duplicate is skipped only inside an epoch we predicted for, before its period ends (the 2:2 midpoint
            // the prediction replaces). Otherwise it is shown as a real picture of the same epoch: no frame the
            // detector misjudges as a duplicate is ever lost, and Syphon keeps capture rate.
            let held = slotEpoch == epoch && f.arrival < epochArrival + v.period - 0.25 * det.slot
            if held {
                st.dupHeld += 1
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
                stream?.publish(p)
                lastReal?.lease.release()
                lastReal = p
                ptsIDs[k] = f.id; ptsVals[k] = f.pts
            }
            log.record(ev)
            return
        }
        st.distinct += 1

        // Real wins: new epoch, invalidate older work, show B now.
        var p = pic
        p.due = f.arrival
        gate.lock()
        epoch += 1
        cancelArmedLocked()
        presenter.invalidate(epoch)      // lead fix: Presenter drops epochs below the value passed
        motion.invalidate(epoch)         // lead integration: Motion skips slots of older epochs
        p.epoch = epoch
        p.lease.retain()                 // our lastReal reference
        presenter.submit(p)              // consumes the callback's reference
        gate.unlock()
        stream?.publish(p)
        lastReal?.lease.release()
        lastReal = p
        epochArrival = f.arrival
        endSlots(now)
        ptsIDs[k] = f.id; ptsVals[k] = f.pts
        ev.epoch = epoch
        log.record(ev)

        // Verify the previous pair's full-step forecast against this C.
        if let ok = motion.verify(f), !ok, c.verify, generatedForPrev, now >= suppressedUntil {
            suppressedUntil = now + 1
            st.suppressions += 1
            let from = det.state
            det.dropLock()
            if from != det.state { st.lockLosses += 1 }
            var e = Event(srcID: f.id, arrival: f.arrival, epoch: epoch); e.missReason = "suppress 1s (verify)"
            log.record(e)
        }

        let gap = prevDistinct.map { f.arrival - $0.arrival }
        let suppressed = now < suppressedUntil
        generatedForPrev = false
        if Self.shouldGenerate(v, gap: gap, factor: factor, enabled: genOn, suppressed: suppressed), let a = prevDistinct {
            let fN = Double(factor)
            let mult = c.strength > 0 ? strength / c.strength : 0
            var slots: [(fraction: Double, due: Double)] = []
            slots.reserveCapacity(factor - 1)
            for k in 1..<factor {
                let fr = Double(k) / fN, due = f.arrival + Double(k) * v.period / fN
                slots.append((fr * mult, due))
                let i = newRec()
                recs[i] = SlotRec(epoch: epoch, srcID: f.id, arrival: f.arrival, period: v.period, fraction: fr, due: due, state: .pending)
                cur.append(i)
            }
            slotEpoch = epoch
            st.predictCalls += 1; st.slotsRequested += factor - 1
            generatedForPrev = true
            motion.predict(a, f, epoch: epoch, slots: slots) { [weak self] pic in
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
        if hostNow() > p.due + 0.002 { finish(i, "late"); p.lease.release(); return }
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

    /// Caller holds gate (on q). Drops armed predictions (they belong to an epoch that is being replaced).
    private func cancelArmedLocked() {
        for t in timers {
            if let p = t.pic { t.pic = nil; finish(t.rec, "superseded"); p.lease.release() }
        }
    }

    /// The current generation epoch ends: slots that never got a ready get their row.
    private func endSlots(_ now: Double) {
        for i in cur where recs[i].state == .pending { finish(i, recs[i].due <= now ? "not ready" : "superseded") }
        cur.removeAll(keepingCapacity: true)
    }

    /// Submitted slots the Presenter never reported as shown (dropped from its mailbox) get their row.
    private func sweep(_ now: Double) {
        for i in recs.indices where recs[i].state == .submitted && recs[i].due < now - 0.25 { finish(i, "not presented") }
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
    private func finish(_ i: Int, _ reason: String, presented: Double? = nil) {
        let r = recs[i]
        guard r.state != .done else { return }
        recs[i].state = .done
        switch reason {
        case "late": st.missLate += 1
        case "not ready": st.missNotReady += 1
        case "no timer": st.missNoTimer += 1
        case "not presented": st.notPresented += 1
        case "superseded": st.superseded += 1
        case "evicted": st.evicted += 1
        default: break
        }
        var e = Event(srcID: r.srcID, arrival: r.arrival, locked: true, period: r.period, epoch: r.epoch, kind: .predicted,
                      fraction: r.fraction, alpha: r.alpha, due: r.due, ready: r.ready)
        e.presented = presented
        e.missReason = reason
        e.motionMs = r.motionMs
        e.audioTrimMs = trimMs
        log.record(e)
    }

