// Tests.swift (owner: Sonnet). `PS5Player --test unit|quality|replay|soak|colourcheck [options]`.
// Uses the production components (Video, Motion, Pipeline, Presenter headless, StreamOut, FileSource, Trace);
// the only test double is the synthetic GPU load. Every test prints PASS/FAIL lines and ends with "RESULT: PASS|FAIL";
// a failing test exits with status 1. Outputs go under c.out/<test>/...
//
// Build flag: the integrated build must define PLAYER_INTEGRATED (swiftc -D PLAYER_INTEGRATED). Without it the block
// below supplies compile-time stand-ins for the test hooks other owners add (selftests, Motion.forecastSync/stats,
// Pipeline.summary/counters, Video.dropped, FileSource.stats, AudioOut.status, Presenter.presentedIsSimulated) so this file typechecks against the frozen stubs.
// With it, those members must exist in their owners' files with exactly these signatures.
import AppKit
import AVFoundation
import CoreText
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers

#if !PLAYER_INTEGRATED
private func notIntegrated(_ what: String) -> Bool { print("  \(what): not integrated (shim; build with -D PLAYER_INTEGRATED)"); return false }
extension Motion {
    static func selftest() -> Bool { notIntegrated("Motion.selftest") }
    func forecastSync(_ a: Frame, _ b: Frame, alpha: Double) -> MTLTexture? { nil }
    var stats: [String: Int] { [:] }
}
extension Pipeline {
    static func cadenceSelftest() -> Bool { notIntegrated("Pipeline.cadenceSelftest") }
    var summary: String { "" }
    var counters: [String: Int] { [:] }
}
extension Video {
    static func selftest() -> Bool { notIntegrated("Video.selftest") }
    static func hdrSelftest() -> Bool { notIntegrated("HDR.selftest") }
    var dropped: Int { 0 }
}
extension Presenter {
    static func selftest() -> Bool { notIntegrated("Presenter.selftest") }
    var presentedIsSimulated: Bool { true }
}
extension AudioOut {
    static func selftest() -> Bool { notIntegrated("AudioOut.selftest") }
    var status: String { "" }
}
extension FileSource { var stats: String { "" } }
#endif

