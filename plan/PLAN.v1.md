# Merged plan: lowest-latency PS5 → Mac player with frame generation, in sync

Judge: Claude Fable 5.2. Base: plan-fable.md plus plan-astra.md's pacing, calibration and acceptance tests.
Labels: **M(R)** measured (research/RESULTS.md), **E** estimate, **S** observed this session (OBS scene file). `C` codex-0.8 main.swift, `H` ps5audio-blackhole-stable.swift, `P` research/PLAN.md. Times in ms.

## 1 Verdict
1. Measure first: T1–T4 need no app code and decide whether to build.
2. Then one small new app: real frames first, then generation with a fixed two-slot pacer.
3. Mac-side delay: about 33 real-only, about 66 with generation (E, from M(R) parts), plus the card's delay, never measured.
4. Generation cannot cost less than one refresh, 16.7 (E); a mode nearer that floor comes only after phase logs.
5. Sound matches the picture on wired output; AirPods cannot match without delaying the picture.

## 2 Latency budget
| Stage | Real only | Generation (N=2) | Source |
|---|---|---|---|
| PS5 HDMI out → capture callback | C | C | never measured; Elgato's ≈30 (E) is its preview path |
| Wait for next pick point | mean 8.3 (0–16.7) | same | E; clocks unlocked |
| Hold on real frames | 0 | 33.4 | E (P:39–45), every phase |
| Midpoint at 1280×720 | – | 4.84 p50, 8.04 p99, inside the hold | M(R); 1440p downscale unmeasured |
| Pick → `presentedTime` | 24.2–24.7 p50; p99 25.2 clean, 40–42 with GPU spikes | same | M(R), OBS absent |
| `presentedTime` → photons | P | P | never measured |
| **Mac-side total** | **≈33** | **≈66** | E |
| Sound, direct from card | 10 ring + device latency | same | E; latency read from CoreAudio |
| Sound via helper + BlackHole | +90 | +90 | E (H:10) |
| AirPods | 150–250 | same | E (brief) |

- N=1 mode (later): hold 16.7 when compute fits before the next pick point, else 33.4; mean ≈21.7, total ≈55 (E). Each change of N is a visible step.
- Card reports 60.00 fps (S), display runs 59.94 Hz: if real, phase cycles every 16.7 s (E). T4 measures it.
- A queued drawable adds 16.7 until dropped (M(R)). Cannot be cut: compositor refresh, hold, card.
- Codex 0.8's 65 is a setting (C:381), not a measurement.

