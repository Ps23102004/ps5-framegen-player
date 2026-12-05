# Review of T4 `research/probes/capture_probe.swift` (Sol) — reviewer Fable

Read all 674 lines and the macOS 27 SDK headers; scratch build has 0 errors; no-device run prints "Elgato 4K S not found", exit 0. No device run.

**Accept: no** for the hardware run as written. Hard rules pass; fixes 1–5 below are about 50 lines. No blocker.

## What holds
- No format writes. The task's grep prints nothing; no `lockForConfiguration`, no `sessionPreset`, no connection frame-duration writes. Input is added before the output (505–520).
- `videoSettings = [:]` (541): `AVCaptureVideoDataOutput.h:86` defines the empty dictionary as "device native format"; `nil` would mean a preset-driven default. Audio settings stay nil, which is native (`AVCaptureAudioDataOutput.h:85`).
- KVO on `activeFormat` and both frame durations is already there (197–207), plus polling before, at start, every 1 s and after (579–585, 617, 624). An in-process transient is caught.
- PTS → host (247–252) is correct: `synchronizationClock` → `CMSyncConvertTime` → host clock, same timebase as `CACurrentMediaTime()`. "Jitter" is really arrival latency after PTS (p50/p99/max), as the task defined it.
- Teardown: `stopRunning` (576), delegates nil, then `queue.sync` drains late callbacks (564–567). Inputs are not removed explicitly; the session is freed by the autoreleasepool (618). No leak found.
- Audio gap rule (466) and both verdict lines (592–595, 658–659) match the task; the OBS/helper note is printed (657).

## Major
1. **Delivered format is never compared with the active format** (362). The baseline is the first delivered frame. If AVFoundation converts or scales under the default `.high` preset, every frame is consistently wrong and the verdict still says "delivered formats held". Fix: fail when delivered width/height/FourCC differs from the monitor's baseline; log `videoOutput.videoSettings` after commit.
2. **The default preset is the one implicit renegotiator, and the probe keeps cycling after it fires.** The source cannot prevent a session-driven format change (the header's only guard is holding the device lock, `AVCaptureDevice.h:276`, which is forbidden). It only detects it. After a FORMAT CHANGE in cycle 1 it opens the card four more times against OBS. Fix: on the first active or delivered change, stop the session and skip the remaining cycles.
3. **Delivered fps cannot answer 60.00 vs 59.94.** No `captureOutput(_:didDrop:from:)`, no interval-gap count. In a 115 s cycle at 60.000 (6900 frames), 7 dropped frames read 59.939. Fix: count drops, and report card rate as Σ round(dt / median dt) / span, with gaps (> 1.5 periods) counted.
4. **Duplicate = exactly 0** (379). The only data in the repo (`out/cadence/luma_mad_onfoot_2280_30s.csv`, compressed) has duplicates at 0.018–0.038 against 13 for new frames. Any 1-LSB noise on 1 % of samples makes every frame "new", so distinct fps reads 60 and cadence is lost. The 0.02 floor alone would fail too. Smallest fix: keep the probe's flag but label it "bit-identical", log grid phase for every timed frame (not only "new", 386–395), print luma MAD p5/p50/p95, and take the cadence from `cadence_ref.py run` on the CSV (`host_s`, `luma_mad` → `pts_s`, `diff`), which already has the adaptive bands.
5. **Display rate is nominal, on the wrong screen.** `CGMainDisplayID()` (612) may be the built-in panel; the play screen is the LG (PLAN §11). `maximumFramesPerSecond` is an integer. PLAN T4 asks for both rates to 0.001. Fix: list every active display with its mode rate, and state the measured rate comes from `present_probe` on the LG.

## Minor
- Whole-run fps (424) divides N frames by a span that includes the closed gaps and has N−1 intervals: with `--cycles 1 --seconds 600` the error is 0.0017 fps. The task's own formula; the open-cycle line (426) is the right one.
- The report gives phase first/last/min/max only (433). Add drift in ms/s and the beat period.
- No `AVCaptureDevice.requestAccess`: camera permission is "not asked", so cycle 1 can fail for a reason unrelated to the card.
- `ActiveFormat ==` uses object equality (175); a rebuilt formats array would raise a false change. Fails safe.
- Audio: a loss under half a buffer passes the 1.5× rule (task's threshold).

## Not verified
Behaviour on the Elgato itself: whether `.high` changes its format, whether the baseline read in a fresh process shows what OBS set, and whether duplicates are bit-identical on uncompressed capture.

## Round 2 (Sol's revision, 820 lines)
Scratch build 0 errors; no-device run exits 0; forbidden-call grep empty; a synthetic probe-schema CSV ran through `cadence_ref.py run`.

**Majors**
1. Closed. Delivered frames compared with the pre-capture active baseline (408–415, 752); `videoSettings` logged (695).
2. Closed. See "Safety stop".
3. Closed. Drops (391–393), gaps and slot-based card rate (492–502).
4. Closed. `bit_identical` (455), phase on every timed frame (418–427), MAD percentiles (514), `frame,pts_s,diff` aliases (91, 451).
5. Closed. All active displays (585–607, 776).

**Minors**
- Whole-run fps: not closed (488); labelled, harmless.
- Phase drift and beat: closed (503–505, 518); sign and 16.7 s for 60.00 are right.
- Permission preflight: closed (614–619, 738–747).
- Object equality: unchanged (181); `AVCaptureDevice.Format` overrides `isEqual:` (checked at runtime), so low risk.
- Audio half-buffer: unchanged (550); task's threshold.

**PLAN §12**
- Durations at every start and stop: met (253, 697, 708, 765; KVO 242–247).
- Beat comparison: not met. The beat is printed (518) without the ~8 s and 16.7 s references.

**Safety stop**
- It does stop before any further open or close. The first active or delivered change sets the reason once (200–203); the cycle loop breaks at 756, 758 and 766, and `runCycle` refuses to configure at 668 and to start at 698.
- A change raised inside our own `startRunning` cannot interrupt that call. The stop is queued behind it (207) and runs as soon as it returns; main also stops in the defer (658–660). If KVO stays silent, the poll at 708 catches it. No deadlock found: `record` never waits.
- Stopping is not a revert. The probe may not write the format, so if the card stays changed after our session closes, only OBS can put it back. The report never says so.

**New, minor**
- N1 (765–782): after an abort, print one line "format at exit X, baseline Y, restored yes/no; if no, re-apply the device in OBS". Sample again 1 s later.
- N2 (518): add the §12 line comparing the beat with ~8 s and 16.7 s.
- N3 (264–268): any transient during device open (an invalid duration, say) now aborts the run with no rate or phase data. Fails safe.

**Accept: yes.** N1 and N2 are two report lines and can go in before the run. Unverified without the card: the stop path and whether the default preset changes the format at all.

---
Lead (Claude Opus 5.5) follow-up to round 2, 2026-11-28: N1 added (after an abort, the probe waits 1 s and prints the format at exit vs baseline with "restored: yes/NO - re-apply the Elgato device in OBS"); N2 added (beat references line). Rebuilt with 0 errors; no-device run prints "Elgato 4K S not found", exit 0; forbidden-call grep empty. N3 left as is (fails safe). Not re-reviewed (report lines only).