enum Tests {
    static func run(_ name: String, config c: Config) throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let ok: Bool
        switch name {
        case "noop": print("noop: ok"); ok = true
        case "unit": ok = unit()
        case "quality": ok = try quality(c)
        case "replay": ok = try replay(c)
        case "soak": ok = try soak(c)
        case "matrix": ok = try matrix(c)
        case "colourcheck", "colorcheck": ok = try colourcheck(c)
        default: throw PlayerError.usage("unknown test '\(name)' (noop, unit, quality, replay, soak, matrix, colourcheck)")
        }
        print(ok ? "RESULT: PASS" : "RESULT: FAIL")
        fflush(stdout)
        if !ok { exit(1) }
    }

    // MARK: - unit

    private static func unit() -> Bool {
        // Fixtures assume the default HDR settings (auto, 1000, 203) whatever --hdr flags were given.
        let savedHDR = (HDR.mode, HDR.peak, HDR.white, HDR.display)
        HDR.mode = .auto; HDR.peak = 1000; HDR.white = 203; HDR.display = false
        defer { (HDR.mode, HDR.peak, HDR.white, HDR.display) = savedHDR }
        var failed = 0
        func t(_ name: String, _ f: () -> Bool) {
            print("RUN   \(name)")
            let t0 = hostNow()
            let ok = f()
            print("\(ok ? "PASS" : "FAIL")  \(name) (\(fmt((hostNow() - t0) * 1000, 0)) ms)")
            if !ok { failed += 1 }
        }
        t("Motion.selftest", Motion.selftest)
        t("Pipeline.cadenceSelftest", Pipeline.cadenceSelftest)
        t("Video.selftest", Video.selftest)
        t("HDR.selftest (PQ 10-bit: real and predicted frames tone mapped alike)", Video.hdrSelftest)
        t("Presenter.selftest", Presenter.selftest)
        t("AudioOut.selftest", AudioOut.selftest)
        t("Tests.metrics (PSNR/SSIM/CSV/percentile used by the other tests)", metricsSelftest)
        t("Tests.trace-parse (replay's reading of the production Trace CSV)", traceParseSelftest)
        t("Tests.gpu-load (stand-in load calibrates to about 4 ms)") {
            guard let l = try? TGPULoad() else { print("  cannot create the GPU load"); return false }
            l.start(); pump(0.3); l.stop()
            print("  burn dispatch \(fmt(l.busyMs, 2)) ms; RSS \(fmt(memInfo().rss / 1048576, 0)) MiB")
            return l.busyMs > 2.5 && l.busyMs < 6 && memInfo().rss > 1e6
        }
        t("tool.ffmpeg (needed by quality and colourcheck)") {
            let (exe, pre) = ffmpegCommand()
            let r = runProcess(exe, pre + ["-version"])
            print("  \(r.out.split(separator: "\n").first ?? "no output")")
            return r.status == 0
        }
        print("unit: \(failed == 0 ? "all passed" : "\(failed) FAILED")")
        return failed == 0
    }

    private static func metricsSelftest() -> Bool {
        var ok = true
        func check(_ cond: Bool, _ msg: String) { if !cond { ok = false; print("  FAIL: \(msg)") } }
        let w = 64, h = 64
        let a = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4), b = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
        let la = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h), lb = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h)
        defer { a.deallocate(); b.deallocate(); la.deallocate(); lb.deallocate() }
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            a[i] = UInt8(x * 4); a[i + 1] = UInt8(y * 4); a[i + 2] = UInt8(x + y); a[i + 3] = 255
        } }
        memcpy(b, a, w * h * 4)
        let whole = TRect(x: 0, y: 0, w: w, h: h)
        var s = TMetrics.score(a, b, la, lb, w: w, h: h, hud: [whole])
        check(s.psnr.allSatisfy { $0 == 100 } && s.pooled == 100, "identical images must give the 100 dB cap")
        check(abs(s.ssim - 1) < 1e-9, "identical SSIM must be 1 (got \(s.ssim))")
        for i in 0..<(w * h) { b[i * 4 + 2] = a[i * 4 + 2] &+ 4 }   // red +4 codes (a stays below 252)
        s = TMetrics.score(a, b, la, lb, w: w, h: h, hud: [whole])
        check(abs(s.psnr[0] - 10 * log10(255.0 * 255 / 16)) < 1e-6, "red PSNR for +4 codes should be 36.09 dB (got \(s.psnr[0]))")
        check(s.psnr[1] == 100 && s.psnr[2] == 100, "untouched channels must stay at the cap")
        check(abs(s.pooled - 10 * log10(255.0 * 255 / (16.0 / 3))) < 1e-6, "pooled PSNR (got \(s.pooled))")
        check(s.ssim < 1 && s.ssim > 0.9, "small change must keep SSIM high but below 1 (got \(s.ssim))")
        for i in 0..<(w * h * 4) where i % 4 != 3 { b[i] = 255 - a[i] }
        s = TMetrics.score(a, b, la, lb, w: w, h: h, hud: [whole])
        check(s.ssim < 0.5, "inverted image must have low SSIM (got \(s.ssim))")
        check(csvSplit("1,\"a,b\",c,") == ["1", "a,b", "c", ""], "csvSplit quoted field")
        check(pct([1, 2, 3, 4], 0.5) == 2.5 && pct([5], 0.99) == 5, "pct interpolation")
        print("  PSNR/SSIM: identical=100 dB/1.0, red+4 -> 36.09 dB, inverted SSIM \(fmt(s.ssim, 3))")
        return ok
    }

    private static func traceParseSelftest() -> Bool {
        func line(_ kind: Picture.Kind, _ epoch: UInt64, _ frac: Double, src: UInt64 = 0, arrival: Double = 0, due: Double = 0, presented: Double? = nil,
                  commit: Double = 0, miss: String = "", distinct: Bool = false, locked: Bool = false) -> String {
            var e = Event(); e.kind = kind; e.epoch = epoch; e.fraction = frac; e.srcID = src; e.arrival = arrival; e.due = due; e.presented = presented
            e.commit = commit; e.missReason = miss; e.distinct = distinct; e.locked = locked
            return e.csvLine
        }
        let rows = [Event.csvHeader,
                    line(.real, 1, 0, src: 1, arrival: 0.99, miss: "mad=0.123", distinct: true, locked: true),
                    line(.real, 1, 0, src: 9, arrival: 1.0, miss: "held mad=0.010", locked: true),                       // ingest row: one locked distinct frame
                    line(.real, 1, 0, src: 1, arrival: 0.99, presented: 1.000, commit: 0.9985),                   // shown row: commit - arrival 8.5 ms
                    line(.real, 1, 0, src: 1, arrival: 0.99, presented: 1.050, commit: 1.0400),                   // restored B (same srcID): not counted again
                    line(.predicted, 1, 0.5, due: 1.0167, presented: 1.0200, commit: 1.0170),                     // slot 1: shown, 3.3 ms after due, commit 0.3 ms after
                    line(.predicted, 2, 0.5, due: 1.05, miss: "late,not ready"),                                  // slot 2: miss, reason contains a comma
                    line(.real, 3, 0, src: 3, arrival: 1.09, presented: 1.100, commit: 1.0980),
                    line(.predicted, 3, 0.5, due: 1.1167, presented: 1.1167, commit: 1.1167),                     // slot 3: shown on due
                    line(.real, 2, 0, src: 2, arrival: 1.05, presented: 1.120),                                   // an epoch-2 present after epoch 3: one stale present
                    line(.predicted, 4, 0.5, due: 1.2, miss: "motion fallback_conf"),                             // slot 4: Motion hold
                    line(.predicted, 5, 0.5, due: 1.25, miss: "motion skip_pool"),                                // slot 5: another "motion ..." reason is a miss, not a hold
                    line(.predicted, 6, 0.5, due: 1.3, presented: 1.3100, commit: 1.3100),                        // slot 6: committed 10 ms after due: a late commit
                    line(.real, 6, 0, src: 7, arrival: 1.29, presented: 1.330, commit: 1.3290),                  // a real picture of epoch 6 after slot 6's midpoint
                    "# dropped 0 events (ring full)"]
        let path = NSTemporaryDirectory() + "ps5player-trace-selftest-\(getpid()).csv"
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard (try? (rows.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)) != nil, let t = TTrace.parse(path, refresh: 1.0 / 240) else {
            print("  cannot write or parse the sample trace"); return false
        }
        let ok = t.slots == 6 && t.holds == 1 && t.shown == 3 && t.misses == ["late,not ready": 1, "motion skip_pool": 1] && t.stale == 1 && t.lateCommits == 1
            && t.dupAfterMidpoint == 2 && t.lockedDistinct == 1 && t.realCommitLat.count == 3 && abs(t.realCommitLat[0] - 0.0085) < 1e-6 && abs((t.lateness.max() ?? 0) - 0.01) < 1e-6
        if !ok { print("  got slots \(t.slots) holds \(t.holds) shown \(t.shown) misses \(t.misses) stale \(t.stale) dupAfterMid \(t.dupAfterMidpoint) lateCommits \(t.lateCommits) lockedDistinct \(t.lockedDistinct) realCommitLat \(t.realCommitLat) lateness \(t.lateness)") }
        return ok
    }

    // MARK: - quality

    private static let defaultClip = "testclips/colourA_4k60.mov"

    private struct Row {
        var idx = 0, ids = (0, 0, 0)
        var tB = 0.0, madBC = 0.0, ms = 0.0
        var rep = TScore(), pred = TScore()
        var artifact = 0.0   // pixels per million where the prediction is clearly worse than repeating B (smears, blobs, broken hair)
        var fallback = false
        var stats = ""
        var diag = (moving: 0.0, sat: 0.0, changed: 0.0, meanConf: 0.0)   // Motion.lastDiag for this pair (low-res pixels)
        var madAC42 = 0.0, madAC84 = 0.0   // raw luma MAD between the frames the in-between spans (A,C), 4x2 and 8x4 grids
        var sharp = Double.nan, kept = Double.nan, shift = [0.0, 0.0, 0.0]   // TMetrics.detail on moving pixels: detail ratio predicted/real, mean RGB shift
        var gain: Double { pred.pooled - rep.pooled }
        var win: Bool { pred.pooled > rep.pooled }
        var cls: String { madBC < 1 ? "static" : madBC > 30 ? "cut" : "moving" }
    }

    private static func quality(_ c: Config) throws -> Bool {
        signal(SIGPIPE, SIG_IGN)
        let truth = c.truth != nil
        let path = try findFile(c.truth ?? c.clip ?? defaultClip)
        let dir = try runDir(c, "quality", path)
        let info = try TClip.info(path)
        let alpha = truth ? 0.5 : 1.0
        let rep = TReport()
        rep.add("quality test: clip \(path)")
        rep.add("  \(info.width)x\(info.height) nominal \(fmt(info.fps, 3)) fps, \(fmt(info.duration, 2)) s; output \(dir)")
        rep.add(truth
            ? "  mode TRUTH: even frames are the 30 fps input; alpha 0.5 prediction from (frame 2k-2, frame 2k) is scored against real frame 2k+1"
            : "  mode FULL-STEP: consecutive distinct frames (A,B,C): alpha 1 prediction from (A,B) is scored against real C")
        let hud = hudRects(info.width, info.height)

        // Which decoded frames are distinct game frames (30 fps clips: all; 2:2 clips: luma-MAD rule from predict_probe).
        var isNew: [Bool]? = nil
        if !truth && info.fps >= 45 {
            let d = try detectDistinct(path, maxSeconds: c.seconds)
            isNew = d.isNew
            var tr = "frame,mad,distinct\n"
            for (k, m) in d.mad.enumerated() { tr += "\(k),\(fmt(m, 4)),\(d.isNew[k] ? 1 : 0)\n" }
            try tr.write(toFile: "\(dir)/diff_trace.csv", atomically: true, encoding: .utf8)
            rep.add("  cadence: \(d.frames) decoded frames, \(d.isNew.filter { $0 }.count) distinct (MAD noise floor \(fmt(d.noise, 4)), threshold \(fmt(d.threshold, 4)); gaps between distinct frames in 1/60 s slots -> count: \(d.gaps))")
        } else if !truth {
            rep.add("  cadence: \(fmt(info.fps, 1)) fps clip, every frame treated as distinct")
        }

        let video = try Video(c), motion = try Motion(c)
        let rb = TReadback(), conv = TConverter(video, rb)
        let w = info.width, h = info.height
        let pred = try TImage(w, h), half = try TImage(w, h)
        let luma = (0..<3).map { _ in TLuma(w, h) }

        // Side-by-side video: left = original (each distinct frame held for two 60 fps slots), right = real + predicted.
        var ff: TFFmpeg? = nil
        var sbs: TSideBySide? = nil
        // --interp: the video and PNG exports are built for prediction (B then A/B midpoint); skipped so they cannot
        // misrepresent the interpolation score (Astra P2). The score itself is M_0.5(A,C) against the real B.
        if !c.interp && w % 1920 == 0 && w / 1920 == h / 1080 && h % 1080 == 0 && w / 1920 <= 2 {
            let (exe, pre) = ffmpegCommand()
            if FileManager.default.isExecutableFile(atPath: exe) {
                ff = try TFFmpeg(exe, pre + ["-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "bgra", "-s", "3840x1080", "-r", "60", "-i", "-",
                    "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p", "-c:v", "libx264", "-crf", "18", "-preset", "fast",
                    "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
                    "-movflags", "+faststart", "\(dir)/side_by_side_60fps.mp4"], log: "\(dir)/ffmpeg-video.log")
                sbs = TSideBySide(scale: w / 1920)
            }
        }
        if ff == nil { rep.add("  WARNING: video export skipped (needs ffmpeg and a 1920x1080 or 3840x2160 clip)") }

        var rows: [Row] = []
        var engineFails = 0, videoErrors = 0, heldNil = 0
        var fbTotal = [String: Int]()
        let t0 = hostNow()
        let counts = try forEachPair(path: path, truth: truth, interp: c.interp, maxSeconds: c.seconds, isNew: isNew) { p in
            var r = Row()
            r.idx = p.index; r.tB = p.tB; r.madBC = p.madBC
            r.ids = (Int(p.a.id), Int(p.b.id), Int(p.c.id))
            let before = motion.stats
            let tf = hostNow()
            // --interp: the in-between of A and C at 0.5 is scored against the real B (ground truth); repeat baseline = A.
            if c.interp { motion.setInterpolate(true) }
            let tex = c.interp ? motion.forecastSync(p.a, p.c, alpha: 0.5) : motion.forecastSync(p.a, p.b, alpha: alpha)
            r.ms = (hostNow() - tf) * 1000
            r.diag = motion.lastDiag
            if c.interp {
                r.madAC42 = LumaGrid.mad(LumaGrid.grid(p.a.image, rowStep: 4, colStep: 2), LumaGrid.grid(p.c.image, rowStep: 4, colStep: 2))
                r.madAC84 = LumaGrid.mad(LumaGrid.grid(p.a.image, rowStep: 8, colStep: 4), LumaGrid.grid(p.c.image, rowStep: 8, colStep: 4))
            }
            let delta = motion.stats.compactMap { k, v -> (String, Int)? in v > (before[k] ?? 0) ? (k, v - (before[k] ?? 0)) : nil }.sorted { $0.0 < $1.0 }
            for (k, v) in delta { fbTotal[k, default: 0] += v }
            r.stats = delta.map { "\($0.0)=\($0.1)" }.joined(separator: ";")
            let bI0 = try conv.image(for: p.b), cI0 = try conv.image(for: p.c)
            let (bI, cI) = c.interp ? (try conv.image(for: p.a), bI0) : (bI0, cI0)   // interp: "B" = A (repeat), "C" = real B (truth)
            if let tex = tex { try rb.read(tex, into: pred.buf) }
            else if delta.contains(where: { $0.0.hasPrefix("fallback") }) { memcpy(pred.p, bI.p, w * h * 4); heldNil += 1 }   // whole-frame fallback: the player shows B
            else { engineFails += 1; return true }                                                                          // skip_*: the engine did not run
            r.fallback = memcmp(pred.p, bI.p, w * h * 4) == 0
            r.rep = TMetrics.score(bI.p, cI.p, luma[0].p, luma[2].p, w: w, h: h, hud: hud)
            r.pred = TMetrics.score(pred.p, cI.p, luma[1].p, luma[2].p, w: w, h: h, hud: hud)
            r.artifact = TMetrics.worseThanRepeat(pred.p, bI.p, cI.p, w: w, h: h)
            (r.sharp, r.kept, r.shift) = TMetrics.detail(pred.p, cI.p, luma[1].p, luma[2].p, luma[0].p, w: w, h: h)
            rows.append(r)
            if let ff = ff, let sbs = sbs {   // video frames from this pair: [real B | real B], then [real B | predicted midpoint]
                do {
                    var mid = pred
                    if !truth {
                        if let t2 = motion.forecastSync(p.a, p.b, alpha: 0.5) { try rb.read(t2, into: half.buf) } else { memcpy(half.p, bI0.p, w * h * 4) }   // nil = fallback: B
                        mid = half
                    }
                    try sbs.emit(real: bI0.p, predicted: mid.p, w: w, h: h, to: ff)
                } catch { videoErrors += 1; if videoErrors <= 3 { rep.add("  video export error: \(error)") } }
            }
            if rows.count % 50 == 0 { print("  ... \(rows.count) pairs (\(fmt(Double(rows.count) / (hostNow() - t0), 1)) pairs/s)") }
            return true
        }
        let videoOK: Bool
        if let ff = ff { videoOK = (try? ff.finish()) == 0 && videoErrors == 0 } else { videoOK = true }
        rep.add("  decoded \(counts.frames) frames, \(counts.pairs) pairs offered, \(rows.count) scored, \(engineFails) engine failures (nil without a fallback_* stat), \(heldNil) whole-frame fallbacks (nil with a fallback_* stat: scored as B held), in \(fmt(hostNow() - t0, 1)) s")
        guard !rows.isEmpty else { rep.add("FAIL  no pair could be scored"); try? rep.write(to: "\(dir)/report.txt"); return false }

        // CSV, one row per pair.
        var csv = "pair,idA,idB,idC,tB_s,madBC,class,forecast_ms,fallback,fallback_reasons,"
            + "rep_psnr_r,rep_psnr_g,rep_psnr_b,rep_psnr_rgb,rep_ssim,rep_hudBL,rep_hudTR,"
            + "pred_psnr_r,pred_psnr_g,pred_psnr_b,pred_psnr_rgb,pred_ssim,pred_hudBL,pred_hudTR,gain_db,win,"
            + "artifact_ppm,moving,sat,changed,meanconf,mad_ac42,mad_ac84,detail_ratio,detail_kept,shift_r,shift_g,shift_b\n"
        for r in rows {
            csv += "\(r.idx),\(r.ids.0),\(r.ids.1),\(r.ids.2),\(fmt(r.tB, 4)),\(fmt(r.madBC, 3)),\(r.cls),\(fmt(r.ms, 2)),\(r.fallback ? 1 : 0),\(r.stats),"
            for s in [r.rep, r.pred] { csv += "\(fmt(s.psnr[0], 3)),\(fmt(s.psnr[1], 3)),\(fmt(s.psnr[2], 3)),\(fmt(s.pooled, 3)),\(fmt(s.ssim, 5)),\(fmt(s.hud[0], 3)),\(fmt(s.hud[1], 3)),"  }
            csv += "\(fmt(r.gain, 3)),\(r.win ? 1 : 0),\(fmt(r.artifact, 0)),\(Int(r.diag.moving)),\(Int(r.diag.sat)),\(Int(r.diag.changed)),\(fmt(r.diag.meanConf, 4)),\(fmt(r.madAC42, 3)),\(fmt(r.madAC84, 3)),\(fmt(r.sharp, 4)),\(fmt(r.kept, 4)),\(r.shift.map { fmt($0, 3) }.joined(separator: ","))\n"
        }
        try csv.write(toFile: "\(dir)/pairs.csv", atomically: true, encoding: .utf8)

        // Aggregates.
        rep.add("")
        rep.add("metrics: RGB per-channel PSNR (dB, 100 = identical), pooled RGB PSNR = from the mean of the three channel MSEs, SSIM on BT.709 luma (8x8 window, stride 4),")
        rep.add("         HUD PSNR = bottom-left and top-right 18% x 18% regions, pooled RGB. Pair class by luma MAD(B,C) on a 480x270 grid: static < 1, cut > 30, else moving.")
        rep.add("         'win' = predicted pooled PSNR strictly above repeat-B pooled PSNR; a pair where the engine returned B unchanged (fallback) is not a win.")
        rep.add("")
        let moving = rows.filter { $0.cls == "moving" }
        for (label, set) in [("ALL pairs", rows), ("MOVING pairs", moving), ("static pairs", rows.filter { $0.cls == "static" }), ("cut pairs", rows.filter { $0.cls == "cut" })] {
            rep.add(aggregate(label, set))
        }
        let statics = rows.filter { $0.cls == "static" }
        rep.add("static pairs (info, no bar): n=\(statics.count), mean pooled RGB gain \(statics.isEmpty ? "n/a" : fmt(statics.map { $0.gain }.reduce(0, +) / Double(statics.count), 2) + " dB"), \(statics.filter { $0.gain < -3 }.count) lose more than 3 dB, \(statics.filter { $0.fallback }.count) held B")
        let msv = rows.map { $0.ms }
        rep.add("forecastSync wall time per call (includes GPU wait, excludes readback): p50 \(fmt(pct(msv, 0.5), 2)) ms, p99 \(fmt(pct(msv, 0.99), 2)) ms, max \(fmt(msv.max() ?? 0, 2)) ms")
        let fbCount = rows.filter { $0.fallback }.count
        rep.add("fallback coverage: \(fbCount) of \(rows.count) pairs (\(fmt(100 * Double(fbCount) / Double(rows.count), 1))%) returned B unchanged; Motion.stats deltas: \(fbTotal.isEmpty ? "none reported" : fbTotal.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        rep.add("")

        // Bars (spec section 5): >= 1 dB mean pooled RGB gain and >= 90% wins on moving pairs.
        var ok = engineFails == 0 && videoOK
        if engineFails > 0 { rep.add("FAIL  \(engineFails) pairs: forecastSync returned nil with no fallback_* reason (engine did not run, see Motion.stats skip_*: \(fbTotal.filter { $0.key.hasPrefix("skip") }))") }
        if ff != nil && !videoOK { rep.add("FAIL  video export failed (see \(dir)/ffmpeg-video.log)") }
        if moving.count >= 10 {
            let gain = moving.map { $0.gain }.reduce(0, +) / Double(moving.count)
            let wins = 100 * Double(moving.filter { $0.win }.count) / Double(moving.count)
            let g = gain >= 1.0, wv = wins >= 90
            rep.add("\(g ? "PASS" : "FAIL")  mean pooled RGB gain on moving pairs \(fmt(gain, 2)) dB (bar >= 1.0)")
            rep.add("\(wv ? "PASS" : "FAIL")  wins on moving pairs \(fmt(wins, 1))% (bar >= 90%)")
            ok = ok && g && wv
        } else {
            rep.add("FAIL  only \(moving.count) moving pairs: not enough to judge the bars")
            ok = false
        }

        // PNG crops for the typical (median gain among moving pairs) and the 5 worst (lowest gain) pairs: re-decode and re-predict only those.
        let byGain = rows.sorted { $0.gain < $1.gain }
        let pool = moving.isEmpty ? byGain : moving.sorted { $0.gain < $1.gain }
        var picks: [(String, Row)] = [("typical", pool[pool.count / 2])]
        for (i, r) in byGain.prefix(5).enumerated() { picks.append(("worst\(i + 1)", r)) }
        for (i, r) in rows.sorted(by: { $0.artifact > $1.artifact }).prefix(3).enumerated() { picks.append(("smear\(i + 1)", r)) }   // most artifact pixels
        // PS5_PAIRS="12,80": also export these pairs (A/B runs compare the same pairs)
        for k in (ProcessInfo.processInfo.environment["PS5_PAIRS"] ?? "").split(separator: ",").compactMap({ Int($0) }) {
            if let r = rows.first(where: { $0.idx == k }) { picks.append(("pick", r)) }
        }
        let wanted = Dictionary(picks.map { ($0.1.idx, $0.0) }, uniquingKeysWith: { a, _ in a })
        let lastIdx = wanted.keys.max() ?? 0
        var pngs = 0
        _ = try forEachPair(path: path, truth: truth, interp: c.interp, maxSeconds: c.seconds, isNew: isNew) { p in
            if let tag = wanted[p.index], let row = rows.first(where: { $0.idx == p.index }) {
                if c.interp {   // in-between of A and C at 0.5 against the real B; repeat = A (same as the score)
                    // PS5_ONESTEP=1: the live case instead, in-between of consecutive A and B (panels: A | in-between | B; dB values are not for this)
                    let one = ProcessInfo.processInfo.environment["PS5_ONESTEP"] == "1"
                    let aI = try conv.image(for: p.a)
                    if let tex = motion.forecastSync(p.a, one ? p.b : p.c, alpha: 0.5) { try rb.read(tex, into: pred.buf) } else { memcpy(pred.p, aI.p, w * h * 4) }
                    try exportCrops(tag: one ? tag + "_1step" : tag, row: row, alpha: 0.5, repeatImg: aI, predicted: pred, real: conv.image(for: p.b), hud: hud, dir: dir, count: &pngs)
                } else {
                    let bI = try conv.image(for: p.b)
                    if let tex = motion.forecastSync(p.a, p.b, alpha: alpha) { try rb.read(tex, into: pred.buf) } else { memcpy(pred.p, bI.p, w * h * 4) }
                    try exportCrops(tag: tag, row: row, alpha: alpha, repeatImg: bI, predicted: pred, real: conv.image(for: p.c), hud: hud, dir: dir, count: &pngs)
                }
            }
            return p.index < lastIdx
        }
        rep.add("wrote \(pngs) PNG crops ([repeat | predicted | real], 1:1 pixels, header band added on top) to \(dir)")
        picks.forEach { rep.add("  \($0.0): pair \($0.1.idx) (frames \($0.1.ids.0),\($0.1.ids.1) -> \($0.1.ids.2), t=\(fmt($0.1.tB, 2)) s, repeat \(fmt($0.1.rep.pooled, 2)) dB, predicted \(fmt($0.1.pred.pooled, 2)) dB, gain \(fmt($0.1.gain, 2)) dB, class \($0.1.cls))") }

        // 4x slow-motion copy of the side-by-side video.
        if ff != nil && videoOK {
            let (exe, pre) = ffmpegCommand()
            let r = runProcess(exe, pre + ["-y", "-v", "error", "-i", "\(dir)/side_by_side_60fps.mp4", "-vf", "setpts=4*PTS,fps=60", "-c:v", "libx264", "-crf", "18",
                                           "-preset", "fast", "-pix_fmt", "yuv420p", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "\(dir)/side_by_side_slow4x.mp4"])
            rep.add("\(r.status == 0 ? "PASS" : "FAIL")  videos: \(dir)/side_by_side_60fps.mp4 (3840x1080: left original held, right real+predicted) and side_by_side_slow4x.mp4 \(r.status == 0 ? "" : r.out)")
            ok = ok && r.status == 0
        }
        try rep.write(to: "\(dir)/report.txt")
        print("report: \(dir)/report.txt, per-pair CSV: \(dir)/pairs.csv")
        return ok
    }

    private static func aggregate(_ label: String, _ s: [Row]) -> String {
        guard !s.isEmpty else { return "\(label): 0 pairs" }
        func m(_ f: (Row) -> Double) -> Double { s.map(f).reduce(0, +) / Double(s.count) }
        let wins = 100 * Double(s.filter { $0.win }.count) / Double(s.count)
        return """
        \(label): n=\(s.count)
          repeat    : R \(fmt(m { $0.rep.psnr[0] }, 2)) G \(fmt(m { $0.rep.psnr[1] }, 2)) B \(fmt(m { $0.rep.psnr[2] }, 2)) RGB \(fmt(m { $0.rep.pooled }, 2)) dB, SSIM \(fmt(m { $0.rep.ssim }, 4)), HUD BL \(fmt(m { $0.rep.hud[0] }, 2)) TR \(fmt(m { $0.rep.hud[1] }, 2)) dB
          predicted : R \(fmt(m { $0.pred.psnr[0] }, 2)) G \(fmt(m { $0.pred.psnr[1] }, 2)) B \(fmt(m { $0.pred.psnr[2] }, 2)) RGB \(fmt(m { $0.pred.pooled }, 2)) dB, SSIM \(fmt(m { $0.pred.ssim }, 4)), HUD BL \(fmt(m { $0.pred.hud[0] }, 2)) TR \(fmt(m { $0.pred.hud[1] }, 2)) dB
          artifact pixels (prediction worse than repeating B by > 32 codes) per million: mean \(fmt(m { $0.artifact }, 0)), p95 \(fmt(pct(s.map { $0.artifact }, 0.95), 0))
          detail on moving pixels (mean |Laplacian| predicted / real, 1 = as sharp): \(fmt(s.filter { !$0.sharp.isNaN }.map { $0.sharp }.reduce(0, +) / Double(max(1, s.filter { !$0.sharp.isNaN }.count)), 3)), real detail kept \(fmt(s.filter { !$0.kept.isNaN }.map { $0.kept }.reduce(0, +) / Double(max(1, s.filter { !$0.kept.isNaN }.count)), 3)); mean RGB shift predicted - real: \(["R", "G", "B"].enumerated().map { k, c in "\(c) \(fmt(s.filter { !$0.sharp.isNaN }.map { $0.shift[k] }.reduce(0, +) / Double(max(1, s.filter { !$0.sharp.isNaN }.count)), 2))" }.joined(separator: " ")) codes
          gain RGB mean \(fmt(m { $0.gain }, 2)) dB, median \(fmt(pct(s.map { $0.gain }, 0.5), 2)), p10 \(fmt(pct(s.map { $0.gain }, 0.1), 2)); SSIM gain \(fmt(m { $0.pred.ssim - $0.rep.ssim }, 4)); wins \(fmt(wins, 1))%
        """
    }

    private static func hudRects(_ w: Int, _ h: Int) -> [TRect] {
        let cw = Int(Double(w) * 0.18), ch = Int(Double(h) * 0.18)
        return [TRect(x: 0, y: h - ch, w: cw, h: ch), TRect(x: w - cw, y: 0, w: cw, h: ch)]   // bottom-left, top-right
    }

    /// Writes [repeat | predicted | real] crops (centre 960x540, bottom-left HUD, top-right HUD) for one pair.
    private static func exportCrops(tag: String, row: Row, alpha: Double, repeatImg: TImage, predicted: TImage, real: TImage,
                                    hud: [TRect], dir: String, count: inout Int) throws {
        let w = real.w, h = real.h
        let cw = min(960, w), ch = min(540, h)
        var regions: [(String, TRect)] = [("center", TRect(x: (w - cw) / 2, y: (h - ch) / 2, w: cw, h: ch)), ("hud_bl", hud[0]), ("hud_tr", hud[1])]
        // PS5_CROP="x,y,w,h": one more 1:1 region (e.g. around the character)
        let cr = (ProcessInfo.processInfo.environment["PS5_CROP"] ?? "").split(separator: ",").compactMap { Int($0) }
        if cr.count == 4, cr[0] >= 0, cr[1] >= 0, cr[2] > 0, cr[3] > 0, cr[0] + cr[2] <= w, cr[1] + cr[3] <= h { regions.append(("crop", TRect(x: cr[0], y: cr[1], w: cr[2], h: cr[3]))) }
        let titles = [String(format: "REPEAT B   %.2f dB", row.rep.pooled), String(format: "PREDICTED alpha %.1f   %.2f dB", alpha, row.pred.pooled), "REAL"]
        for (rname, r) in regions {
            let gap = 6, band = 30
            let W = r.w * 3 + gap * 2, H = r.h + band
            let mem = UnsafeMutableRawPointer.allocate(byteCount: W * H * 4, alignment: 16)
            defer { mem.deallocate() }
            memset(mem, 0x30, W * H * 4)
            for (k, img) in [repeatImg, predicted, real].enumerated() {
                for y in 0..<r.h {
                    memcpy(mem + ((band + y) * W + k * (r.w + gap)) * 4, img.p + ((r.y + y) * w + r.x) * 4, r.w * 4)
                }
            }
            if let ctx = TText.context(mem, W, H) {
                for k in 0..<3 { TText.draw(ctx, titles[k], x: k * (r.w + gap) + 6, y: H - 21, size: 15, backdrop: false) }
                TText.draw(ctx, "pair \(row.idx) \(tag) (\(rname))", x: W - 330, y: H - 21, size: 13, backdrop: false)
            }
            try writePNG(mem, W, H, to: "\(dir)/\(tag)_pair\(row.idx)_\(rname).png")
            count += 1
        }
    }

    // MARK: - replay

    private struct ReplayResult {
        var label = "", gen = 0
        var realLat: [Double] = [], predLate: [Double] = []
        var realShown = 0, predShown = 0, noPresentedTime = 0, stale = 0
        var simulated = true
        var hz = 0.0, predPresented: [Double] = [], predDue: [Double] = []
        var trace: TTrace? = nil
        var summary = "", counters: [String: Int] = [:]
        var source = "", videoDropped = 0, underruns = 0, audioStatus = ""
        var tracePath = ""
        var rssMiB = 0.0
    }

    private static func replay(_ c: Config) throws -> Bool {
        let seconds = c.seconds > 0 ? c.seconds : 20
        let path = try findFile(c.clip ?? defaultClip)
        print("replay: clip \(path), pace \(c.pace.rawValue), \(fmt(seconds, 0)) s per run, gen \(c.gen) then gen 1, syphon \(c.syphon ? "on" : "off"), gpu-load \(c.gpuLoad ? "on (4 ms busy / 2 ms idle)" : "off"), loop \(c.loop)")
        print("  headless sink: presentedTime comes from the Presenter's simulated vsync grid (not the display); arrivals are emitted by FileSource (no USB delay)")
        var cc = c; cc.clip = path
        let dir = try runDir(c, "replay", path)
        return try replayCell(cc, name: "replay", dir: dir, seconds: seconds).ok
    }

    private struct TCell {
        var name = "", ok = true
        var coverage = Double.nan, onTime = Double.nan, holds = Double.nan
        var p50 = Double.nan, p99 = Double.nan, regress = Double.nan, motionP99 = Double.nan, dupMid = -1
        var underruns = 0, failed: [String] = []
        var even = Double.nan
    }

    /// Pacing evenness from a trace: share of on-screen picture changes spaced exactly the nominal number of refreshes
    /// (game period / gen at the display rate; 4 at 30 fps x2 on 240 Hz). Added 2026-11-29 after live 3/5 alternation.
    static func evenness(_ path: String, gen: Int, hz: Double) -> (pct: Double, nominal: Int, hist: String)? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var lines = text.split(separator: "\n")
        guard !lines.isEmpty else { return nil }
        let head = lines.removeFirst().split(separator: ",").map(String.init)
        guard let iP = head.firstIndex(of: "presented"), let iPer = head.firstIndex(of: "period") else { return nil }
        var times = Set<Int64>(), periods: [Double] = []
        for l in lines {
            let f = l.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count > max(iP, iPer) else { continue }
            if let p = Double(f[iP]), p > 0 { times.insert(Int64((p * 1e5).rounded())) }
            if let per = Double(f[iPer]), per > 0.02, per < 0.05 { periods.append(per) }
        }
        let ts = times.sorted().map { Double($0) / 1e5 }
        guard ts.count > 20, !periods.isEmpty else { return nil }
        let refresh = 1 / hz, period = periods.sorted()[periods.count / 2]
        let nominal = max(1, Int((period / Double(gen) / refresh).rounded()))
        var hist: [Int: Int] = [:]
        for (a, b) in zip(ts, ts.dropFirst()) { hist[Int(((b - a) / refresh).rounded()), default: 0] += 1 }
        let n = hist.values.reduce(0, +)
        let h = hist.sorted { $0.key < $1.key }.prefix(10).map { "\($0.key):\(Int((100 * Double($0.value) / Double(n)).rounded()))%" }.joined(separator: " ")
        return (100 * Double(hist[nominal] ?? 0) / Double(n), nominal, h)
    }

    /// Runs c.gen (c.gen != 1) and then gen 1 on the same clip/pace/load/syphon settings and evaluates every replay bar.
    private static func replayCell(_ c: Config, name: String, dir: String, seconds: Double) throws -> TCell {
        var cc = c
        let on = try replayOnce(cc, label: "gen\(c.gen)", seconds: seconds, loop: c.loop, dir: "\(dir)/gen\(c.gen)", sampler: nil)
        var runs = [on]
        var off: ReplayResult? = nil
        if c.gen != 1 {
            cc.gen = 1
            off = try replayOnce(cc, label: "gen1", seconds: seconds, loop: c.loop, dir: "\(dir)/gen1", sampler: nil)
            runs.append(off!)
        }
        var cell = TCell(name: name)
        func bar(_ pass: Bool, _ text: String) { print("\(pass ? "PASS" : "FAIL")  \(text)"); if !pass { cell.ok = false; cell.failed.append(String(text.prefix(60))) } }
        for r in runs {
            print("")
            print("== run \(r.label) (gen \(r.gen)) ==")
            report(r)
            bar(r.stale == 0, "[\(r.label)] zero stale commits (older epoch presented after a newer one): \(r.stale)")
            bar(r.realShown > 0, "[\(r.label)] real pictures presented: \(r.realShown)")
            guard r.gen > 1 else { continue }
            guard let t = r.trace, t.slots > 0 else { bar(false, "[\(r.label)] no predicted slots found in the trace (\(r.tracePath)); nothing was generated"); continue }
            // Headless: presentedTime is a simulated vsync grid whose phase against the 60 Hz source is arbitrary, so on time = commit - due <= 2 ms
            // (presented - due stays as info). Real window: presented - due <= one refresh + 1.5 ms. A slot with no commit/presented time is a miss.
            // Only "motion fallback" misses are deliberate holds (out of the denominator, own line); every other reason is a miss.
            let denom = t.slots - t.holds
            let limit = r.simulated ? 0.002 : 1 / r.hz + 0.0015
            let ontimeValues = r.simulated ? t.commitLate : t.lateness
            let onTime = ontimeValues.filter { $0 <= limit }.count
            let rate = denom > 0 ? 100 * Double(onTime) / Double(denom) : 0
            let defn = r.simulated ? "commit - due <= 2 ms (simulated grid: presented - due is info only)" : "presented - due <= \(fmt(limit * 1000, 2)) ms = 1 refresh at \(fmt(r.hz, 0)) Hz + 1.5 ms"
            bar(denom > 0 && rate >= 99, "[\(r.label)] predicted slots shown on time: \(onTime) of \(denom) eligible (\(fmt(rate, 2))%, bar >= 99%; on time = \(defn)); \(denom - t.shown) never presented")
            let late = t.lateness.filter { $0 <= 1 / r.hz + 0.0015 }.count
            print("info  [\(r.label)] presented - due <= \(fmt((1 / r.hz + 0.0015) * 1000, 2)) ms (grid-phase dependent when simulated): \(late) of \(denom)")
            let holdPct = 100 * Double(t.holds) / Double(t.slots)
            print("\(holdPct <= 10 ? "PASS" : "FAIL")  (info bar, does not fail the run) [\(r.label)] motion holds: \(t.holds) of \(t.slots) slots, \(fmt(holdPct, 1))% (bar <= 10%)")
            // coverage: predicted pictures shown per locked distinct frame (x (gen-1) slots each)
            let wanted = t.lockedDistinct * (r.gen - 1)
            let cov = wanted > 0 ? 100 * Double(t.shown) / Double(wanted) : 0
            let covText = "[\(r.label)] coverage: \(t.shown) predicted shown / \(t.lockedDistinct) locked distinct frames x \(r.gen - 1) slot(s) = \(fmt(cov, 1))% (bar >= 80% at gen 2); suppressions \(r.counters["suppressions"] ?? -1), skipped slots: unlocked \(r.counters["skipUnlocked"] ?? -1) gap \(r.counters["skipGap"] ?? -1) suppressed \(r.counters["skipSuppressed"] ?? -1) cut \(r.counters["skipCut"] ?? -1)"
            if r.gen == 2 { bar(wanted > 0 && cov >= 80, covText) } else { print("info  \(covText)") }
            // 2:2 duplicate re-shown after its own midpoint (screen would read B, midpoint, B, C): none allowed
            if c.interp { print("info  [\(r.label)] --interp: real C follows its own in-between by design (\(t.dupAfterMidpoint) in trace)") } else {
            bar(t.dupAfterMidpoint == 0, "[\(r.label)] zero real pictures presented after their own epoch's predicted midpoint: \(t.dupAfterMidpoint) (trace); Pipeline counter dupAfterMidpoint = \(r.counters["dupAfterMidpoint"].map(String.init) ?? "not exposed")") }
            // a predicted commit after due + one refresh is a stale present (the due time had passed and a newer real may own the screen)
            bar(t.lateCommits == 0, "[\(r.label)] no predicted commit after due + \(fmt(1000 / r.hz, 2)) ms (one refresh): \(t.lateCommits) late of \(t.commitLate.count) commits, max \(fmt((t.commitLate.max() ?? 0) * 1000, 2)) ms after due")
            if let e = evenness(r.tracePath, gen: r.gen, hz: r.hz) {
                print("info  [\(r.label)] pacing: \(fmt(e.pct, 1))% of picture changes exactly \(e.nominal) refreshes apart (spacing histogram in refreshes: \(e.hist))")
                if r.label == on.label { cell.even = e.pct }
            }
            if r.label == on.label {
                cell.coverage = cov; cell.onTime = rate; cell.holds = holdPct
                cell.motionP99 = pct(t.motionMs, 0.99); cell.dupMid = t.dupAfterMidpoint
            }
        }
        cell.underruns = on.underruns
        if let t = on.trace { cell.p50 = pct(t.realCommitLat, 0.5) * 1000; cell.p99 = pct(t.realCommitLat, 0.99) * 1000 }
        if let off = off, let tOn = on.trace, let tOff = off.trace {
            let p99On = pct(tOn.realCommitLat, 0.99) * 1000, p99Off = pct(tOff.realCommitLat, 0.99) * 1000
            print("")
            print("real commit - arrival ms (phase-free): gen \(c.gen): p50 \(fmt(pct(tOn.realCommitLat, 0.5) * 1000, 2)) p99 \(fmt(p99On, 2)) (n=\(tOn.realCommitLat.count)); gen 1 (R): p50 \(fmt(pct(tOff.realCommitLat, 0.5) * 1000, 2)) p99 \(fmt(p99Off, 2)) (n=\(tOff.realCommitLat.count))")
            print("info  real presented - arrival ms (depends on the simulated grid phase, not a bar): gen \(c.gen): p50 \(fmt(pct(on.realLat, 0.5) * 1000, 2)) p99 \(fmt(pct(on.realLat, 0.99) * 1000, 2)); gen 1: p50 \(fmt(pct(off.realLat, 0.5) * 1000, 2)) p99 \(fmt(pct(off.realLat, 0.99) * 1000, 2))")
            cell.regress = p99On - p99Off
            bar(!cell.regress.isNaN && cell.regress <= 2, "real-frame p99 regression vs gen 1 = \(fmt(cell.regress, 2)) ms of commit - arrival (bar <= 2 ms)")
        } else if c.gen == 1 {
            print("(--gen 1 requested: no gen-on vs gen-1 comparison)")
        } else {
            bar(false, "no commit - arrival data in the traces to compare gen \(c.gen) with gen 1")
        }
        return cell
    }

    // MARK: - matrix

    private static func matrix(_ c: Config) throws -> Bool {
        let seconds = c.seconds > 0 ? c.seconds : 15
        // --clip X_4k60.mov picks another clip pair (X_4k30.mov next to it); default colourA.
        let clip60 = try findFile(c.clip ?? "testclips/colourA_4k60.mov")
        let clip30 = try findFile(c.clip.map { $0.replacingOccurrences(of: "_4k60", with: "_4k30") } ?? "testclips/colourA_4k30.mov")
        struct Spec { var name: String, clip: String, pace: Config.Pace, load: Bool, gen: Int }
        let specs = [Spec(name: "4k60 2:2 gen2 load-off", clip: clip60, pace: .fps60, load: false, gen: 2),
                     Spec(name: "4k60 2:2 gen2 load-on", clip: clip60, pace: .fps60, load: true, gen: 2),
                     Spec(name: "4k30 1:1 gen2 load-off", clip: clip30, pace: .fps30, load: false, gen: 2),
                     Spec(name: "4k30 1:1 gen2 load-on", clip: clip30, pace: .fps30, load: true, gen: 2),
                     Spec(name: "4k60 2:2 gen4 load-on", clip: clip60, pace: .fps60, load: true, gen: 4)]
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let base = "\(c.out)/matrix/\(f.string(from: Date()))"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        print("matrix: \(specs.count) cells x (gen N then gen 1) x \(fmt(seconds, 0)) s, syphon on, audio \(c.audio ? "on, output \(c.audioOut ?? "system default")" : "off"), output \(base)")
        var cells: [TCell] = []
        for (i, sp) in specs.enumerated() {
            var cc = c
            cc.clip = sp.clip; cc.pace = sp.pace; cc.gpuLoad = sp.load; cc.gen = sp.gen; cc.syphon = true; cc.seconds = seconds; cc.loop = false
            print("\n######## cell \(i + 1)/\(specs.count): \(sp.name)")
            do { cells.append(try replayCell(cc, name: sp.name, dir: "\(base)/cell\(i + 1)", seconds: seconds)) }
            catch { print("FAIL  cell \(sp.name) did not run: \(error)"); var t = TCell(name: sp.name); t.ok = false; t.failed = ["did not run"]; cells.append(t) }
        }
        var table = "\nmatrix results (\(fmt(seconds, 0)) s per run; headless sink; commit-arrival is for real pictures at gen N)\n"
        table += "cell                      | coverage | on-time | holds | even | commit-arr p50/p99 ms | p99 regr vs gen1 | motion p99 ms | dup after midpoint | audio underruns | RESULT\n"
        for t in cells {
            table += t.name.padding(toLength: 25, withPad: " ", startingAt: 0) + " | \(fmt(t.coverage, 1))% | \(fmt(t.onTime, 1))% | \(fmt(t.holds, 1))% | \(fmt(t.even, 0))% | \(fmt(t.p50, 2))/\(fmt(t.p99, 2)) | \(fmt(t.regress, 2)) ms | \(fmt(t.motionP99, 2)) | \(t.dupMid) | \(t.underruns) | \(t.ok ? "PASS" : "FAIL: " + t.failed.joined(separator: "; "))\n"
        }
        print(table)
        try? table.write(toFile: "\(base)/matrix.txt", atomically: true, encoding: .utf8)
        print("table written to \(base)/matrix.txt")
        return cells.allSatisfy { $0.ok }
    }

    /// One full headless run wired as Main.run builds it. `sampler(elapsed, pipeline)` is called about every `sampleEvery` seconds.
    private static func replayOnce(_ c: Config, label: String, seconds: Double, loop: Bool, dir: String, sampleEvery: Double = 0,
                                   sampler: ((Double, Pipeline) -> Void)?) throws -> ReplayResult {
        var cfg = c
        cfg.headless = true; cfg.source = .file; cfg.seconds = seconds; cfg.loop = loop
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tracePath = "\(dir)/trace.csv"
        let trace = try Trace(path: tracePath)
        let mon = TShownMonitor()
        let wire = TWire()
        let video = try Video(cfg)
        let motion = try Motion(cfg)
        let presenter = try Presenter(cfg) { p, t in wire.pipeline?.shown(p, t); mon.shown(p, t) }
        let simulated = presenter.presentedIsSimulated
        var audio: AudioOut? = nil
        if cfg.audio { do { audio = try AudioOut(cfg) } catch { print("  note: audio disabled for this run (\(error))") } }
        var stream: StreamOut? = nil
        if cfg.syphon { do { stream = try StreamOut(cfg) } catch { print("  note: syphon disabled for this run (\(error))") } }
        let pipeline = Pipeline(cfg, video: video, motion: motion, present: presenter, stream: stream, audio: audio, log: trace)
        wire.pipeline = pipeline
        let source = try FileSource(cfg)
        var load: TGPULoad? = nil
        if cfg.gpuLoad { load = try TGPULoad() }
        print("run \(label): gen \(cfg.gen), source \(source.description)\(load.map { ", gpu load \(fmt($0.busyMs, 2)) ms busy" } ?? "")")
        load?.start()
        let start = hostNow()
        try source.start(video: { pipeline.ingest($0) }, audio: { pipeline.ingestAudio($0) })
        var nextSample = start + sampleEvery
        while hostNow() - start < seconds + 0.5 {
            pump(0.05)
            if let s = sampler, sampleEvery > 0, hostNow() >= nextSample { s(hostNow() - start, pipeline); nextSample += sampleEvery }
        }
        var r = ReplayResult()
        r.label = label; r.gen = cfg.gen
        r.summary = pipeline.summary; r.counters = pipeline.counters
        r.source = source.stats; r.videoDropped = video.dropped; r.underruns = audio?.underruns ?? 0; r.audioStatus = audio?.status ?? ""
        r.rssMiB = memInfo().rss / 1048576
        source.stop(); pipeline.stop(); presenter.stop(); audio?.stop(); stream?.stop(); load?.stop(); trace.close()
        // FileSource.deinit traps (dispatch semaphore disposed while its count is below its initial value) when the object is released after stop();
        // Main never releases it because the process exits. Keep it alive so the next run in this process survives. Owner: FileSource.
        tKeepAlive.append(source)
        let m = mon.snapshot()
        r.realLat = m.realLat; r.predLate = m.predLate; r.realShown = m.realShown; r.predShown = m.predShown
        r.noPresentedTime = m.noPresented; r.stale = m.stale; r.predPresented = m.predPresented; r.predDue = m.predDue; r.hz = cfg.hz; r.simulated = simulated
        r.tracePath = tracePath
        r.trace = TTrace.parse(tracePath, refresh: 1 / cfg.hz)
        return r
    }

    /// Info line from AudioOut.status. The dry gauge (dryMs / dryNow) is looked up in the text so this compiles before and after AudioOut exposes it.
    private static func audioLine(_ status: String) -> String {
        if status.isEmpty { return "audio: off or not created" }
        var dry = "no dry gauge in AudioOut.status yet"
        if let re = try? NSRegularExpression(pattern: "dry(?:Ms|Now)?[^0-9\\-]{0,12}(-?[0-9]+(?:\\.[0-9]+)?)", options: [.caseInsensitive]),
           let m = re.firstMatch(in: status, range: NSRange(status.startIndex..., in: status)), let r = Range(m.range(at: 1), in: status) {
            dry = "dry gauge \(status[r]) (see status)"
        }
        return "info  audio: \(dry); status: \(status)"
    }

    private static func report(_ r: ReplayResult) {
        print("trace: \(r.tracePath)")
        print("FileSource: \(r.source)")
        print("Video drops: \(r.videoDropped); audio underruns: \(r.underruns) (info); RSS \(fmt(r.rssMiB, 0)) MiB")
        print(audioLine(r.audioStatus))
        print("Pipeline.summary: \(r.summary)")
        print("Pipeline.counters: \(r.counters.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        let cover = r.realShown + r.predShown > 0 ? 100 * Double(r.realShown + r.predShown - r.noPresentedTime) / Double(r.realShown + r.predShown) : 0
        print("presented: real \(r.realShown), predicted \(r.predShown); presentedTime coverage \(fmt(cover, 1))% (missing excluded from latency)")
        print("real arrival->presented ms: p50 \(fmt(pct(r.realLat, 0.5) * 1000, 2)) p99 \(fmt(pct(r.realLat, 0.99) * 1000, 2)) p99.9 \(fmt(pct(r.realLat, 0.999) * 1000, 2)) max \(fmt((r.realLat.max() ?? .nan) * 1000, 2)) (n=\(r.realLat.count))")
        print("predicted presented minus due ms: p50 \(fmt(pct(r.predLate, 0.5) * 1000, 2)) p99 \(fmt(pct(r.predLate, 0.99) * 1000, 2)) max \(fmt((r.predLate.max() ?? .nan) * 1000, 2)) (n=\(r.predLate.count))")
        if let t = r.trace {
            print("trace slots (one kind=predicted row per slot): \(t.slots) total = \(t.shown) presented + \(t.holds) motion holds + \(t.slots - t.shown - t.holds) misses")
            print("  motion holds: \(t.holds) of \(t.slots) slots, \(fmt(t.slots > 0 ? 100 * Double(t.holds) / Double(t.slots) : 0, 1))%; reasons: \(t.holdReasons.isEmpty ? "none" : t.holdReasons.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            print("  misses by reason: \(t.misses.isEmpty ? "none" : t.misses.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            print("  presented - due ms: p50 \(fmt(pct(t.lateness, 0.5) * 1000, 2)) p99 \(fmt(pct(t.lateness, 0.99) * 1000, 2)) max \(fmt((t.lateness.max() ?? .nan) * 1000, 2)) (n=\(t.lateness.count)); commit - due ms: p50 \(fmt(pct(t.commitLate, 0.5) * 1000, 2)) p99 \(fmt(pct(t.commitLate, 0.99) * 1000, 2)) (n=\(t.commitLate.count)); drawable_wait ms: p50 \(fmt(pct(t.drawableWait, 0.5) * 1000, 2)) p99 \(fmt(pct(t.drawableWait, 0.99) * 1000, 2)) (n=\(t.drawableWait.count)); stale presents by trace order: \(t.stale) (cross-check, not a bar)")
            if r.hz > 0, !r.predDue.isEmpty {   // why presented - due is a near constant in the headless sink: phase of the 60 Hz due grid against the simulated --hz grid
                let T = 1 / r.hz
                func phase(_ v: [Double]) -> (mean: Double, conc: Double) {
                    var cs = 0.0, sn = 0.0
                    for x in v { let a = 2 * Double.pi * (x.truncatingRemainder(dividingBy: T)) / T; cs += cos(a); sn += sin(a) }
                    let n = Double(v.count), m = atan2(sn / n, cs / n)
                    return ((m < 0 ? m + 2 * Double.pi : m) / (2 * Double.pi) * T, (cs * cs + sn * sn).squareRoot() / n)
                }
                let pd = phase(r.predDue), pp = phase(r.predPresented)
                print("grid phase (1/\(fmt(r.hz, 0)) s = \(fmt(T * 1000, 2)) ms, concentration 1.0 = every sample at the same phase): due mean phase \(fmt(pd.mean * 1000, 2)) ms conc \(fmt(pd.conc, 3)); presented mean phase \(fmt(pp.mean * 1000, 2)) ms conc \(fmt(pp.conc, 3))")
            }
        } else {
            print("trace could not be parsed")
        }
    }

    // MARK: - soak

    private struct SoakSample { var t: Double, rss: Double, foot: Double, counters: [String: Int] }

    private static func soak(_ c: Config) throws -> Bool {
        let seconds = c.seconds > 0 ? c.seconds : 600
        let path = try findFile(c.clip ?? defaultClip)
        var cc = c; cc.clip = path
        let every = min(10, max(1, seconds / 24))
        print("soak: clip \(path), pace \(c.pace.rawValue), \(fmt(seconds, 0)) s looped, gen \(c.gen), syphon \(c.syphon ? "on" : "off"), gpu-load \(c.gpuLoad ? "on" : "off"), sampling RSS every \(fmt(every, 1)) s")
        var samples: [SoakSample] = []
        let dir = try runDir(c, "soak", path)
        let r = try replayOnce(cc, label: "soak", seconds: seconds, loop: true, dir: dir, sampleEvery: every) { t, pipe in
            let m = memInfo()
            samples.append(SoakSample(t: t, rss: m.rss / 1048576, foot: m.foot / 1048576, counters: pipe.counters))
            print("  t=\(fmt(t, 0)) s  RSS \(fmt(m.rss / 1048576, 1)) MiB  footprint \(fmt(m.foot / 1048576, 1)) MiB")
        }
        report(r)
        var csv = "t_s,rss_mib,footprint_mib\n"
        for s in samples { csv += "\(fmt(s.t, 2)),\(fmt(s.rss, 2)),\(fmt(s.foot, 2))\n" }
        try csv.write(toFile: "\(dir)/rss.csv", atomically: true, encoding: .utf8)

        var ok = true
        func bar(_ pass: Bool, _ text: String) { print("\(pass ? "PASS" : "FAIL")  \(text)"); if !pass { ok = false } }
        // Windows: "minute two" = [w, 2w], final minute = [seconds - w, seconds], w = 60 s (or a quarter of a shorter run).
        let w = min(60, seconds / 4)
        func window(_ lo: Double, _ hi: Double) -> [SoakSample] { samples.filter { $0.t >= lo && $0.t <= hi } }
        let early = window(w, 2 * w), late = window(seconds - w, seconds + 1)
        if early.isEmpty || late.isEmpty {
            bar(false, "not enough RSS samples (\(samples.count)) in the minute-two window (\(early.count)) and the final-minute window (\(late.count))")
        } else {
            let e = pct(early.map { $0.rss }, 0.5), l = pct(late.map { $0.rss }, 0.5)
            bar(l - e <= 32, "final-minute median RSS \(fmt(l, 1)) MiB vs minute-two \(fmt(e, 1)) MiB: growth \(fmt(l - e, 1)) MiB (bar <= 32)")
            let fe = pct(early.map { $0.foot }, 0.5), fl = pct(late.map { $0.foot }, 0.5)
            print("info  physical footprint (includes graphics memory RSS may miss): \(fmt(fe, 1)) -> \(fmt(fl, 1)) MiB (\(fmt(fl - fe, 1)) MiB), not a bar")
            // Pool trend: any Pipeline counter whose name says pool/inflight/outstanding/pending/free/avail (and is not a cumulative tally such as slotsRequested)
            // must not grow between the two windows by more than max(2, 25%). Heuristic: the counter names are the Pipeline owner's choice.
            let keys = Set(samples.flatMap { $0.counters.keys }).filter { k in
                let l = k.lowercased()
                return ["pool", "inflight", "outstanding", "pending", "free", "avail"].contains { l.contains($0) }
                    && !["miss", "drop", "late", "total", "count", "exhaust"].contains { l.contains($0) }
            }.sorted()
            if keys.isEmpty {
                print("info  Pipeline.counters exposes no pool/inflight-style gauges: pool trend not checked (RSS only)")
            }
            for k in keys {
                let ke = pct(early.map { Double($0.counters[k] ?? 0) }, 0.5), kl = pct(late.map { Double($0.counters[k] ?? 0) }, 0.5)
                bar(kl - ke <= max(2, 0.25 * ke), "pool gauge '\(k)': minute-two median \(fmt(ke, 1)) -> final-minute median \(fmt(kl, 1))")
            }
        }
        bar(r.stale == 0, "zero stale commits over the whole soak: \(r.stale)")
        print("info  audio underruns: \(r.underruns) (spec wants zero with real audio; the test clips carry none), Video drops \(r.videoDropped)")
        return ok
    }

    // MARK: - colourcheck

    private static func colourcheck(_ c: Config) throws -> Bool {
        let path = try findFile(c.clip ?? defaultClip)
        let info = try TClip.info(path)
        let w = info.width, h = info.height
        let n = max(10, Int(info.duration * info.fps))
        let idx = [n / 5, n / 2, 4 * n / 5]
        print("colourcheck: clip \(path) (\(w)x\(h), nominal \(fmt(info.fps, 3)) fps, ~\(n) frames), reader frame indices \(idx)")
        let dir = "\(c.out)/colourcheck"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // 1. our path: AVAssetReader 420v -> Video.prepare -> BGRA
        let video = try Video(c), rb = TReadback(), conv = TConverter(video, rb)
        let reader = try TClip.open(path, size: nil, maxSeconds: 0)
        var frames: [Frame] = []
        var i = 0
        while frames.count < idx.count, let f = reader.next(id: UInt64(i)) {
            if i == idx[frames.count] { frames.append(f) }
            i += 1
        }
        reader.cancel()
        guard frames.count == idx.count else { throw PlayerError.io("clip ended before frame \(idx[frames.count])") }
        let ours = try frames.map { try conv.copy(of: $0) }

        print("  frame PTS (s): \(frames.map { fmt($0.pts, 6) }.joined(separator: ", ")); compared by PTS in ffmpeg")
        // 2. ffmpeg's own conversion of the same frames: BT.709 limited -> full range RGB, 8 bit.
        let (exe, pre) = ffmpegCommand()
        // Select by presentation time, not by decode index: VFR clips (elgato_native) make AVAssetReader emit an extra first frame at PTS 0,
        // so the two decoders disagree on indices but agree on PTS.
        let sel = frames.map { "between(t\\,\(String(format: "%.6f", $0.pts - 0.004))\\,\(String(format: "%.6f", $0.pts + 0.004)))" }.joined(separator: "+")
        var ref = Data()
        var used = ""
        for flags in ["bilinear+accurate_rnd+full_chroma_int", "bicubic+accurate_rnd+full_chroma_int"] {
            let vf = "select=\(sel),scale=in_range=tv:out_range=full:in_color_matrix=bt709:in_h_chr_pos=0:in_v_chr_pos=128:flags=\(flags),format=rgb24"
            let r = runProcess(exe, pre + ["-v", "error", "-i", path, "-vf", vf, "-fps_mode", "passthrough", "-an", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"], capture: true)
            guard r.status == 0, r.data.count == w * h * 3 * idx.count else {
                print("FAIL  ffmpeg reference conversion (\(flags)): status \(r.status), \(r.data.count) bytes (expected \(w * h * 3 * idx.count)) \(r.out)")
                return false
            }
            if used.isEmpty { ref = r.data; used = flags; continue }
            // keep whichever flag set agrees better with ours (chroma up-scaling filter is not part of the BT.709 matrix/range conversion under test)
            if meanAbsError(ours, ref, w, h).mean > meanAbsError(ours, r.data, w, h).mean { ref = r.data; used = flags }
        }
        print("  reference: ffmpeg scale in_range=tv out_range=full in_color_matrix=bt709 chroma left-sited, flags \(used) (best of bilinear/bicubic chroma up-scaling)")

        // 3. compare
        let e = meanAbsError(ours, ref, w, h)
        print("  all pixels: mean abs error R \(fmt(e.mean3[0], 3)) G \(fmt(e.mean3[1], 3)) B \(fmt(e.mean3[2], 3)) (mean \(fmt(e.mean, 3))), max R \(e.max[0]) G \(e.max[1]) B \(e.max[2])")
        print("  saturated pixels (top 5% chroma, reference chroma >= \(e.chromaThreshold) codes, \(e.satCount) px): mean abs error \(fmt(e.satMean, 3))")
        print("  per frame mean abs error: \(e.perFrame.map { fmt($0, 3) }.joined(separator: ", "))")
        var ok = true
        func bar(_ pass: Bool, _ text: String) { print("\(pass ? "PASS" : "FAIL")  \(text)"); if !pass { ok = false } }
        bar(e.mean3.max()! < 1.5, "mean abs error per channel max \(fmt(e.mean3.max()!, 3)) codes (bar < 1.5)")
        bar(e.satMean < 3, "saturated-colour pixels mean abs error \(fmt(e.satMean, 3)) codes (bar < 3)")
        return ok
    }

    private struct ColourError {
        var mean3 = [0.0, 0.0, 0.0], mean = 0.0, max = [0, 0, 0]
        var chromaThreshold = 0, satCount = 0, satMean = 0.0
        var perFrame: [Double] = []
    }

    /// ours: BGRA images; ref: concatenated rgb24 frames.
    private static func meanAbsError(_ ours: [TImage], _ ref: Data, _ w: Int, _ h: Int) -> ColourError {
        var e = ColourError()
        var hist = [Int](repeating: 0, count: 256)
        ref.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let r = raw.bindMemory(to: UInt8.self).baseAddress!
            for f in 0..<ours.count {
                let q = r + f * w * h * 3
                for i in 0..<(w * h) { let a = Int(q[i * 3]), b = Int(q[i * 3 + 1]), c = Int(q[i * 3 + 2]); hist[max(a, b, c) - min(a, b, c)] += 1 }
            }
            var acc = 0, thr = 255
            let total = w * h * ours.count
            while thr > 0 && acc + hist[thr] < total / 20 { acc += hist[thr]; thr -= 1 }
            e.chromaThreshold = thr
            var sums = [0, 0, 0], satSum = 0
            for f in 0..<ours.count {
                let q = r + f * w * h * 3, p = ours[f].p
                var frameSum = 0
                for i in 0..<(w * h) {
                    let dr = abs(Int(p[i * 4 + 2]) - Int(q[i * 3])), dg = abs(Int(p[i * 4 + 1]) - Int(q[i * 3 + 1])), db = abs(Int(p[i * 4]) - Int(q[i * 3 + 2]))
                    sums[0] += dr; sums[1] += dg; sums[2] += db
                    frameSum += dr + dg + db
                    e.max[0] = max(e.max[0], dr); e.max[1] = max(e.max[1], dg); e.max[2] = max(e.max[2], db)
                    let a = Int(q[i * 3]), b = Int(q[i * 3 + 1]), cc = Int(q[i * 3 + 2])
                    if max(a, b, cc) - min(a, b, cc) >= thr { e.satCount += 1; satSum += dr + dg + db }
                }
                e.perFrame.append(Double(frameSum) / Double(3 * w * h))
            }
            let px = Double(total)
            e.mean3 = sums.map { Double($0) / px }
            e.mean = e.mean3.reduce(0, +) / 3
            e.satMean = e.satCount > 0 ? Double(satSum) / Double(3 * e.satCount) : 0
        }
        return e
    }

    // MARK: - clip iteration shared by quality

    private struct PairIn { var index: Int; var a: Frame, b: Frame, c: Frame; var madBC: Double; var tB: Double }

    /// Decodes every frame at source size and calls body for each (A,B,C) triple: consecutive distinct frames (isNew marks them),
    /// or in truth mode (A,B,C) = (frame 2k-2, frame 2k, frame 2k+1). body returns false to stop early.
    private static func forEachPair(path: String, truth: Bool, interp: Bool = false, maxSeconds: Double, isNew: [Bool]?,
                                    body: (PairIn) throws -> Bool) throws -> (frames: Int, pairs: Int) {
        let reader = try TClip.open(path, size: nil, maxSeconds: maxSeconds)
        defer { reader.cancel() }
        var ring: [(Frame, [UInt8])] = []
        var i = 0, pairs = 0, kept = 0
        while let raw = reader.next(id: 0) {
            defer { i += 1 }
            let distinct = truth || (i < (isNew?.count ?? 0) ? isNew![i] : true)
            guard distinct else { continue }
            var f = raw; f.id = UInt64(truth ? i : kept); kept += 1
            ring.append((f, TClip.signature(f.image)))
            if ring.count > (truth ? 4 : 3) { ring.removeFirst() }
            let a: (Frame, [UInt8]), b: (Frame, [UInt8]), c: (Frame, [UInt8])
            // truth + interp: endpoints = two 30 fps frames (2k, 2k+2), b = the real 60 fps frame between them (live-equivalent)
            if truth && interp { guard i % 2 == 1, ring.count == 4 else { continue }; a = ring[0]; b = ring[1]; c = ring[2] }
            else if truth { guard i % 2 == 1, ring.count == 4 else { continue }; a = ring[0]; b = ring[2]; c = ring[3] }
            else { guard ring.count == 3 else { continue }; a = ring[0]; b = ring[1]; c = ring[2] }
            let mad = TClip.mad(b.1, c.1)
            pairs += 1
            if try !body(PairIn(index: pairs - 1, a: a.0, b: b.0, c: c.0, madBC: mad, tB: b.0.pts)) { break }
        }
        return (i, pairs)
    }

    /// Pre-pass: decode at 960x540 and mark distinct frames with predict_probe's rule (noise = median of the lowest 35% of
    /// consecutive-frame luma MADs, threshold = max(0.05, 3 * noise + 0.03)).
    private static func detectDistinct(_ path: String, maxSeconds: Double) throws -> (isNew: [Bool], mad: [Double], gaps: String, frames: Int, noise: Double, threshold: Double) {
        let reader = try TClip.open(path, size: (960, 540), maxSeconds: maxSeconds)
        defer { reader.cancel() }
        var prev: [UInt8] = [], d: [Double] = [], pts: [Double] = []
        while let f = reader.next(id: 0) {
            pts.append(f.pts)
            let cur = TClip.grid(f.image, rowStep: 4, colStep: 2)
            d.append(prev.isEmpty ? .nan : TClip.mad(prev, cur))
            prev = cur
        }
        let s = d.filter { !$0.isNaN }.sorted()
        guard !s.isEmpty else { throw PlayerError.io("clip has fewer than 2 frames") }
        // predict_probe's rule, raised to 10% of the typical distinct-frame level: re-encoded duplicates reach MAD 0.4-0.9 on the GTA clips,
        // distinct frames sit at 13-15 (static scenes below the threshold are treated as duplicates, which only drops pairs with nothing to predict).
        let noise = s[s.count * 35 / 100 / 2], top = Array(s[(s.count * 6 / 10)...]), level = top[top.count / 2]
        let thr = max(0.05, 3 * noise + 0.03, 0.1 * level)
        let isNew = d.map { $0.isNaN || $0 > thr }
        var last = -1.0, hist = [Int: Int]()
        for (k, n) in isNew.enumerated() where n { if last >= 0 { hist[Int(((pts[k] - last) * 60).rounded()), default: 0] += 1 }; last = pts[k] }
        let gaps = hist.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " ")
        return (isNew, d, gaps, d.count, noise, thr)
    }
}

// MARK: - helpers (file private)

fileprivate var tKeepAlive: [AnyObject] = []

/// <out>/<test>/<clip>-<yyyyMMdd-HHmmss>/, created, never reused (a suffix is added if the name exists) so runs cannot overwrite each other.
fileprivate func runDir(_ c: Config, _ test: String, _ clipPath: String) throws -> String {
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    let clip = ((clipPath as NSString).lastPathComponent as NSString).deletingPathExtension
    let base = "\(c.out)/\(test)/\(clip)-\(f.string(from: Date()))"
    var d = base, n = 1
    while FileManager.default.fileExists(atPath: d) { n += 1; d = "\(base)-\(n)" }
    try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    print("output directory: \(d)")
    return d
}

fileprivate func fmt(_ x: Double, _ digits: Int = 2) -> String { x.isFinite ? String(format: "%.\(digits)f", x) : "nan" }

fileprivate func pct(_ v: [Double], _ q: Double) -> Double {
    let s = v.filter { $0.isFinite }.sorted()
    guard !s.isEmpty else { return .nan }
    let x = q * Double(s.count - 1), lo = Int(x), hi = min(lo + 1, s.count - 1)
    return s[lo] + (s[hi] - s[lo]) * (x - Double(lo))
}

fileprivate func csvSplit(_ line: String) -> [String] {
    var out: [String] = [], cur = "", quoted = false
    for ch in line {
        if ch == "\"" { quoted.toggle() } else if ch == "," && !quoted { out.append(cur); cur = "" } else { cur.append(ch) }
    }
    out.append(cur)
    return out
}

/// Runs the main run loop in slices so main-queue work (display links, timers) keeps being serviced while a test waits.
fileprivate func pump(_ seconds: Double) {
    let end = Date(timeIntervalSinceNow: seconds)
    repeat {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        Thread.sleep(forTimeInterval: 0.005)
    } while Date() < end
}

fileprivate func memInfo() -> (rss: Double, foot: Double) {
    var basic = mach_task_basic_info()
    var bc = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let r1 = withUnsafeMutablePointer(to: &basic) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(bc)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &bc) } }
    var vm = task_vm_info_data_t()
    var vc = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let r2 = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vc)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vc) } }
    return (r1 == KERN_SUCCESS ? Double(basic.resident_size) : .nan, r2 == KERN_SUCCESS ? Double(vm.phys_footprint) : .nan)
}