## 3 Sync design
- One host clock. Per frame, log source PTS, callback arrival, pick and `presentedTime` separately.
- `D` = median(`presentedTime` − capture time) of real frames + trim. A sample captured at `t` sounds at `t + D`, started early by the output's reported latency, counted once.
- Source: the app's own session on the Elgato audio, only if T4 passes. Otherwise BlackHole, picture delayed by the measured excess, re-calibrated on every helper underrun or restart.
- Drift: `H`'s ±0.5 % resampling ring, target 10 (E). `D` changes only on re-anchor: route, display mode, N, generation on/off.
- Trim slider, set from M4, absorbs P and the card's picture-to-sound offset.
- One audible path: mute OBS monitoring of "PS5 Audio" while the app plays. Helper → BlackHole → OBS stays untouched (S).
- AirPods (today's route, S): wired or Mac speakers by default; optional "match AirPods" delays the picture and shows the cost.
- Controller stays on the PS5. One key returns to real frames (≈33 back, E). Tightest feel: LG passthrough.

## 4 Architecture
New app, `app/main.swift`, under 900 lines (E). Not built: recording, 120 Hz, before/after view.
- Capture: never write `activeFormat` or frame durations (C:2244–2247 is the OBS conflict); `sessionPreset = .inputPriority` against implicit renegotiation, proven by T4. Takes what OBS set: 2560×1440 420v 60.00 fps (S).
- Present: CADisplayLink, late `nextDrawable()`, plain `present()`, render 8 after the tick, 2 drain, 59.94 Hz. It reports `presentedTime` per frame; AVSampleBufferDisplayLayer does not.
- Pacer: fixed N=2 from `pacer_sim.py`, bounded storage. Generate only from consecutive distinct frames in locked cadence; on a cut or miss, hold the previous real image and discard stale work.
- Interpolation: asynchronous VT, one request outstanding until completion (Codex's semaphore wrapper can time out mid-work, C:228). Reuse Codex's detector, PCM conversion, SDR colour tags. Real frames at capture resolution; midpoints at 720p, scaled.

## 5 Measurement and pass bars
Bars are E. 240 fps video resolves 4.17 per frame. ≥ 30 events per mode and route.
| Id | What and how | Pass |
|---|---|---|
| M1 | Today's path: film LG passthrough and OBS full-screen projector at matching rows, with controller press; phone microphone at an AirPod; clap to calibrate | reported: Mac − LG, click − flash |
| M2 | Comparator: M1 with Codex 0.8, OBS not streaming | reported |
| M3 | In-app CSV per frame | capture → presented p50 ≤ 35 real, ≤ 70 N=2; p99 ≤ p50 + 17; ≥ 99.5 % of intervals 16.68 ± 2; ≤ 1 glitch per 15 s; midpoints on ≥ 99 % of eligible pairs |
| M4 | Flash + click test mode and a PS5 menu move, filmed with sound at the ear | error ≤ 15 p95, wired |
| M5 | M1 with the app, both modes | generation adds ≤ 35 median; app below M2 by more than the 95 % interval (target 20) |
| M6 | Matched 30 min runs, OBS alone then with the app: YouTube 1440p60 20 Mbps, Twitch + Kick 1080p60 6 Mbps, VideoToolbox H.264 (S) | no rise in render lag, encoder lag or dropped frames; 0 audio gaps; format unchanged; game and mic in sync in the recording |

Mac − LG includes both panels' response; absolute card delay is out of scope.

## 6 Tasks
One worker call each, in order. **O** owner at the Mac (PS5 on, playing, phone camera); **P** PS5 and OBS left running, nobody playing; **U** unattended.
| Id | Owner | Where | Files; input → output | Numeric check | Reviewer |
|---|---|---|---|---|---|
| T1 | owner + Sonnet 5.5 | O | `plan/measure.md`; current OBS setup → M1 | 30 events, raw frame counts, median and p95 | Fable |
| T2 | owner + Sonnet 5.5 | O | same; Codex 0.8 → M2 | 30 events; card back at 2560×1440 60.00 | Astra |
| T3 | Sonnet 5.5 | P | none; `present_probe --mode vsync --render-delay-ms 8 --drain-ms 2 --source counter --window full --display-mode native5994 --seconds 300` with OBS encoding → report | p50 ≤ 26, p99 ≤ 30, ≤ 1 glitch per 15 s | Astra |
| T4 | Sol | P | `research/probes/capture_probe.swift`; second video + audio client, 10 min, 5 open/close cycles → format, fps to 0.001, cadence, jitter, phase log | 0 format writes in source; format before = after; helper underruns +0; OBS dropped frames +0; 0 audio gaps in OBS recording | Fable |
| T5 | Opus 5.5 | P | `app/main.swift`; T4 format, probe present path → real-only player + CSV | M3 real-only bars | Astra |
| T6 | Opus 5.5 | U | same; `pacer_sim.py` → N=2 scheduler | selftest hash equals simulator over late arrivals and resets, 0 mismatches | Astra |
| T7 | Sol | P | same; detector, async VT → midpoints + fallback | detector p50 ≤ 0.1; midpoint ready p99 ≤ 16.7; 0 stale midpoints shown; M3 N=2 bars | Astra |
| T8 | Opus 5.5 | P | same; T4 audio result, `H` ring → sound on `D`, trim, flash + click mode | logged speaker time − `presentedTime` within ± 5 p95 over 10 min; helper counters +0 | Fable |
| T9 | Sol | U | `pacer_sim.py`; phase logs → N=1/N=2 simulation with hysteresis | mean added delay ≤ 25, ≤ 1 flip per 60 s; else stop | Astra |
| T10 | Opus 5.5 | P | `app/main.swift`; T9 → N=1 switch | hash equals T9; M3 bars | Astra |
| T11 | owner + Sonnet 5.5 | O | `plan/measure.md`; finished app → M4, M5 | section 5 bars | Astra |
| T12 | owner + Sonnet 5.5 | O | same; app + live stream → M6 | section 5 bars | Fable |

Gate: T5 starts only if T3 and T4 pass and the owner accepts card + ≈66 against T2.

## 7 Risks and cuts
- GPU contention from OBS (4–5 glitches per 15 s under ffmpeg load, M(R)). Cuts in order: bilinear instead of MetalFX (0.63 vs 3.44, M(R)), HUD off, midpoints at 960×540, generation off, LG only.
- Second video client disturbs OBS: no plan B keeps OBS on the card. Audio-only failure: BlackHole.
- A true 60.00 vs 59.94 beat: a repeated frame every 16.7 s (E), N=1 unusable.
- Every M(R) timing was taken without OBS.

## 8 Questions for the owner
1. Play on the built-in screen (all measurements) or the LG driven by the Mac (needs its own test)?
2. Wired headphones or speakers for game sound, with OBS monitoring of "PS5 Audio" muted?
3. What Mac − LG total makes you stop or stay on real frames?
4. 240 fps phone available, Mac and LG in one shot?
5. May T3, T4 and T12 use an unlisted stream or a local recording with the same encoders?

## 9 What changed and why
A-n: finding n of review-astra-on-fable.md. F-n: of review-fable-on-astra.md.
- Fixed N=2, total ≈66; N=1 after phase logs, own simulation and hash (A-1, F-3).
- Mac − LG reported directly, matching rows, controller filmed; no card delay by subtraction (A-2).
- Direct Elgato sound gated by T4; BlackHole fallback re-calibrated on underruns (A-3, F-1, F-2).
- Separate PTS and arrival logs, latency counted once, check at the ear; wrong Codex citations dropped (A-4).
- Detector benchmarked, asynchronous VT, generation only on safe pairs (A-5).
- Probe command completed, midpoint-yield bar, Codex comparator apart from the live stream (A-6).
- 65 relabelled a setting (F-4). Baseline filming first, numeric checks (F-5); S answers its format question.
- Adopted from Astra: bilinear-first cut, matched stream runs.

Rejected:
- Astra's five files: one file until 900 lines; layout is not decisive.
- Fable's ± 20 sound bar: Astra's 15 p95 is tighter and measurable.
- Fable's "20 below Codex 0.8" as a hard bar: now a target; claims need a difference beyond uncertainty.
- Astra's timed HDMI reference for absolute card delay: no such hardware here.
