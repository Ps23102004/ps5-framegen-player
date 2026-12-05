# Review of plan-astra.md (reviewer: Claude Fable 5.2)

Sources: `R` research/RESULTS.md, `P` research/PLAN.md, `C` base/codex-0.8/Sources/main.swift, `H` base/ps5audio-blackhole-stable.swift, `V` Smooth60-4K-Live-Verification.md, `B` BRIEF.md.

Checked and correct: display 24.2–24.7 ms p50, 25.2 / 40–42 ms p99 (measured, R); 720p 4.84 / 8.04 ms and 1080p 41.82 ms p99 (measured, R); scalers 0.63 vs 3.44 ms (measured, R); 16.68 ms midpoint window at N = 2 (P:59); both apps write `activeFormat` (C:2244–2247, upstream main.swift:1900–1902); 59.66 fps is preview only (V:6).

## 1. Findings

| # | Severity | Section | Problem, evidence | Smallest fix |
|---|---|---|---|---|
| 1 | major | 3, 4, task E | Audio is read from BlackHole, behind the helper's 90 ms ring (H:10; estimate from code). Real-only picture is C + Q + 24 ms. Sound cannot be played early, so it trails the picture unless C + Q exceeds about 66 ms plus output latency (arithmetic). Astra's ≤ 15 ms A/V bar then needs the picture delayed. | Read the Elgato audio directly; BlackHole as fallback. |
| 2 | major | 3 | The helper's offset is not constant: ring servoed ±0.5 % (H:48), re-primes after an underrun (H:42–56), restarts on device loss (H:5). Astra re-anchors on route, display and mode changes only. | As 1; otherwise re-calibrate on every helper underrun or restart. |
| 3 | major | 1, 2, 5 | +33.4 ms is presented as the cost of generation. It is the cost of N = 2; the floor is 16.7 ms (section 2). The "≤ 35 ms median" bar passes a design 16.7 ms slower than possible. | State the floor; log arrival-to-pick phase; add N = 1 as a later task. |
| 4 | minor | 4 | "65 ms playback buffer, measured" is a constant (C:381), 4K mode only; other modes start at 40 ms (C:2228). Nobody measured it (V:8). | Relabel "setting". |
| 5 | minor | 6, 8 | Task checks carry no numbers; no card or Codex 0.8 baseline is filmed before code; no question about which format OBS sets. | Add all three. |

## 2. Frame generation: +16.7 or +33.4 ms

S = 16.68 ms (one 59.94 Hz slot). φ = time from B's arrival to the next pick point, 0 ≤ φ < S. k = compute plus overhead.
- Real-only: B is picked at arrival + φ.
- Framegen: the midpoint cannot be picked before arrival(B) + k, and B follows one slot later. Added delay = S if k ≤ φ, else 2S (arithmetic, for k < S).
- PLAN.md pacer: reserved slot = baseline + N (P:39, P:147). N = 2 gives 33.37 ms in every phase (P:45) and the midpoint gets 16.68 ms + φ, so 720p p99 8.04 ms (measured, R) + 1.1 ms overhead (estimate, P:52) always fits. P has no N = 1 row; there the midpoint gets only φ.

Astra is right for the pacer that exists and was simulated; +33.4 ms is the only constant figure. I am right that the floor is 16.7 ms: N = 1 works when φ > k, about 63 % of phases at k = 5.9 ms, mean added delay about 22.8 ms (estimates).

My plan understated the price. The clocks drift (one phase cycle per 334 s at 50 ppm, estimate, P:156), so N must flip between 1 and 2. P treats a change of N as an epoch change (P:119) and `pacer_sim.py` covers fixed N only, so my T5 check does not cover my own rule. Each flip is a visible step and needs hysteresis.

Recommendation: fixed N = 2 first (Astra). N = 1 only after logs show the φ distribution and flip rate.

## 3. Audio source

- **Latency:** direct is better by about 90 ms (estimate, H:10) plus BlackHole buffering (not measured). Direct also gives capture timestamps on the same session clock as video, so only the card's own A/V offset needs a trim.
- **Not disturbing OBS:** BlackHole is safer on paper: nothing new touches the card. Direct adds a second client beside the helper.
- **Evidence that two AVCaptureSession clients can read the Elgato audio at once: none in this repository.** Nothing on the Elgato was measured (R:71), audio is listed unmeasured (P:306), and sharing gate G3 was never run (P:89). Codex 0.8 opens the card's audio itself (C:2191), but V:16 does not say whether the helper was running. CoreAudio inputs normally allow several clients (general knowledge, not tested here); this card already drops audio for OBS's direct reader (B), so test it.
- **Decision:** extend Astra's task A: second audio client for 10 minutes, helper underrun and overrun counters (H:147) unchanged. Pass → direct. Fail → BlackHole, accepting a delayed picture or late sound.

## 4. Differences

| Point | Astra | Fable | Better |
|---|---|---|---|
| Framegen cost | fixed +33.4 ms | +16.7 or +33.4 ms by phase | Astra first; Fable's floor later |
| Audio source | BlackHole + calibration | Elgato direct | Fable, gated by task A |
| Sync target | calibrated photon time, acoustic check | presentedTime + trim slider | Astra (photon offset unmeasured, R) |
| AirPods, present path | wired default; CADisplayLink + nextDrawable | same | equal |
| Code layout | five files in `Player/` | one file | Fable, not decisive |
| Stream check | matched 30 min runs + recording A/V | 30 min vs same-day baseline | Astra |
| Glass test | ≥ 30 repeats, paired | 10 events | Astra |
| Pass bars, code references | proposed, relative; no lines | numeric; by line | Fable |
| First step | sharing probe | film card and Codex 0.8 baseline | Fable |

## 5. Verdict

**Astra plan acceptable as the base: yes**, with edits:
1. Task E reads the Elgato directly once task A passes the two-client audio test; BlackHole is the fallback.
2. Section 2 states the 16.7 ms floor and the N = 2 choice; add an N = 1 task after phase logs exist.
3. Relabel the 65 ms figure as a setting.
4. Add a baseline filming task before B, numeric bars per task, and the OBS format question.