/// Relative paths are searched for in the current directory and its parents, then upward from the executable.
fileprivate func findFile(_ p: String) throws -> String {
    let fm = FileManager.default
    if p.hasPrefix("/") || p.hasPrefix("~") {
        let full = (p as NSString).expandingTildeInPath
        if fm.fileExists(atPath: full) { return full }
        throw PlayerError.io("file not found: \(p)")
    }
    for start in [fm.currentDirectoryPath, Bundle.main.bundleURL.deletingLastPathComponent().path] {
        var d = URL(fileURLWithPath: start)
        for _ in 0..<8 {
            let cand = d.appendingPathComponent(p).path
            if fm.fileExists(atPath: cand) { return cand }
            d.deleteLastPathComponent()
        }
    }
    throw PlayerError.io("file not found: \(p) (searched upward from the current directory and the executable)")
}

fileprivate func ffmpegCommand() -> (exe: String, pre: [String]) {
    FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") ? ("/opt/homebrew/bin/ffmpeg", []) : ("/usr/bin/env", ["ffmpeg"])
}

@discardableResult
fileprivate func runProcess(_ exe: String, _ args: [String], capture: Bool = false) -> (status: Int32, out: String, data: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    do { try p.run() } catch { return (-1, "cannot run \(exe): \(error)", Data()) }
    var errData = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    g.wait()
    p.waitUntilExit()
    let text = String(decoding: capture ? errData : data + errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (p.terminationStatus, text, capture ? data : Data())
}

fileprivate func writePNG(_ mem: UnsafeMutableRawPointer, _ w: Int, _ h: Int, to path: String) throws {
    guard let ctx = TText.context(mem, w, h), let img = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw PlayerError.io("cannot create PNG \(path)") }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw PlayerError.io("cannot write PNG \(path)") }
}

