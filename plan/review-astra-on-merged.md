| Earlier finding | Status | Evidence in PLAN.md |
|---|---|---|
| A‑1 · Budget and pacer disagree | **Closed** | §§1–2, 4, 6 use fixed N=2 for the baseline. T9–T10 give adaptive pacing its own simulation and verification. |
| A‑2 · Card-delay subtraction | **Closed** | §5 M1/M5 report Mac-minus-LG at matching screen rows and leave absolute card delay unmeasured. |
| A‑3 · Direct audio and fallback | **Not closed** | §§3, 7 specify BlackHole on audio-only failure, but §6 requires all of T4 to pass before T5. Split T4’s verdict. Require video coexistence, then use the audio result to select direct capture or calibrated BlackHole. |
| A‑4 · Sync timing and citations | **Closed** | §§3, 5 distinguish source PTS from callback arrival, count output latency once, and verify sync acoustically at the ear. |
| A‑5 · Interpolation deadlines | **Closed** | §§4, 6 require consecutive safe pairs, one outstanding VT request through completion, and a detector benchmark in T7. |
| A‑6 · Probe arguments and acceptance | **Closed** | §§5–6 supply the required counter source in T3, gate midpoint yield in M3, and run the T2 comparator off-stream. |

**Latency arithmetic checks out (§2).** Pick→`presentedTime` was **24.2–24.7 ms p50, measured**. Assuming uniform arrival phase, the **estimated** mean pick wait is 8.34 ms. That gives **32.5–33.0 ms real-only**. Adding two display slots, **33.37 ms estimated**, gives **65.9–66.4 ms at N=2**. Both totals estimate callback→reported presentation. [Measured probe results](/Users/parthsingh/Developer/ps5-framegen/research/RESULTS.md:143)

**Remaining majors beyond A‑3**

- **§§2, 7 — Beat direction and scope.** If the delivered rates are 60.00 and 59.94, the **estimated** beat period is `1 / (60.00 − 59.94) ≈ 16.7 s`. The source gains one frame position per cycle. Fixed N=2 adds delay and experiences the same drift. Replace “a repeated frame” with a dropped or coalesced source position, potentially a skipped midpoint. Have T4 verify both rates and T9 decide N=1 viability.
- **§§4, 6 — Capture preset.** The installed SDK declares `.inputPriority` `API_UNAVAILABLE(macos, visionos)`. Omit the preset assignment. In T4, observe the active format, delivered format and cadence before, during and after each open/close cycle. Fail video coexistence on even a transient change. [Installed SDK header](/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/AVFoundation.framework/Headers/AVCaptureSessionPreset.h:161)
- **§6 — T5 decision gate.** “Card + ≈66” includes an unknown and has different endpoints from filmed T2. Use the Mac-side estimate as a provisional budget and reserve the optical comparison against T2 for M5.

OK to start T1-T4: yes