# Plan (Fable 5.2): lowest-latency PS5 → Mac with frame generation, in sync

Sources: `R` research/RESULTS.md, `C` base/codex-0.8/Sources/main.swift, `V` base/codex-0.8/Smooth60-4K-Live-Verification.md, `H` base/ps5audio-blackhole-stable.swift, `B` plan/BRIEF.md.

## 1 Verdict
1. Build a new small app (one Swift file) from `present_probe`'s vsync path plus three pieces of Codex 0.8. Do not extend Codex 0.8.
2. Expected Mac-side delay with frame generation: about 54 ms typical, 46–63 ms range (estimate, built from measured parts below), plus the card's unmeasured delay. Without it: about 33 ms.
3. Frame generation can never cost less than one refresh (16.7 ms) plus compute. Nothing removes that.
4. Sound is delayed to the picture on one host clock. That works on wired or built-in output; it cannot work on AirPods without delaying the picture.
5. First job is measurement, not code: card delay and a Codex 0.8 baseline, both by 240 fps phone video.

## 2 Latency budget (ms)
| Stage | No framegen | Framegen | Source |
|---|---|---|---|
| PS5 → card → USB → capture callback | unknown | unknown | never measured (R "Not measured"); Elgato quotes ~30 for its preview path (B) |
| Duplicate check | 0.04 | 0.04 | measured (R, luma sampler p50 38.8–40.8 µs) |
| Interpolation at 1280×720 | – | 4.8 p50, 8.0 p99 | measured (R) |
| Hold so the midpoint goes first | 0 | 16.7 (one 59.94 Hz slot) | estimate (arithmetic) |
| Wait for the next pick point | 0–16.7, mean 8.3 | 0–16.7, mean 8.3 | estimate (capture and display clocks are not locked) |
| Pick → glass, CADisplayLink + nextDrawable, 8 ms render delay, 59.94 Hz | 24.2–24.7 p50; p99 25.2 clean, 40–42 with GPU spikes | same | measured (R, G1 second method) |
| **Mac-side total, typical** | **≈ 33** | **≈ 54** (720p midpoints) | estimate |
| Audio output device | CoreAudio-reported | same | not measured |
| AirPods | 150–250 | 150–250 | estimate (B) |

Notes
- The research figure "33.4 ms hold" (R) is the slot-safe case. The exact rule: real frame B is shown one slot after the first pick point that follows `arrival(B) + compute`. So framegen adds 16.7 ms when compute fits before the next pick point and 33.4 ms when it does not (estimate: about 30 % of phases at 5 ms compute, almost all at 15 ms). Hence 720p midpoints, not 1080p (12.8–18.1 ms p50, measured R).
- Codex 0.8 today: fixed 65 ms buffer in 4K mode, 40 ms adaptive (20–140) otherwise (C:381, C:2228, C:2492–2499), plus AVSampleBufferDisplayLayer's own delay, which nobody measured (V). Its true total is unknown.
- Cannot be cut: the 16.7 ms compositor refresh (R: no setting found), the one-slot hold, the card.
- Without frame generation the Mac path is pointless: the LG passthrough adds zero delay (B).

## 3 Sync design
- One clock: host time. Each video frame logs `captureHost` and `presentedTime`. `D` = running median of (presentedTime − captureHost) for real frames, updated at most once per 20 s (same rule as C:2484–2499, to avoid audible jumps).
- Audio sample captured at host time `t` is scheduled to leave the speaker at `t + D`: start the engine at `t + D − outputLatency`. `outputLatency` = CoreAudio device latency + safety offset + stream latency + buffer size. Codex 0.8 does this (C:1432) against a fixed 65 ms, not the measured `D`, with no drift handling (C:1419–1438).
- Drift between card and output clocks: reuse the ±0.5 % resampling ring from `H` (lines 12–75) with a target of about 10 ms instead of its 90 ms.
- The app opens the Elgato's audio in its own AVCaptureSession. It does not read BlackHole (that adds the helper's 90 ms ring, H:10) and does not touch the helper.
- Card's own picture-to-sound offset is unknown: one manual trim slider (ms), set once from test M4.
- AirPods: their delay (150–250 ms estimate) exceeds the whole video path (≈ 54 ms + card), and sound cannot be played early. Default: game sound on wired headphones, Mac speakers or the LG. Optional "match AirPods" switch delays the picture instead; off by default because it ruins controller feel.
- Controller feel: the only levers are the ones in section 2. HUD shows live `D`; one key turns frame generation off (≈ 21 ms back, estimate). Tightest feel: play on the LG.