fileprivate final class TReport {
    private var lines: [String] = []
    func add(_ s: String) { print(s); lines.append(s) }
    func write(to path: String) throws { try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8) }
}

fileprivate final class TBox<T>: @unchecked Sendable { var value: T? ; init() {} }

/// Runs an async body to completion from synchronous code.
fileprivate func blocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = TBox<Result<T, Error>>(), sem = DispatchSemaphore(value: 0)
    Task.detached { do { box.value = .success(try await body()) } catch { box.value = .failure(error) }; sem.signal() }
    sem.wait()
    return try box.value!.get()
}

// MARK: - images and metrics

fileprivate struct TRect { var x: Int, y: Int, w: Int, h: Int }

/// Shared-storage BGRA image the GPU can blit into and the CPU can read.
fileprivate final class TImage {
    let w: Int, h: Int, buf: MTLBuffer
    var p: UnsafeMutablePointer<UInt8> { buf.contents().assumingMemoryBound(to: UInt8.self) }
    init(_ w: Int, _ h: Int) throws {
        guard let b = GPU.shared.device.makeBuffer(length: w * h * 4, options: .storageModeShared) else { throw PlayerError.gpu("cannot allocate \(w)x\(h) readback buffer") }
        self.w = w; self.h = h; buf = b
    }
}

