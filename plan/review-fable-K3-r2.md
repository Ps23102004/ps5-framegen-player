# K3 round 2 review (Claude Fable 5.2, substituting for Astra)

Read all 935 lines of `research/probes/syphon_spike.swift`; built to scratch, ran `--selftest` five times (M3 Pro). No hardware run.

## 1. Astra's findings

1. **Closed.** Unknown/compressed FourCCs return nil and are filtered; no candidate left is a thrown error (:100-110, :118, :128).
2. **Closed, fails closed.** Format and both durations are compared right after `startRunning`, 1 s later and at exit; a mismatch throws before `report` (:724-730, :758-763, :765-772, :785, :792-794).
3. **Closed.** Siting is read from the buffer, then the format description, default left (:203-209); offset applied at :166, :366. Checked by hand: 4:2:0 gives +0.5 luma px for left/top, −0.5 for bottom, 0 when not subsampled. Sign is right.
4. **Closed.** `inFlight.wait(timeout: .now())`, separate `gpuBackpressure` outcome (:605-608).
5. **Closed.** Delivery only writes the preallocated ring and swaps the mailbox (:568-582); descriptor reused (:272, :300); results under their own lock (:405, :442).
6. **Closed.** Disconnect and runtime-error observers registered before start, both reach drain, report, `server.stop()` and a failing exit (:746-753, :782-797).

## 2. New defects

- **A (likely blocks the first hardware run; unverified).** `configure` unlocks the device before `startRunning` (:663-666, :756). On macOS the session may re-pick the format at start unless the lock is held across `startRunning`. Then :758 rejects every run. Fails closed. Fix: unlock after `startRunning` returns.
- **B (crash instead of an error message).** Any throw after `Pipeline` is created but before `drain()` frees `wake` while the worker is blocked on it (:520, :535, :591). libdispatch traps on that. Paths: :757 and :881. Fix: `pipeline.drain()` before those throws.
- **C (low).** A `.failed` ending skips the exit mismatch check (:785) yet prints the benchmark (:796).
- **D (low).** Up to 5 capture buffers are held at once (mailbox, worker, 3 slots). A small Elgato buffer pool would show as `didDrop`.

No data race found. Mailbox and free-slot list are locked (:577-580). A pixel buffer cannot be released while the GPU reads it: the slot holds buffer and wrappers until the completed handler (:618-627, :636-637). One shared target is safe because one serial command queue orders each render and blit. No deadlock or double finish: `finish` runs on main, first reason wins (:734-737).

**Selftest coverage.** It runs the real `submit` → mailbox → worker → convert → publish path. Not covered: capture delegate, PTS conversion, format selection, mismatch logic, disconnect. Frame age is 0 by construction. One buffer is reused, so pool pressure is untested. Bars are sampled at their centres, so a wrong chroma-offset sign would still pass.

## 3. GPU time

Five runs, same source: p50 0.87-1.27 ms, p99 3.3-5.8 ms. So 6.8 / 17.8 ms is not this code's cost. The figure is `gpuEndTime − gpuStartTime` (:624), which stretches when the GPU is shared or clocked down; that GPU was probably not idle.

No avoidable work on the hot path: no `waitUntilCompleted` (only the selftest readback, :866), no per-frame texture creation, cached wrappers. Syphon's one internal full-frame blit cannot be skipped through the public API and is inside the ~1 ms.

Cheapest useful change: log wall time from callback to completed handler. That is what the display budget pays, and it is unmeasured today.

Seen: 5, 0, 2, 2, 0 backpressure drops per run despite p99 under 6 ms. Probably first-frame warm-up; unconfirmed (selftest writes no CSV).

## Accept: yes

Smallest fixes before the hardware run:
1. Hold the device lock until `startRunning` returns (A).
2. `pipeline.drain()` before the throws at :757 and :881 (B).
3. Add callback-to-completion ms to the log; let the selftest write the CSV.