## 4 Architecture
New app, `app/main.swift`, target under 900 lines.
- Capture: AVCaptureSession on the Elgato, **never** `lockForConfiguration`/`activeFormat` (Codex 0.8 sets them at C:2244–2247, which is the OBS conflict). Take whatever format OBS has set. `alwaysDiscardsLateVideoFrames = true`.
- Reuse from Codex 0.8: `DuplicateDetector` (C:26–72), the VT interpolation wrapper (C:119–260), the PCM conversion (C:1383–1417).
- Present: the probe's vsync path (CADisplayLink clock, `nextDrawable`, plain present, 8 ms render delay, `--drain-ms 2`, 59.94 Hz app-only display mode). Reason: 24 ms measured, with `presentedTime` per frame (R); AVSampleBufferDisplayLayer reports no per-frame presented time, so audio cannot be matched to it.
- Pacer: the slot rule already simulated and ported (R Phase 1b; `pacer_sim.py`, `present_probe --pacer-selftest`). Midpoint late → show the real frame, never queue.
- Real frames shown at capture resolution; midpoints generated at 1280×720 and scaled with MetalFX (3.4–4.7 ms GPU, measured R).
- Not built: recording, upscale options, before/after view, 120 fps.

## 5 Measurement and pass bars
| Id | What | How | Pass |
|---|---|---|---|
| M1 | Card + Mac vs LG | 240 fps phone (4.17 ms/frame) films LG and Mac side by side, 10 sharp scene changes, average | reported; no bar (first measurement) |
| M2 | Baseline | M1 with Codex 0.8 running | reported |
| M3 | In-app video | CSV per frame: captureHost, pick, presentedTime | real-only p50 ≤ 35, framegen p50 ≤ 60, p99 ≤ p50 + 17; ≥ 99.5 % of intervals in 16.68 ± 2 ms (bar from R) |
| M4 | Sound vs picture | (a) app test mode: white flash + click scheduled for the same instant; (b) a PS5 menu move; both filmed at 240 fps with sound, after filming one hand clap to calibrate the phone | within ± 20 ms on wired output |
| M5 | Glass to glass | M1 with the new app | at least 20 ms below M2; M1 − M3 gives card delay |
| M6 | Stream | 30 min with OBS live on all three outputs | OBS render-lag and encoder-skipped frames not above a same-day baseline without the app; helper underruns unchanged; card format unchanged |

Capture timestamps are Mac arrival times, so M3 excludes the card; only M1/M5 see it. `presentedTime` was never checked against a camera (R).

## 6 Tasks (in order; reviewer never the implementer)
| Id | Owner | Files | Input | Output | Check | Reviewer |
|---|---|---|---|---|---|---|
| T1 | Owner + Sonnet 5.5 | none | Codex 0.8 app, phone | M1, M2 numbers in `plan/measure.md` | 10 events each, raw frame counts listed | Fable |
| T2 | Sonnet 5.5 | none (existing probe) | `present_probe --mode vsync --render-delay-ms 8 --drain-ms 2`, 5 min, OBS streaming | saved report | p50 ≤ 26 ms; glitches per 15 s recorded | Astra |
| T3 | Sol | `probes/capture_probe.swift` | OBS and helper running | card format, fps, AABB cadence, callback jitter; `activeFormat` before = after | no `lockForConfiguration` in source; OBS picture unchanged | Fable |
| T4 | Opus 5.5 | `app/main.swift` | T3 format, probe vsync code | real-only player + M3 CSV | M3 real-only bar | Astra |
| T5 | Opus 5.5 | same | C:26–72, C:119–260, pacer | framegen + fallback | pacer selftest hash equals `pacer_sim.py`; M3 framegen bars | Astra |
| T6 | Sol | same | H ring, C:1383–1438 | audio on measured `D`, trim slider, flash + click test mode | logged (speaker time − glass time) within ± 5 ms; helper underruns unchanged | Fable |
| T7 | Owner + Fable | `plan/measure.md` | finished app | M4, M5, M6 | bars in section 5 | Astra |

T4 starts only if T1–T3 show the idea is worth it (question 4).

## 7 Risks and cuts
- GPU spikes with OBS push p99 to 40–42 ms and cause 4–5 glitches per 15 s (measured under ffmpeg load, R). Cuts in order: midpoints at 960×540; MetalFX off (bilinear, 0.63 ms, R); frame generation off.
- Two apps on the card's video at once was never tested (R); T3 decides. If it fails there is no plan B that keeps OBS on the card.
- Artifacts: 5 of 9 stills minor, 1 obvious, green top-edge fringe in 7 (R); 720p midpoints will be softer.
- Phase drift flips the hold between 16.7 and 33.4 ms: a visible step.
- All R timings were taken under load; with OBS they may be worse.

## 8 Questions for the owner
1. Play on the Mac's built-in screen (all measurements) or the LG driven by the Mac (needs its own display test)?
2. Game sound on wired headphones or speakers instead of AirPods, and OBS monitoring of PS5 audio turned off while the app plays it?
3. Which card format does OBS set (1440p60?), and may the app rely on OBS being open first?
4. At what M1/M5 total do you stop: is card + ≈ 54 ms acceptable?
5. Do you have a phone with 240 fps video and a way to place the Mac and LG in one shot?