fileprivate final class TLuma {
    let p: UnsafeMutablePointer<UInt8>
    init(_ w: Int, _ h: Int) { p = .allocate(capacity: w * h) }
    deinit { p.deallocate() }
}

fileprivate final class TReadback {
    private let queue = GPU.shared.makeQueue("tests.readback")
    func read(_ tex: MTLTexture, into img: MTLBuffer) throws {
        let w = tex.width, h = tex.height
        guard tex.pixelFormat == .bgra8Unorm, img.length >= w * h * 4 else {
            throw PlayerError.gpu("readback: texture \(w)x\(h) \(tex.pixelFormat) does not fit a \(img.length) byte BGRA buffer")
        }
        guard let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { throw PlayerError.gpu("readback: no command buffer") }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: img, destinationOffset: 0, destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        guard cb.status == .completed else { throw PlayerError.gpu("readback failed: \(String(describing: cb.error))") }
    }
}

/// Real frames through the production Video.prepare, read back to the CPU. Three cached images, least recently used evicted.
fileprivate final class TConverter {
    private let video: Video, rb: TReadback
    private var imgs: [TImage] = [], ids: [UInt64?] = [nil, nil, nil], used = [0, 0, 0]
    private var clock = 0
    init(_ v: Video, _ rb: TReadback) { video = v; self.rb = rb }

    func image(for f: Frame) throws -> TImage {
        clock += 1
        if let k = ids.firstIndex(where: { $0 == f.id }) { used[k] = clock; return imgs[k] }
        let w = CVPixelBufferGetWidth(f.image), h = CVPixelBufferGetHeight(f.image)
        if imgs.isEmpty { imgs = try (0..<3).map { _ in try TImage(w, h) } }
        let k = used.indices.min { used[$0] < used[$1] }!
        try convert(f, into: imgs[k])
        ids[k] = f.id; used[k] = clock
        return imgs[k]
    }

    func copy(of f: Frame) throws -> TImage {
        let img = try TImage(CVPixelBufferGetWidth(f.image), CVPixelBufferGetHeight(f.image))
        try convert(f, into: img)
        return img
    }

    private func convert(_ f: Frame, into img: TImage) throws {
        let box = TBox<Picture>(), sem = DispatchSemaphore(value: 0)
        video.prepare(f) { p, _ in box.value = p; sem.signal() }
        guard sem.wait(timeout: .now() + 10) == .success, let pic = box.value else {
            throw PlayerError.gpu("Video.prepare gave no picture within 10 s (dropped?)")
        }
        defer { pic.lease.release() }
        try rb.read(pic.texture, into: img.buf)
    }
}

