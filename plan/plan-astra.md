## 1. Verdict

Build a minimal Mac player with a real-frame mode first, then enable generation only after capture sharing passes with OBS streaming.  
Start on the built-in display at 59.94 Hz. Late drawable acquisition reached 24.2–24.7 ms median from frame pick to reported presentation, measured ([RESULTS.md](research/RESULTS.md)).  
Budget an extra 33.4 ms for generation, estimate ([pacer design](research/PLAN.md)). Each midpoint needs the next distinct game frame.  
Use wired player audio and keep the controller connected directly to the PS5. Give the owner an immediate real-frame switch.  
Judge success by filmed controller response, acoustic sync, and OBS output. Smooth60’s 59.66 displayed fps measured preview throughput alone, measured ([live verification](base/codex-0.8/Smooth60-4K-Live-Verification.md)).

## 2. Latency budget

Times are milliseconds. **M** means **measured ([RESULTS.md](research/RESULTS.md))** on the built-in display or in component probes under load, with OBS absent. **E** means **estimate**. Budgets follow a distinct **real** frame from HDMI output.

| Stage | Real frames only | With generation | Basis |
|---|---:|---:|---|
| HDMI out → video capture callback | C | C | Unknown. The vendor’s ≈30 ms preview estimate covers a different boundary ([brief](plan/BRIEF.md)). |
| Callback → eligible for frame pick | Q | Q | Local preparation plus slot phase. Phase alone E 0–16.7 on time. Sampled luma comparison M ≈0.04 median. Measure live copies and jitter. |
| Scheduled hold on real frames | E 0 | E 33.4 | Two display slots on the same baseline. Midpoint computation overlaps the hold. |
| Midpoint readiness | — | M 4.84 median / 8.04 p99 at 720p | E 16.68 nominal worst-phase budget after the second input arrives. Copy, dispatch and late arrival consume it. At 1080p, competing GPU work produced M 41.82 p99. |
| Pick → reported presentation, including GPU render | M 24.2–24.7 median | Same path, pending live verification | M 25.2 p99 in the clean short run, 40–42 with spikes. The clock tick precedes the pick by E 8, already inside the capture-to-pick accounting. |
| Reported presentation → photons at measured screen row | P | P | Unknown scanout and pixel response. Calibrate optically. |
| **HDMI out → photons, nominal** | **E C + Q + 24–25 + P** | **E C + Q + 58 + P** | A queued drawable can add M ≈16.7 until drained. Controller transport, game sampling and console rendering precede HDMI output. |
| HDMI audio → ear | A + W + O | A + W + O | Measure A through capture/helper/BlackHole, W as player wait, O through output hardware to ear. Each route needs its own calibration. |

## 3. Sync design

Use one monotonic host clock. Convert video capture PTS from its session clock. Timestamp PCM read from BlackHole and use a simultaneous console flash/click to recover the offset introduced by the helper. For each sound, predict when its matching picture reaches the calibrated screen row. Schedule audio for **target photon time minus effective output latency**. Derive that latency from output sample/host timestamps and acoustic calibration, counting device buffering only once. Track clock drift with a bounded PCM ring and gentle resampling. Re-anchor after route, display or playback-mode changes.

Monitor the game through exactly one audible path. When the player handles monitoring, silence only OBS’s duplicate local game monitor while retaining its stream mix. AirPods AAC delay is **150–250 ms estimate** ([brief](plan/BRIEF.md)). If the earliest acoustic click already trails the picture, audio scheduling cannot advance it. Use wired headphones or speakers for tight control. An optional AirPods sync mode must delay video by the measured excess and show that controller-latency cost.

## 4. Architecture choice and why

Reuse Codex’s duplicate sampler, low-resolution midpoint path and SDR color-tag handling. Preserve real frames at the delivered resolution. Both existing capture controllers write `activeFormat` and frame durations. Codex also used a **65 ms playback buffer, measured ([live verification](base/codex-0.8/Smooth60-4K-Live-Verification.md))**. A small player makes each queue and deadline observable.

