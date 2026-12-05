# Review of round 7 (Claude Fable 5.2 standing in for GPT 6.2 Astra, read-only, 2026-11-29)

**No P1 remains.** All seven round-6 findings are answered correctly. I found 2 P2 and 4 P3; neither P2 is in the capture/present path.

This was a source and diff review only. I ran nothing, and the new `LiveSource.start` path has still never executed against a card (Sol did not verify it, and the lead's two live checks stop at device lookup). Runbook step K0 (`--gen 1 --seconds 10`) is its first real test.

## Round-6 findings

| R6 | Verdict | Evidence |
|---|---|---|
| P1 real after own midpoint | Fixed | `sweep()` is gone. A `.submitted` slot now ends only through `shown`, `onDiscard`, stop, or ring eviction; eviction cannot hit the current epoch, because slots are created only on distinct frames, which bump the epoch. The watchdog retires on the presenter queue before the main hop (Presenter.swift:537). `discarded()` also accepts `.armed`, so a discard that beats `fire()`'s state update is not lost (Pipeline.swift:450). |
| P1 stop/fatal races live start | Fixed | State is under one lock; start and teardown are both on `sessionQueue`; teardown is enqueued exactly once (`requestStop`, LiveSource.swift:344). Stop before or during start is latched and polled, including the permission wait. |
| P2 Syphon stop | Fixed | No new `gpuDone.enter` after `stopped`; the marker sits behind the worker's current iteration; Syphon's own completion handler is added before ours, so it has run when `notify` stops the server. |
| P2 file start race | Fixed | `FileSource.start` is back on main with `stop` (Main.swift:112). |
| P2 renegotiation forwards bad video | Fixed | Transfer function is in the signature; validation runs before forwarding; `rejectedFormat` is terminal. The fault is raised before the changed buffer is ingested, so it is stamped with the new capture generation. Video, Motion and Presenter all re-size on a supported change. |
| P3 `--seconds` for file | Fixed | Timer is armed for live only (Main.swift:100). |
| P3 HUD texture reuse | Fixed | `hud = try? PresentHUD` (Presenter.swift:534). |

## Regression hunt

None of the asked-about failure modes is present:

- **`sessionQueue.sync` in start vs teardown:** teardown is always `async`, so nothing waits on the session queue except the start caller, which is a dedicated background queue.
- **`videoQueue.sync` in teardown vs a delegate calling fatal:** `fatal` and `fault` never block (`requestStop` only enqueues; Main's `onFatal` is `main.async`), so the delegate returns and teardown proceeds.
- **Lock held while enqueuing:** only `async` and `group.enter` run under the lock.
- **Teardown twice or never:** once by construction. It never runs only if `startRunning()` never returns; main then gives up after 1.5 s and exits.
- **`stop()` off main:** returns without waiting by design; every caller in Main is on main.
- **Lease via `onDiscard`:** `drop` releases the pump's reference once; the commit's extra retain is released in the completed handler; late handlers for a retired serial are ignored. No double release or leak.
- **Pump after reset:** `scheduled` stays true while paused and the post-attach `continueOrIdle` re-pumps. It resumes whenever main runs one block.

## Findings

| Severity | Where | Trigger and consequence | Smallest fix |
|---|---|---|---|
| **P2** | Main.swift:19 | The early latch handler is installed before the `--test` branch and Tests has no signal handling. Ctrl-C and SIGTERM are now silently ignored for every `--test` run (replays, matrix); only `kill -9` or Ctrl-\ stops them. New in round 7. | Move the `signal(s) { earlySignal = $0 }` line to the first line of `run()`. |
| **P2** | Main.swift:56-62, TOMORROW.md:165 | SIGINT is `SIG_IGN` plus a main-queue source. If main is hung, or `stop()` blocks in `pipeline.stop()`'s `q.sync`, Ctrl-C does nothing, which is exactly the case the runbook sends the owner to Ctrl-C for. Not new in round 7, but it matters today. | Put the signal sources on a global queue: `DispatchQueue.main.async { stop() }` plus `asyncAfter(3 s) { _exit(130) }`. Or add "Ctrl-\ if Ctrl-C does nothing; the display mode is then not restored" to the runbook. |
| **P3** | Presenter.swift:537-547 | A commit retired as discarded at 250 ms can still reach the glass on the old layer before main swaps layers. In a scene that went static (same epoch), the next duplicate is then shown: B, midpoint, B on screen with `dupAfterMidpoint` still 0. It needs a stall of 250 ms or more, so it is one slight back-step after a visible freeze. | Accept. A present cannot be recalled. |
| **P3** | Pipeline.swift:1021-1038, Presenter.swift:516-548 | Selftest case 14 adds no coverage: `slotHolds` does not depend on time, so "+1.3 s" tests the same pure function. The reattach path at lines 539-547 is never run by any test, since headless returns at line 538. | After today: inject the attach step so a test can delay it. |
| **P3** | LiveSource.swift:324-327, :536 | A mid-run change to a size outside 2160p/1440p/1080p now ends the run with exit 3 instead of a fault. Any transfer-tag change (for example untagged to 709) causes one pipeline reset. Both follow Astra's request; with the device format locked, a size change is unlikely. | None today. If the card sends an odd-size no-signal frame, change size-only rejects to drop-and-fault. |
| **P3** | Presenter.swift:498-504, :538 | The pump stays paused until main runs the attach block, and an occluded window or sleeping display that yields no presented handler causes a layer rebuild every 250 ms. Predates round 7. | None. Repeated `retired a commit after 250 ms` lines with a frozen picture mean main is stuck or the window is not on screen. |

## Re-check of the lead's two Main.swift fixes (round 8, read-only)

**OK. No P1 or P2.** Diff read against `Player/scratch-sonnet-sources/Main.swift.bak-lead-r8`; nothing run by me, and the 5 s forced-exit path is unexercised.

- **Latch move:** correct. `--test` and `--help` keep the default Ctrl-C; the latch still covers all of `run()`'s initialization.
- **`stop()` race:** none. The signal handler only does `main.async { stop() }`; Esc, `onFatal`, `onFinished`, the `--seconds` timer and the early-latch check are all on main, so the unlocked `stopped` flag is still touched by one thread.
- **`_exit` during display-mode restore:** safe. The mode is set with `.forAppOnly` (Presenter.swift:891), so the system reverts it when the process dies, mid-restore or not. Only the trace CSV tail and the "stopped" stats can be lost.
- **5 s timer after a clean exit:** cannot fire; `exit()` ends the process first. A second Ctrl-C just queues a no-op `stop()` and a second timer.
- **P3, not new:** a signal during a hung initialization (before the sources exist) is only latched, so Ctrl-C does nothing until init returns; Ctrl-\ still works. No change needed today.