fileprivate struct TScore {
    var psnr = [0.0, 0.0, 0.0]   // R, G, B
    var pooled = 0.0             // from the mean of the three channel MSEs
    var ssim = 0.0               // luma
    var hud = [0.0, 0.0]         // pooled RGB PSNR over the HUD rects
}

fileprivate enum TMetrics {
    /// Pixels per million (BGRA) where |pred - truth| exceeds |B - truth| by more than 32 codes in some channel: places where
    /// generating made the picture clearly worse than not generating (2026-11-29, for the owner's hair / blob reports).
    static func worseThanRepeat(_ pred: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, _ truth: UnsafePointer<UInt8>, w: Int, h: Int) -> Double {
        let bands = 32
        var counts = [Int](repeating: 0, count: bands)
        counts.withUnsafeMutableBufferPointer { cnt in
            DispatchQueue.concurrentPerform(iterations: bands) { k in
                var c = 0
                for y in (h * k / bands)..<(h * (k + 1) / bands) {
                    var i = y * w * 4
                    for _ in 0..<w {
                        for ch in 0..<3 {
                            let t = Int(truth[i + ch])
                            if abs(Int(pred[i + ch]) - t) > abs(Int(b[i + ch]) - t) + 32 { c += 1; break }
                        }
                        i += 4
                    }
                }
                cnt[k] = c
            }
        }
        return 1e6 * Double(counts.reduce(0, +)) / Double(w * h)
    }

    /// Moving pixels only (luma of ref and prev differ by > 8 codes): mean |Laplacian| of cand luma over that of ref luma
    /// (1 = as sharp as the real frame, < 1 = softer), the share of the real frame's detail the candidate has at the same place
    /// with the same sign (sum of min(|Lc|, |Lr|) where signs agree, over sum |Lr|; ghost edges do not count), and the mean signed
    /// RGB difference cand - ref in codes. Added 2026-11-30.
    static func detail(_ cand: UnsafePointer<UInt8>, _ ref: UnsafePointer<UInt8>, _ lc: UnsafePointer<UInt8>, _ lr: UnsafePointer<UInt8>,
                       _ lp: UnsafePointer<UInt8>, w: Int, h: Int) -> (Double, Double, [Double]) {
        let bands = 48
        let out = UnsafeMutablePointer<Int>.allocate(capacity: bands * 7)
        defer { out.deallocate() }
        DispatchQueue.concurrentPerform(iterations: bands) { k in
            var dc = 0, dr = 0, n = 0, sr = 0, sg = 0, sb = 0, kept = 0
            for y in max(1, h * k / bands)..<min(h - 1, h * (k + 1) / bands) {
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    guard abs(Int(lr[i]) - Int(lp[i])) > 8 else { continue }
                    let c = 4 * Int(lc[i]) - Int(lc[i - 1]) - Int(lc[i + 1]) - Int(lc[i - w]) - Int(lc[i + w])
                    let r = 4 * Int(lr[i]) - Int(lr[i - 1]) - Int(lr[i + 1]) - Int(lr[i - w]) - Int(lr[i + w])
                    dc += abs(c); dr += abs(r)
                    if (c > 0) == (r > 0) { kept += min(abs(c), abs(r)) }
                    n += 1
                    let j = i * 4
                    sr += Int(cand[j + 2]) - Int(ref[j + 2]); sg += Int(cand[j + 1]) - Int(ref[j + 1]); sb += Int(cand[j]) - Int(ref[j])
                }
            }
            for (m, v) in [dc, dr, n, sr, sg, sb, kept].enumerated() { out[k * 7 + m] = v }
        }
        var t = [Int](repeating: 0, count: 7)
        for k in 0..<bands { for m in 0..<7 { t[m] += out[k * 7 + m] } }
        guard t[2] > 1000, t[1] > 0 else { return (.nan, .nan, [0, 0, 0]) }
        let n = Double(t[2])
        return (Double(t[0]) / Double(t[1]), Double(t[6]) / Double(t[1]), [Double(t[3]) / n, Double(t[4]) / n, Double(t[5]) / n])
    }

    static func psnr(_ sse: Double, _ n: Double) -> Double { sse <= 0 ? 100 : min(100, 10 * log10(255 * 255 * n / sse)) }

    /// Sum of squared error per channel (R, G, B) over a rect of two BGRA images with the same width.
    static func sse(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, w: Int, rect: TRect) -> [Double] {
        let bands = min(rect.h, 48)
        let out = UnsafeMutablePointer<Int>.allocate(capacity: bands * 3)
        defer { out.deallocate() }
        DispatchQueue.concurrentPerform(iterations: bands) { k in
            let y0 = rect.y + rect.h * k / bands, y1 = rect.y + rect.h * (k + 1) / bands
            var sr = 0, sg = 0, sb = 0
            for y in y0..<y1 {
                let pa = a + (y * w + rect.x) * 4, pb = b + (y * w + rect.x) * 4
                for x in 0..<rect.w {
                    let i = x * 4
                    let db = Int(pa[i]) - Int(pb[i]), dg = Int(pa[i + 1]) - Int(pb[i + 1]), dr = Int(pa[i + 2]) - Int(pb[i + 2])
                    sb += db * db; sg += dg * dg; sr += dr * dr
                }
            }
            out[k * 3] = sr; out[k * 3 + 1] = sg; out[k * 3 + 2] = sb
        }
        var t = [0.0, 0.0, 0.0]
        for k in 0..<bands { for c in 0..<3 { t[c] += Double(out[k * 3 + c]) } }
        return t
    }

    /// BT.709 luma, 8 bit (coefficients x256: 54, 183, 19).
    static func luma(_ img: UnsafePointer<UInt8>, _ out: UnsafeMutablePointer<UInt8>, w: Int, h: Int) {
        let bands = min(h, 48)
        DispatchQueue.concurrentPerform(iterations: bands) { k in
            for y in (h * k / bands)..<(h * (k + 1) / bands) {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    out[y * w + x] = UInt8((54 * Int(img[i + 2]) + 183 * Int(img[i + 1]) + 19 * Int(img[i]) + 128) >> 8)
                }
            }
        }
    }

    /// Mean SSIM over 8x8 windows at stride 4 (uniform window, C1 = 6.5025, C2 = 58.5225).
    static func ssim(_ x: UnsafePointer<UInt8>, _ y: UnsafePointer<UInt8>, w: Int, h: Int) -> Double {
        guard w >= 8, h >= 8 else { return .nan }
        let nx = (w - 8) / 4 + 1, ny = (h - 8) / 4 + 1
        let bands = min(ny, 48)
        let out = UnsafeMutablePointer<Double>.allocate(capacity: bands)
        defer { out.deallocate() }
        DispatchQueue.concurrentPerform(iterations: bands) { k in
            var acc = 0.0
            for wy in (ny * k / bands)..<(ny * (k + 1) / bands) {
                for wx in 0..<nx {
                    var sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0
                    for r in 0..<8 {
                        let o = (wy * 4 + r) * w + wx * 4
                        for c in 0..<8 {
                            let a = Int(x[o + c]), b = Int(y[o + c])
                            sx += a; sy += b; sxx += a * a; syy += b * b; sxy += a * b
                        }
                    }
                    let mx = Double(sx) / 64, my = Double(sy) / 64
                    let vx = Double(sxx) / 64 - mx * mx, vy = Double(syy) / 64 - my * my, cv = Double(sxy) / 64 - mx * my
                    acc += ((2 * mx * my + 6.5025) * (2 * cv + 58.5225)) / ((mx * mx + my * my + 6.5025) * (vx + vy + 58.5225))
                }
            }
            out[k] = acc
        }
        var t = 0.0
        for k in 0..<bands { t += out[k] }
        return t / Double(nx * ny)
    }

    /// candidate vs reference (both BGRA, same size). lumaCand/lumaRef are scratch planes; the reference plane is recomputed each call.
    static func score(_ cand: UnsafePointer<UInt8>, _ ref: UnsafePointer<UInt8>, _ lumaCand: UnsafeMutablePointer<UInt8>, _ lumaRef: UnsafeMutablePointer<UInt8>,
                      w: Int, h: Int, hud: [TRect]) -> TScore {
        var s = TScore()
        let full = sse(cand, ref, w: w, rect: TRect(x: 0, y: 0, w: w, h: h))
        let n = Double(w * h)
        s.psnr = full.map { psnr($0, n) }
        s.pooled = psnr(full.reduce(0, +) / 3, n)
        luma(cand, lumaCand, w: w, h: h); luma(ref, lumaRef, w: w, h: h)
        s.ssim = ssim(lumaCand, lumaRef, w: w, h: h)
        s.hud = hud.map { r in psnr(sse(cand, ref, w: w, rect: r).reduce(0, +) / 3, Double(r.w * r.h)) }
        while s.hud.count < 2 { s.hud.append(.nan) }
        return s
    }
}

