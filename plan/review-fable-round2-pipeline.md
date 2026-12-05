# Review round 2: Pipeline.swift, Presenter/Video fixes, replay evidence

Reviewer: Claude Fable 5.2, substituting for GPT 6.2 Astra (usage limit). Read-only review; nothing was built or run. Numbers marked M are measured by me from the trace CSVs on disk.

**Verdict: ACCEPT WITH FIXES.** Pipeline ownership, epoch and timer logic are sound: I found no stale-commit path and no lease leak or over-release. The replay test proves less than its PASS lines say (items 1 to 4), and one dup-hold case can discard real frames (item 5).

## Evidence caveat

The lead's trace no longer exists. Another worker re-ran the same command at 03:01 and overwrote `Player/out/replay/gen{1,2}/trace.csv`. The rerun reproduces the counts (815 real, 389 slots, 360 shown, 29 `motion fallback_conf`, 0 epoch regressions, 0 underruns) but not the latencies. Write each run to a timestamped directory.

## Does `replay` prove what it claims?

1. **P1, "360 of 360 eligible" hides coverage.** Tests.swift:412-416. The denominator is slots the Pipeline chose to request, minus holds. M: 587 distinct frames, 389 got a slot, 360 a shown midpoint: **61% of game frames**. 166 locked distinct frames were skipped, mostly by 6 verify suppressions in 20 s (1 s each plus relock), and 32 were unlocked. A pipeline that rarely generates passes at 100%. Fix: print and bar `shown / distinct` and the suppression count.
2. **P1, the real-frame regression bar measures grid phase.** Tests.swift:425-429. `presented` is the next simulated 240 Hz tick, and its phase against the 60 Hz source differs per process and per run. M, same build and arguments: gen 1 real p50/p99 was 6.32/6.34 ms in one run and 3.59/7.76 ms in the next; the lead saw 8.39/8.48. The bar cannot detect a regression under about 4 ms. Use `commit - arrival`, which is phase-free. M: gen 2 1.98/2.95 ms, gen 1 1.32/2.78 ms, so generation costs about 0.7 ms p50 on real frames.
3. **P2, "0 stale commits" is nearly vacuous here.** Tests.swift:1167. It checks only that epochs never decrease across `shown` callbacks. The headless sink has no `nextDrawable` wait, and at 2x the slot is due 16.7 ms before the next real (M: commit minus due p99 0.27 ms), so a prediction never meets a newer real. It cannot see same-epoch staleness either. Fix: add a 4x run with GPU load and a delayed-drawable sink, and assert no predicted commit after `due + refresh`.
4. **P2, holds can absorb real failures.** Pipeline.swift:596-598, Tests.swift:1217. Any `fallback*` or `skip*` counter that rose since `predict()` renames a not-ready slot to `motion ...`, and the test removes every `motion ` row from the denominator. `skip_pool`, `skip_engine` and `skip_gpu_error` are failures. A late `skip_stale` from the previous epoch can also relabel the current epoch's genuine not-ready slot. Fix: only `fallback_*` counts as a hold, and Motion should report the reason per epoch.
5. **Matrix not run.** Spec section 5 asks for 2:2 and 1:1, GPU load off and on, Syphon off and on with a consuming client. The evidence is one cell. The 1:1 and 60-distinct dup behaviour, `sourceFault`, `R` restore and 4x have no end-to-end test (`cadenceSelftest` covers the detector only). M: at 2x, ready minus due worst case is -5.0 ms; motion p99 is 8.5 ms, so the first 4x slot (due at +8.3 ms) will often be late.

What the run does show: timers fire within 0.3 ms of due, the 4K blit finishes in about 1.2 ms, and there is one row per slot (389 rows, 389 slots).

## Pipeline.swift defects

6. **P2, a held "duplicate" can be a real frame.** Pipeline.swift:447-450 with Cadence 114-119. The low-motion rescue applies only at the expected-new phase. At the duplicate phase any frame under the global `lo` is a duplicate; selftest 12 puts `lo` near 2.5 codes on encoded content. Slow 60 fps content after a 2:2 lock (menus, slow pans) is then held and replaced by an extrapolation. Those frames also feed `dupPhase` and the noise floor (lines 130-138), so the error reinforces itself. Clean HDMI duplicates are near zero, so live risk is lower. Fix: at the duplicate phase, if `d > dupK * median + dupAdd`, show the frame as real, cancel the slot, and keep it out of the noise statistics. Add a MAD column to the trace so this is checkable.
7. **P2, HUD summary blocks the pipeline queue.** Main.swift:68 with Pipeline.swift:694-701. Four times a second, HUD on or off, `summary` runs two `q.sync` blocks, builds a dictionary and sorts three rings of up to 8,192 samples on `q`. Estimate: 1 to 1.5 ms of blocking once the rings fill, delaying a real frame that lands in it. `replayOnce` has no such timer, so the test never sees it. Fix: copy under `q`, sort on the caller, and skip when the HUD is off.
8. **P3, held rule is wider than described.** Line 447 holds when a predict was *issued* for the epoch, not when a slot is still pending. Harmless for true duplicates; it widens item 6. Check `cur` for a pending, armed or submitted slot.
9. **P3, trace.** A held duplicate and a shown duplicate have identical ingest rows; add `miss_reason = held`. A `presented` callback arriving after the 250 ms sweep (line 606) loses its time and counts as a miss.
10. **P3, audio V.** Lines 413-421: no `presentedTime` means V is never set. Fall back to commit time plus half a refresh. V itself is computed correctly: reals only, restores excluded, median of 32, updated every 0.5 s.

Checked and correct: the gate makes "bump epoch, cancel armed, invalidate, submit real" atomic against `fire`. `onReady` runs on `q`, so the armed-to-submitted hop cannot be reordered. The re-armed-timer early fire is handled (574). Late predictions are never armed (550). Every Picture path releases exactly once, including `stop`, `sourceFault`, stale ready, no timer and superseded. The dup-show rule is right for 2:2 (midpoint held, a static repeat at +33 ms restores B; M: 7 such cases), 1:1 (repeat arrives past the threshold, shown) and 60-distinct (never locked, no slots).

## Round-1 items in Presenter and Video

- **#2 nil drawable: fixed.** Pending is kept and retried at 1, 2, 4, 8 ms. A newer real during backoff waits for the retry (up to 8 ms); wake immediately instead. P3.
- **#3 expiry: fixed** at three points (Presenter.swift:320, 339, 393), `due + measuredRefresh`. Not done: restoring B when an earlier fraction is still on screen (4x only). P3.
- **#5 format change: fixed** in Video.swift:323-328 (MAD history cleared, MAD = 255, so distinct and cut), and `onFault` is wired.
- **#6 commit timing: fixed**; the trace carries commit and drawable wait (wait is 0 headless).
- **New, P3:** if a presented handler never fires, `active` and `scheduled` stay set and the presenter stalls. Add a watchdog of a few refreshes.

Unverified: real `nextDrawable` blocking, vsync, sync on/off, live capture faults.