Open video at the existing format, guard against implicit preset renegotiation, and verify actual delivery with OBS active. Read the existing BlackHole feed independently. Use `CADisplayLink`, late `nextDrawable()` and plain `present()` for per-frame feedback. AVSampleBufferDisplayLayer remains the comparison baseline. Port the simulated pacer with shared baseline slots, bounded storage and one VT request in flight. Generate only from consecutive distinct frames in locked cadence. On a cut, discontinuity or missed deadline, hold the previous real image and discard stale work.

## 5. Measurement plan with pass bars

All numeric test settings and acceptance bars below are **estimates** proposed for sign-off.

- **Instrument each frame.** Log source PTS in host time, callback entry, distinct-frame ID, VT completion, reserved slot, pick, drawable wait and `presentedTime`. Report median/p95/p99 and misses by frame type. First repeat the display probe for 5 minutes on AC, then under the actual multistream workload. Proposed streaming bars are pick→presentation p99 ≤30 ms, ≥99.5% of moving-content intervals within 16.68 ±2 ms and ≤1 glitch per rolling 15 s. The historical 20 ms p99 target remains unmet.
- **Film and listen.** At 240 fps, film the controller press and the same flash at matching heights on LG passthrough and Mac. Record the click at the ear position on a synchronized audio track. Repeat ≥30 times per mode, output route and comparator. Camera resolution is ≈4.2 ms/frame. Report Mac-minus-LG, button-to-photon and click-minus-flash distributions. Isolating absolute card delay requires a timed HDMI source and calibrated reference display. Proposed passes are generation adding ≤35 ms median to real frames and absolute A/V error ≤15 ms p95. Claim an advantage over FrameAmp or Smooth60 only when paired differences exceed measurement uncertainty.
- **Protect the stream.** Compare matched OBS-only and player-on runs for 30 minutes with identical scenes, destinations and encoders. Require unchanged negotiated format, no audio gaps, and no repeatable increase in rendering lag, encoding lag or output drops. Check game/mic sync in the recording as well as player sync at the ear.

## 6. Tasks

Each row is one worker call, in order. Proposed player files are under `Player/`. Sol, Opus and Sonnet denote GPT 6.2 Sol, Claude Opus 5.5 and Claude Sonnet 5.5. GPT 6.2 Astra owns timing acceptance. Claude Fable 5.2 judges physical sync and stream coexistence.

| ID | Worker | Files | Input → output | Check and independent reviewer |
|---|---|---|---|---|
| A | Sol | `research/probes/list_capture.swift` | Running OBS and helper → passive sharing trace | Fable checks formats, both clients’ counters and audio through open/close. |
| B | Sonnet | `present_probe.swift`, `Player/Presenter.swift` | Probe path → instrumented real-frame player | Astra checks optical baseline, queue recovery and display-mode restoration. |
| C | Opus | `pacer_sim.py`, `Player/Pacer.swift` | Unconfirmed pacer design → slot scheduler | Astra compares slot sequences through late arrivals, resets and mode switches. |
| D | Sol | Codex `Sources/main.swift`, `Player/Interpolation.swift` | Captured pairs → deadline-bound midpoints | Astra checks distinct images, cadence loss, misses and real-frame timing. |
| E | Opus | `Player/Monitor.swift` | BlackHole PCM and photon targets → calibrated playback | Fable checks acoustic residuals, drift and reconnects. |
| F | Sonnet | `plan/acceptance.md` | Paired traces, footage and OBS statistics → mode-by-mode results | Fable judges stream/sync gates. Astra verifies latency distributions and comparator claims. |

## 7. Risks and cuts

On contention, cut MetalFX, HUD and player recording first. Bilinear conversion cost **0.63 ms median** versus **3.44 ms** for MetalFX alone, measured ([RESULTS.md](research/RESULTS.md)). Keep lower-resolution midpoints, then disable generation if deadlines still slip. If capture sharing disrupts OBS, stop the player and use LG passthrough. A separate capture path would need its own latency and coexistence measurements.

## 8. Open questions for the owner

- Is the built-in panel still the play screen, and can the LG show passthrough beside it for filming?
- Which wired listening route would you use during streams?
- What measured button-to-photon increase over LG passthrough would make you choose real-frame mode?