// MARK: - clip decoding

fileprivate final class TClip {
    struct Info { var width: Int, height: Int, fps: Double, duration: Double }

    static func info(_ path: String) throws -> Info {
        try blocking {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw PlayerError.format("no video track in \(path)") }
            let size = try await track.load(.naturalSize), fps = try await track.load(.nominalFrameRate)
            let dur = try await asset.load(.duration)
            return Info(width: Int(size.width), height: Int(size.height), fps: Double(fps), duration: CMTimeGetSeconds(dur))
        }
    }

    private let reader: AVAssetReader, output: AVAssetReaderTrackOutput

    /// 420v (x420 for HDR / 10-bit clips, like FileSource), IOSurface-backed, colour attachments untouched. size nil = source size.
    static func open(_ path: String, size: (Int, Int)?, maxSeconds: Double) throws -> TClip {
        let (asset, track, desc): (AVURLAsset, AVAssetTrack, CMFormatDescription?) = try blocking {
            let a = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let t = try await a.loadTracks(withMediaType: .video).first else { throw PlayerError.format("no video track in \(path)") }
            return (a, t, try await t.load(.formatDescriptions).first)
        }
        let tenBit = HDR.decodeTenBit(desc)   // same rule as FileSource
        let r = try AVAssetReader(asset: asset)
        if maxSeconds > 0 { r.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxSeconds, preferredTimescale: 60000)) }
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                                                           : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                       kCVPixelBufferMetalCompatibilityKey as String: true]
        if let s = size { settings[kCVPixelBufferWidthKey as String] = s.0; settings[kCVPixelBufferHeightKey as String] = s.1 }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard r.canAdd(o) else { throw PlayerError.format("AVAssetReader cannot add the video output") }
        r.add(o)
        guard r.startReading() else { throw PlayerError.io("AVAssetReader.startReading failed: \(String(describing: r.error))") }
        return TClip(r, o)
    }

    private init(_ r: AVAssetReader, _ o: AVAssetReaderTrackOutput) { reader = r; output = o }
    func cancel() { reader.cancelReading() }

    /// Frame.pts = arrival = the file PTS in seconds (the quality test has no real arrivals).
    func next(id: UInt64) -> Frame? {
        while let sb = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            return Frame(id: id, pts: pts, arrival: pts, image: pb, format: CMSampleBufferGetFormatDescription(sb))
        }
        return nil
    }

    /// Luma samples on a rowStep x colStep grid (copy). Same code as the live whip detector.
    static func grid(_ pb: CVPixelBuffer, rowStep: Int, colStep: Int) -> [UInt8] { LumaGrid.grid(pb, rowStep: rowStep, colStep: colStep) }
    static func signature(_ pb: CVPixelBuffer) -> [UInt8] { grid(pb, rowStep: 8, colStep: 8) }

    static func mad(_ a: [UInt8], _ b: [UInt8]) -> Double { LumaGrid.mad(a, b) }
}

