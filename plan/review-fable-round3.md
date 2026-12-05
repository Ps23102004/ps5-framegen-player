# Review round 3: Motion ripple fix, AudioOut headroom, Pipeline verify/dup rules, Presenter wake/watchdog

Reviewer: Claude Fable 5.2. Read-only; nothing built or run. "M" = measured by me from the final matrix traces, soak log and quality logs.

## Verdicts

- **Pipeline.swift: REJECT until item 1 is fixed.** The new hold rule re-shows B after the midpoint in 19-40% of epochs (M). Items 2 and 3 are P2.
- **Motion.swift: ACCEPT WITH FIXES.** The ripple is visibly reduced; occlusion edges still tear, and the evidence is in-sample.
- **AudioOut.swift: ACCEPT WITH FIXES.** The callback is real-time safe. The underrun counter no longer means what the test bar assumes.
- **Presenter.swift: ACCEPT.** One P3 race; the watchdog is untested.

## Pipeline.swift

1. **P1, a duplicate is shown after its own midpoint.** Pipeline.swift:463. The rule now holds only while a slot is not `.done`, but `shown()` marks the slot done as soon as the prediction is presented. The 2:2 duplicate arrives at the same moment (+16.7 ms) and reaches `onPrepared` about 2.5 ms later, so it often loses the race and is submitted as a real picture. The screen shows B, midpoint, B, C. M, final matrix gen 2: cell 1 has 147 of 380 shown midpoints followed by their duplicate (222 held); cell 2 has 71 of 380. Soak: predShown 12,218, dupHeld 9,765. The coverage figure (87.4%) counts these midpoints as shown. This came from my round-2 item 8, which was wrong as written. Fix: hold when any slot of the epoch is not done **or finished as shown**; show the duplicate only if every slot missed. Add a test bar: no non-held duplicate before `epochArrival + period - 0.25 slot` in an epoch with a shown prediction.
2. **P2, dup-phase rescue drops the lock on encoded duplicates.** Pipeline.swift:132-135. M, cell 1: two of three lock losses in 15 s follow a duplicate-phase frame called distinct (MAD 1.25 after distinct frames of 10-11 codes; MAD 0.97). Soak: 295 dup-phase-new, 91 lock losses, 504 phase flips, 1,030 frames skipped unlocked in 10 minutes. The bar (0.3 codes above the last 16 duplicates) was tuned on colourA. Live HDMI duplicates are near zero, so this is mostly a test-clip cost, but it depresses every coverage number. Fix: also require `d >= 0.5 x` the last expected-new MAD (slow 60-distinct content has similar MAD at both phases), or require two consecutive rescues before the phase is touched.
3. **P2, verify policy acts late and can be defeated.** Pipeline.swift:513-527 with Motion.swift:751-757. `verify` is asynchronous and read-and-clear, so the verdict used at frame n is for the forecast of frame n-1. "Skip that frame" skips the frame after the bad one. After a skip, the next verdict is discarded (`generatedForPrev` false, line 525) and the following one is nil, so a second consecutive bad needs three more frames, two of them generated. Alternating good/bad never pauses. Fix: tag verdicts with the epoch they judge, count discarded verdicts too, and pause on 2 bad of the last 4. M: soak had 90 skips and 0 pauses, so the pause path was never exercised end to end.
4. **P3.** The V fallback (line 427) also feeds V when a watchdog retired a frame that was never shown. `hudLine` is fine: one `q.sync`, no sorting.

## Motion.swift

5. **P2, occlusion edges still tear.** `after_pair251_a05.png`: purple spikes along the dark LED pole on the bright panel, and torn shards at the hoodie sleeve and hem. `after_pair452_a05.png`: shirt contours are gone (clear win over `before_`), white specks remain on the shoulder edge. The consistency term (warp, line 335) only bites above 2.5-4 low-res px of vector disagreement and samples a block-resolution field bilinearly, so the transition band is partly confident. Fix: take the minimum confidence over the source footprint, or compare against the nearest block vector, not the interpolated one.
6. **P2, low-contrast moving objects.** `field_clean` (lines 255-271): a block under about 2 codes of mean gradient whose vector differs from its 3x3 median by 1-3 px gets `mix(v, med, t)` and confidence `1 - t`. Smoke, shadows and distant objects on flat ground get a vector that is neither theirs nor the background's, blended with B: a soft double image. Prefer a hard choice (own or median) with the penalty, not a mixed vector.
7. **P2, evidence is in-sample.** lamMax 48, knee 2, 1/3 px and 2.5/4 px were tuned on truth and colourC, and the final quality run uses the same clips. The blind judge saw the tuning crop. Hold out one clip. M: quality RESULT is **FAIL** for colourA 4k60 (wins 89.0%) and colourA 4k30 (87.8%), bar 90%; LOG row 57 does not say so.
8. **P2, static pairs are outside every bar.** M: truth static pairs (n=126) lose 4.6 dB on average, p10 -24.6 dB, worst -39 dB (repeat 62 dB, predicted 23 dB); colourA 4k30 static pairs lose 23 dB each. Motion that stops is extrapolated onward. Not introduced this round, but item 3 weakened the only guard. Add a static-pair bar.
9. **P3.** The warp-time consistency term is not in the whole-frame fallback statistic, so a frame can pass the mean-confidence gate and still be mostly B, yet count as predicted. Fallback thresholds (0.25/0.35) were not retuned after the penalty; truth falls back on 14.0% of pairs. `block_refine` computes `tex` on all 256 threads; only 75 need it. On the VTOF path `cw = lowW / gridW` (line 260) is a one-pixel texture estimate if the flow grid equals the low-res size; check. Cost is fine: motion p99 8.5 ms, unchanged.

## AudioOut.swift

10. **P2, underruns no longer cover a source that stops.** AudioOut.swift:1086-1091. A dropout is counted only when data resumes. Audio that dies mid-stream reads 0, and the matrix bar "audio underruns 0" passes on it. Fix: keep the count as is, add a `dryMs` gauge (time since the last written callback while the ring has had audio), show it in the HUD and bar it in tests.
11. **P2, soak shows 3 underruns.** M: `soak-final.log` reports 3, as info, with the note that the clips carry no audio, which contradicts LOG row 53. Under the new rule these are 3 resumed, audible dropouts (possibly clip loop points). Explain them or bar them.
12. **P3, sync.** Minimum margin 4 to 6 ms and headroom 1.5 to 2 ms add 2.5 ms of audio delay whenever video delay is short (8.67 ms measured). `unavoidableLag` (line 1054) omits `buffer + margin`, so the HUD under-reports lateness in that case.
13. Checked: the callback additions are one extra atomic ring read, arithmetic and a stored tuple; no allocation, lock or call out. `shortfall = extra - buffer - headroom` is independent of the margin, so there is no feedback loop. The first dry callback of a stall adds at most about one buffer.

## Presenter.swift

14. **P3, backoff check and clear are two lock sections** (lines 283-284). A real submitted between them posts a second pump. Do both in one `withLock`.
15. **P3, watchdog untested.** It sits in the non-simulated branch (lines 457-464); the matrix and soak are headless. One closure per commit (240 per second) is acceptable. A watchdog retire reports no presented time, which feeds item 4.

Unverified: everything on a real display (drawable blocking, presented handlers, watchdog), live capture, Syphon.
