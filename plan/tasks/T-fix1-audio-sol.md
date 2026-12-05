# Fix round 1: AudioOut.swift (owner: GPT 6.2 Sol)
Read plan/tasks/COMMON.md and Fable's review plan/review-fable-motion-audio-capture.md §2. AudioOut.swift is integrated (full app builds; AudioOut.selftest PASS when run by the lead). In the first replay (FileSource -> AudioOut to "BlackHole 2ch", 20 s) the lead measured 18 underruns (gen 2 run) and 54 (gen 1 run).
Fix (AudioOut.swift only):
- A1 High: margin at the write head. Use a peak-hold capture age A (max over the last 1 s, slow decay) and floor the added delay: extra = max(bufferFrames/rate + jitterMargin, V + trim - A - L) with jitterMargin default 6 ms (FileSource's strict timer can emit chunks up to ~9 ms late; capture chunks arrive in bursts). Log one line per underrun burst (rate-limited, at most 1/s) with extra, A, L, V and the chunk lateness, so the cause is visible.
- A2 High: the BlackHole tee gets the same floor (no zero-margin reads) and its underruns are counted and exposed (`teeUnderruns`).
- A3 Med: hold playback start until the first V arrives (or 1 s, whichever first); ignore V changes under 2 ms (hysteresis) so the resampler does not chase 4.17 ms present-grid flips.
- A4 Low: status shows the unavoidable lag max(0, A + L - V - trim) in ms ("audio late by X ms, cannot fix by delaying audio; use the match-AirPods video delay").
Keep the selftest passing and add a case for A1 (a producer that delivers chunks with up to 9 ms jitter must give 0 underruns once primed). Check: `Player/check.sh Sources/AudioOut.swift`. The lead runs the app. Final message: changes + checks.