// MARK: - ffmpeg video export

fileprivate final class TFFmpeg {
    private let proc = Process(), pipe = Pipe()
    init(_ exe: String, _ args: [String], log: String) throws {
        FileManager.default.createFile(atPath: log, contents: nil)
        proc.executableURL = URL(fileURLWithPath: exe); proc.arguments = args
        proc.standardInput = pipe
        proc.standardError = FileHandle(forWritingAtPath: log)
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
    }
    func write(_ p: UnsafeRawPointer, _ n: Int) throws {
        let fd = pipe.fileHandleForWriting.fileDescriptor
        var off = 0
        while off < n {
            let k = Darwin.write(fd, p + off, n - off)
            if k < 0 { if errno == EINTR { continue }; throw PlayerError.io("ffmpeg pipe write failed: \(String(cString: strerror(errno)))") }
            off += k
        }
    }
    func finish() throws -> Int32 {
        try pipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        return proc.terminationStatus
    }
}

/// Composes the 3840x1080 side-by-side frames: each panel is the 4K (or 1080p) frame box-filtered to 1920x1080.
fileprivate final class TSideBySide {
    private let scale: Int
    private let mem = UnsafeMutableRawPointer.allocate(byteCount: 3840 * 1080 * 4, alignment: 16)
    private let ctx: CGContext?
    init(scale: Int) { self.scale = scale; ctx = TText.context(mem, 3840, 1080) }
    deinit { mem.deallocate() }

    func emit(real: UnsafePointer<UInt8>, predicted: UnsafePointer<UInt8>, w: Int, h: Int, to ff: TFFmpeg) throws {
        down(real, w, h, panel: 0); down(real, w, h, panel: 1)
        label("ORIGINAL (30 fps, every frame held for 2 slots)", panel: 0)
        label("60 fps: real frame", panel: 1)
        try ff.write(mem, 3840 * 1080 * 4)
        down(predicted, w, h, panel: 1)
        label("60 fps: PREDICTED frame", panel: 1)
        try ff.write(mem, 3840 * 1080 * 4)
    }

    private func label(_ s: String, panel: Int) {
        if let ctx = ctx { TText.draw(ctx, s, x: panel * 1920 + 20, y: 1080 - 52, size: 30, backdrop: true) }
    }

    private func down(_ src: UnsafePointer<UInt8>, _ w: Int, _ h: Int, panel: Int) {
        let dst = mem.assumingMemoryBound(to: UInt8.self)
        let s = scale
        DispatchQueue.concurrentPerform(iterations: 54) { k in
            for y in (1080 * k / 54)..<(1080 * (k + 1) / 54) {
                let d = dst + (y * 3840 + panel * 1920) * 4
                for x in 0..<1920 {
                    var acc = (0, 0, 0)
                    for dy in 0..<s { for dx in 0..<s {
                        let i = ((y * s + dy) * w + x * s + dx) * 4
                        acc.0 += Int(src[i]); acc.1 += Int(src[i + 1]); acc.2 += Int(src[i + 2])
                    } }
                    let n = s * s
                    d[x * 4] = UInt8((acc.0 + n / 2) / n); d[x * 4 + 1] = UInt8((acc.1 + n / 2) / n); d[x * 4 + 2] = UInt8((acc.2 + n / 2) / n); d[x * 4 + 3] = 255
                }
            }
        }
    }
}

fileprivate enum TText {
    /// CGContext over BGRA memory (row 0 = top), no alpha.
    static func context(_ mem: UnsafeMutableRawPointer, _ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: mem, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// White text, optionally on a translucent black backdrop. (x, y) is the baseline origin from the bottom-left.
    static func draw(_ ctx: CGContext, _ text: String, x: Int, y: Int, size: CGFloat, backdrop: Bool) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        if backdrop {
            let b = CTLineGetBoundsWithOptions(line, [])
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.6))
            ctx.fill(CGRect(x: CGFloat(x) - 8, y: CGFloat(y) - 8, width: b.width + 16, height: b.height + 16))
        }
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }
}

// MARK: - replay support

fileprivate final class TWire: @unchecked Sendable { var pipeline: Pipeline? }

/// Independent observer of the Presenter's `shown` callbacks (production wiring plus this tap).
fileprivate final class TShownMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var maxEpoch: UInt64 = 0, stale = 0, realShown = 0, predShown = 0, noPresented = 0
    private var realLat: [Double] = [], predLate: [Double] = [], predPresented: [Double] = [], predDue: [Double] = []

    func shown(_ p: Picture, _ presented: Double?) {
        lock.lock(); defer { lock.unlock() }
        if p.epoch < maxEpoch { stale += 1 } else { maxEpoch = p.epoch }
        if p.kind == .real { realShown += 1 } else { predShown += 1 }
        guard let t = presented else { noPresented += 1; return }
        if p.kind == .real { realLat.append(t - p.arrival) } else { predLate.append(t - p.due); predPresented.append(t); predDue.append(p.due) }
    }

    func snapshot() -> (stale: Int, realShown: Int, predShown: Int, noPresented: Int, realLat: [Double], predLate: [Double], predPresented: [Double], predDue: [Double]) {
        lock.lock(); defer { lock.unlock() }
        return (stale, realShown, predShown, noPresented, realLat, predLate, predPresented, predDue)
    }
}

fileprivate struct TTrace {
    var slots = 0, holds = 0, shown = 0, stale = 0, lockedDistinct = 0, lateCommits = 0
    var dupAfterMidpoint = 0             // real pictures presented in an epoch after that epoch's predicted midpoint was presented
    var realCommitLat: [Double] = []     // commit - arrival, one per source frame shown as a real picture (phase-free)
    var motionMs: [Double] = []
    var misses: [String: Int] = [:]      // never presented, excluding Motion's deliberate holds
    var holdReasons: [String: Int] = [:] // missReason starts with "motion fallback": whole-frame hold, B stays on screen
    var lateness: [Double] = []          // presented - due, per presented slot (seconds)
    var commitLate: [Double] = []        // commit - due, per slot with a commit time
    var drawableWait: [Double] = []      // per presented slot, when the Presenter reports it

    /// Reads the trace CSV by header name. A predicted slot = unique (epoch, fraction) among kind=predicted rows (the Pipeline writes one row per slot).
    /// Presented when some row has a presented time; otherwise its missReason decides: "motion ..." = deliberate hold, anything else = a miss.
    static func parse(_ path: String, refresh: Double) -> TTrace? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).filter { !$0.hasPrefix("#") }
        guard let head = lines.first else { return nil }
        let cols = csvSplit(String(head))
        func col(_ n: String) -> Int? { cols.firstIndex(of: n) }
        guard let kc = col("kind"), let ec = col("epoch"), let fc = col("fraction"), let dc = col("due"), let pc = col("presented"), let mc = col("miss_reason") else { return nil }
        let cc = col("commit"), wc = col("drawable_wait"), ac = col("arrival"), sc = col("src_id"), dsc = col("distinct"), lc = col("locked"), mm = col("motion_ms")
        var seenReal = Set<String>()
        var realPresents: [(epoch: UInt64, at: Double)] = []
        var midPresent: [UInt64: Double] = [:]
        var t = TTrace()
        var slot: [String: (late: Double?, commit: Double?, wait: Double?, reasons: Set<String>)] = [:]
        var presents: [(Double, UInt64)] = []
        for l in lines.dropFirst() {
            let f = csvSplit(String(l))
            guard f.count == cols.count, let epoch = UInt64(f[ec]) else { continue }
            let presented = Double(f[pc])
            if let p = presented { presents.append((p, epoch)) }
            if f[kc] == "real" {
                if let pr = presented { realPresents.append((epoch, pr)) }
                if dsc.map({ f[$0] == "1" }) == true, lc.map({ f[$0] == "1" }) == true { t.lockedDistinct += 1 }   // ingest row: a locked distinct frame
                // shown row of a real picture: commit - arrival; the first one per source frame only (a restored B repeats the srcID)
                if let c = cc.flatMap({ Double(f[$0]) }), c > 0, let a = ac.flatMap({ Double(f[$0]) }), presented != nil, let id = sc.map({ f[$0] }), seenReal.insert(id).inserted {
                    t.realCommitLat.append(c - a)
                }
                continue
            }
            guard f[kc] == "predicted" else { continue }
            if let m = mm.flatMap({ Double(f[$0]) }), m > 0 { t.motionMs.append(m) }
            if let pr = presented { midPresent[epoch] = min(midPresent[epoch] ?? pr, pr) }
            let key = "\(epoch)/\(f[fc])"
            var s = slot[key] ?? (nil, nil, nil, [])
            let due = Double(f[dc])
            if let p = presented, let d = due { s.late = p - d }
            if let c = cc.flatMap({ Double(f[$0]) }), c > 0, let d = due { s.commit = c - d }
            if let w = wc.flatMap({ Double(f[$0]) }), presented != nil { s.wait = w }
            // "mad=0.123" (ingest rows) and "held ..." (held duplicates) are annotations, never misses
            if !f[mc].isEmpty, !f[mc].hasPrefix("mad="), !f[mc].hasPrefix("held") { s.reasons.insert(f[mc]) }
            slot[key] = s
        }
        t.slots = slot.count
        for (_, s) in slot {
            if let c = s.commit { t.commitLate.append(c); if c > refresh { t.lateCommits += 1 } }
            if let w = s.wait { t.drawableWait.append(w) }
            if let late = s.late { t.shown += 1; t.lateness.append(late); continue }
            let hold = !s.reasons.isEmpty && s.reasons.allSatisfy { $0.hasPrefix("motion fallback") }
            if hold { t.holds += 1; for r in s.reasons { t.holdReasons[r, default: 0] += 1 } }
            else { for r in s.reasons { t.misses[r, default: 0] += 1 }; if s.reasons.isEmpty { t.misses["no presented row and no reason", default: 0] += 1 } }
        }
        // a duplicate (or any real picture) shown after the midpoint of its own epoch: screen would read B, midpoint, B
        t.dupAfterMidpoint = realPresents.filter { r in midPresent[r.epoch].map { r.at > $0 } ?? false }.count
        var maxE: UInt64 = 0
        for (_, e) in presents.sorted(by: { $0.0 < $1.0 }) { if e < maxE { t.stale += 1 } else { maxE = e } }
        return t
    }
}

/// Stand-in for a second GPU client (OBS): a separate queue running a compute kernel for about 4 ms, then idle 2 ms, repeating.
fileprivate final class TGPULoad: @unchecked Sendable {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void burn(device float* buf [[buffer(0)]], constant uint& iters [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
      float v = buf[gid & 0xFFFFF] + float(gid);
      for (uint i = 0; i < iters; i++) v = fma(v, 1.000001f, sin(v) * 0.001f);
      buf[gid & 0xFFFFF] = v;
    }
    """
    private let queue = GPU.shared.makeQueue("tests.gpuload")
    private let pso: MTLComputePipelineState
    private let buf: MTLBuffer
    private var iters: UInt32 = 1000
    private let threads = 1 << 20
    private var running = false
    private(set) var busyMs = 0.0

    init() throws {
        let lib = try GPU.shared.library(source: TGPULoad.source)
        guard let fn = lib.makeFunction(name: "burn"), let b = GPU.shared.device.makeBuffer(length: 4 << 20, options: .storageModePrivate) else { throw PlayerError.gpu("GPU load setup failed") }
        pso = try GPU.shared.device.makeComputePipelineState(function: fn)
        buf = b
        for _ in 0..<30 {   // calibrate the dispatch to about 4 ms (min of three)
            let ms = (0..<3).map { _ in dispatchOnce() }.min()!
            busyMs = ms
            if abs(ms - 4) < 0.8 { break }
            iters = UInt32(max(1, min(5_000_000, Double(iters) * (1 + 0.8 * (4 / max(ms, 0.05) - 1)))))
        }
    }

    @discardableResult
    private func dispatchOnce() -> Double {
        guard let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return 0 }
        e.setComputePipelineState(pso); e.setBuffer(buf, offset: 0, index: 0)
        var it = iters; e.setBytes(&it, length: 4, index: 1)
        e.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return (cb.gpuEndTime - cb.gpuStartTime) * 1000
    }

    func start() {
        running = true
        Thread { [self] in while running { dispatchOnce(); usleep(2000) } }.start()
    }
    func stop() { running = false; usleep(30000) }
}
