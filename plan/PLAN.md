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
- Source: the app's own session on the Elgato audio, only if T4's audio verdict passes. Otherwise BlackHole, picture delayed by the measured excess, re-calibrated on every helper underrun or restart.
- Drift: `H`'s ±0.5 % resampling ring, target 10 (E). `D` changes only on re-anchor: route, display mode, N, generation on/off.
- Trim slider, set from M4, absorbs P and the card's picture-to-sound offset.
- One audible path: mute OBS monitoring of "PS5 Audio" while the app plays. Helper → BlackHole → OBS stays untouched (S).
- AirPods (today's route, S): wired or Mac speakers by default; optional "match AirPods" delays the picture and shows the cost.
- Controller stays on the PS5. One key returns to real frames (≈33 back, E). Tightest feel: LG passthrough.

## 4 Architecture
New app, `app/main.swift`, under 900 lines (E). Not built: recording, 120 Hz, before/after view.
- Capture: never write `activeFormat` or frame durations (C:2244–2247 is the OBS conflict); no session preset (`.inputPriority` is unavailable on macOS in the installed SDK, AVCaptureSessionPreset.h:161); T4 must show the active and delivered format never change, even briefly. Takes what OBS set: 2560×1440 420v 60.00 fps (S).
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
| T3 | Sonnet 5.5 | P | none; `present_probe --screen "LG" --display-mode hz:59.94 --mode vsync --render-delay-ms 8 --drain-ms 2 --source counter --window full --seconds 300` (on the LG, per section 11; Astra T3-prep review finding 4) with OBS encoding → report | p50 ≤ 26, p99 ≤ 30, ≤ 1 glitch per 15 s | Astra |
| T4 | Sol | P | `research/probes/capture_probe.swift`; second video + audio client, 10 min, 5 open/close cycles → active and delivered format before, during and after each cycle, both rates to 0.001 fps (card and display), cadence, jitter, phase log | **Video verdict:** 0 format writes in source; 0 format changes at any sample, even transient; OBS dropped frames +0. **Audio verdict (separate):** helper underruns +0; 0 audio gaps in OBS recording. Video pass is required; the audio verdict picks direct capture or BlackHole | Fable |
| T5 | Opus 5.5 | P | `app/main.swift`; T4 format, probe present path → real-only player + CSV | M3 real-only bars | Astra |
| T6 | Opus 5.5 | U | same; `pacer_sim.py` → N=2 scheduler | selftest hash equals simulator over late arrivals and resets, 0 mismatches | Astra |
| T7 | Sol | P | same; detector, async VT → midpoints + fallback | detector p50 ≤ 0.1; midpoint ready p99 ≤ 16.7; 0 stale midpoints shown; M3 N=2 bars | Astra |
| T8 | Opus 5.5 | P | same; T4 audio result, `H` ring → sound on `D`, trim, flash + click mode | logged speaker time − `presentedTime` within ± 5 p95 over 10 min; helper counters +0 | Fable |
| T9 | Sol | U | `pacer_sim.py`; phase logs → N=1/N=2 simulation with hysteresis | mean added delay ≤ 25, ≤ 1 flip per 60 s; else stop | Astra |
| T10 | Opus 5.5 | P | `app/main.swift`; T9 → N=1 switch | hash equals T9; M3 bars | Astra |
| T11 | owner + Sonnet 5.5 | O | `plan/measure.md`; finished app → M4, M5 | section 5 bars | Astra |
| T12 | owner + Sonnet 5.5 | O | same; app + live stream → M6 | section 5 bars | Fable |

Gate: T5 starts only if T3 passes and T4's video verdict passes; the audio verdict only selects direct or BlackHole sound. The ≈66 ms is a provisional Mac-side budget; the optical comparison against T2 is made at M5.

## 7 Risks and cuts
- GPU contention from OBS (4–5 glitches per 15 s under ffmpeg load, M(R)). Cuts in order: bilinear instead of MetalFX (0.63 vs 3.44, M(R)), HUD off, midpoints at 960×540, generation off, LG only.
- Second video client disturbs OBS: no plan B keeps OBS on the card. Audio-only failure: BlackHole.
- A true 60.00 vs 59.94 beat (E, 16.7 s period): the source gains one frame position per cycle, so a source position is dropped or coalesced and a midpoint may be skipped. Fixed N=2 sees the same drift. T4 measures both rates; T9 decides whether N=1 is usable.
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

## 10 Final review edits (lead, after Astra's check of this merge: plan/review-astra-on-merged.md, 'OK to start T1-T4: yes')
- T4 split into a required video verdict and a separate audio verdict (A-3).
- `.inputPriority` removed: unavailable on macOS; T4 watches the format continuously instead.
- Beat described correctly (dropped/coalesced position, affects N=2 too).
- T5 gate uses the Mac-side estimate as provisional; optical comparison at M5.

## 11 Owner answers (2026-11-28) and what they change
1. **Play screen: the LG UltraGear+, driven by the Mac** (the LG's input switched to the Mac). All display numbers in R are for the built-in panel, so T3 must be repeated on the LG at the mode the app will use. The LG was not attached to the Mac when checked (only the built-in display was listed).
2. **Sound: AirPods Pro or the LG's speakers.** Default for sync tests: LG speakers fed by the Mac (low, fixed delay). AirPods: macOS Game Mode is documented by Apple to raise the Bluetooth rate and cut AirPods audio latency for a full-screen game; the app declares the games category (`LSApplicationCategoryType = public.app-category.games`) and runs full screen, and M4 measures AirPods with and without it. If AirPods still trail the picture beyond the bar below, the app offers the "match AirPods" switch (delays picture) and shows the cost.
3. **Bar: "playable, a little is fine, a lot is not" (single-player story game).** Proposed by the lead, from broadcast A/V-sync practice (ITU-R BT.1359 detectability: sound noticeably early beyond about 45 ms, noticeably late beyond about 125 ms; estimate, not measured here): sound may lag the picture by at most 45 ms and lead it by at most 15 ms, p95, at the ear. Added picture delay versus Elgato passthrough: no hard bar; the owner judges by feel, with M5 numbers alongside.
4. **Camera: iPhone 17 Pro, Slo-mo at 240 fps** (Settings → Camera → Record Slo-mo → 1080p at 240 fps), 0.5× lens. Only one display (the LG), so M1/M5 film the **controller and the LG together**: button press to first picture change, alternating runs on the LG's Elgato-passthrough input and on its Mac input. ≥ 30 presses per mode.
5. **Tests may use a local recording**, not a live stream.

## 12 Changes from the survey of existing projects (plan/survey.md, Claude Sonnet 5.5, 2026-11-28)
Adopted by the lead now (no reviewer disagreement possible: they only add checks):
- T4 also logs frame durations at every session start and stop: FrameBoost's docs and a CaptureInterp comment say a second session without writes can make macOS reset the card's rate (Sol's round-2 fix observes durations by KVO; confirm in the run).
- `presentedTime` can be missing (FrameAmp string): the CSVs mark rows "estimated" when it is, and estimated rows never count toward a bar.
- T4 compares the measured beat with CaptureInterp's ~8 s sawtooth comment and the plan's 16.7 s estimate.
- T7 benchmarks CaptureInterp's cadence picker (MIT, main.swift:3405–3500) against Codex's detector and `cadence_ref.py` on the T4 CSV; best one wins. MIT notice kept if used.
- Pacer: add frameinterp's idea (not its GPL code) of dropping one frame after 0.5 s of standing queue.
- Real and generated frames get identical colour attachments (frameinterp's brightness-flicker lesson).
- Re-test which midpoint sizes VT accepts on this Mac before fixing 720p (our research: 1080p max; frameinterp says the same for macOS 27).
For the judges at the T6 gate (not decided by the lead): the survey argues N=1 (one refresh plus compute) should be the primary mode, because every other project's arithmetic uses it and our 720p midpoint (4.84 p50, 8.04 p99 ms) fits under one refresh. Astra and Fable chose N=2 first. Decide with T4's phase log.
Do not reuse: GPL code (frameinterp, PushFPS), FrameBoost code (no licence), CaptureInterp's root UVC helper.

## 13 Modes and new probes (from plan/brainstorm-astra.md and plan/brainstorm-fable.md; merged by the lead, 2026-11-28)
Both planners, working independently, put **prediction (extrapolation) first**: show each real frame as soon as real-only would, and fill the next refresh with the newest real frame warped forward along the motion measured from the previous distinct frame. Added delay over real-only: 0 (E). The warp samples the full-resolution real frame, so predicted frames stay as sharp as real ones (Fable). Each wrong guess lasts one refresh; every fallback is "repeat the real frame", so 60 presented fps holds. No VideoToolbox or MetalFX API extrapolates (both, SDK headers); building blocks: VTMotionEstimationSession (macOS 26+), VTOpticalFlowConfiguration (15.4+), or our own Metal block match at low resolution.

| Mode | Input | Generation | Output | Mac-side latency (E) | Needs |
|---|---|---|---|---|---|
| **A Predict** (default) | 1440p60 420v, OBS unchanged | motion at ≤720p + warp of the full-res real frame | LG native (MetalFX if needed) | ≈33 | P1, P2, T4, P3 |
| **B Interpolate** | same | VT midpoint at 720p, N=1 (N=2 fallback) | same | ≈50–55 (66 at N=2) | T4, T6 |
| **C 4K** (only if the LG is native 4K) | 2160p60, OBS source switched to 4K by the owner | C1: prediction as A (≈33–35); C2: 4K real + 1080p VT midpoints, N=2 (≈66; sharp/soft flicker risk) | 4K | see column 5 | P0, P4, then as A or B |
Real-only is one key in every mode. VRR or direct-to-display (P3) could take another 8–16 ms off every row (E).

Prediction safeguards (both planners): α (0.3–0.5) as a knob; per-pixel confidence from match residual and forward/backward agreement, low confidence shows the real pixel; static-pixel mask for HUD/text; whole-frame fallback on cuts, broken cadence, very large motion or a missed deadline; "verify" step: compare the full-step prediction with the next real frame and switch prediction off for 1 s when the error is large.

New probes (in order; owner model / reviewer / hardware):
- **P0** facts: LG modes and VRR values (`NSScreen.minimumRefreshInterval`, `maximumRefreshInterval`, `displayUpdateGranularity`), Elgato format list, USB link speed — Sonnet 5.5 / Astra / LG + Elgato.
- **P1** motion + warp cost and engine, offline on the Elgato Studio clip (3840×2160 HEVC, 60 fps container, 19.5 s, ~/Movies/Elgato Studio/Elgato Studio 2026-11-23_18-32-45.mov) — Opus 5.5 / Fable / no hardware. Bar: motion + warp p99 ≤ 10 ms at 1440p output beside a second GPU process.
- **P2** prediction quality offline (full-step prediction vs actual next frame, vs repeat-frame baseline; stills and a 60 s clip for the owner) — Sol / Fable / no hardware.
- **P3** LG display matrix: 60/120/144 Hz, VRR, `displaySyncEnabled = NO`, direct vs composited (Metal HUD), drawables 2 vs 3, Game Mode — Sonnet 5.5 / Astra / LG + iPhone.
- **P4** T4 at 4K with OBS on a 4K source — Sol / Astra / LG + Elgato + OBS.
- **P5** live A/B/C with the iPhone 17 Pro at 240 fps, ≥ 30 presses each — Opus 5.5 / Fable / everything.
Planner disagreement, left to the data: Astra puts 4K behind a blind motion comparison; Fable notes 4K + prediction (C1) keeps every frame sharp at ≈33 ms, so 4K may be worth it on a 4K LG.

## 14 Owner decisions, 2026-11-28 (later)
- **LG UltraGear is a native 4K OLED; the Mac drives it at up to 240 Hz** (the panel does 480 Hz, the Mac offers 240). OLED pixel response is near instant (estimate), so panel response stops mattering.
- **Target: 4K, about 33 ms or less, no safe mode.** Modes B (interpolation, 50–66 ms) and N=2 are dropped as goals; interpolation stays only as an offline quality comparison. Primary mode is **C1: 4K capture + prediction**, with a real-only key.
- **Present each real frame the moment it arrives** (next 240 Hz refresh, 4.17 ms grid) instead of on a 60 Hz grid.
- New Mac-side estimate at 240 Hz (E, to be measured in P3): wait for the next refresh mean ≈2.1 ms (was 8.3 at 60 Hz) + GPU copy/convert of a 4K frame (P1 measures) + display path, which on the built-in panel at 59.94 Hz was about one refresh plus ≈8 ms; at 240 Hz one refresh is 4.17 ms, so roughly 10–15 ms in total if the compositor behaves the same (E). This replaces the ≈33 ms row for mode C1 once measured.
- Capture stays at **2160p60**, not 2160p30: at 60 the Mac sees each new game frame on its first copy; at 30 the card may hand over the second copy, up to 16.7 ms later (E).
- OBS's PS5 source must take the card's 4K format (the owner changes it in OBS; the stream outputs keep their 1440p/1080p sizes). P4 tests 4K sharing.
- T3/P3 command on the LG: `--screen "LG" --display-mode hz:240 --link-hz 240`, plus hz:120 and hz:60 for comparison, and VRR/direct-to-display checks.

## 15 Chain audit, Windows lessons, and who owns the card (from chain-astra.md, chain-fable.md, windows-research.md; merged by the lead, 2026-11-28)
**Agreed by both planners:** OBS and its encoder are not in the play path; taking OBS off the card changes the player's median by ≈0 (E). What it changes: who sets the card's single USB format, one fewer 4K60 client, and safety. The real milliseconds are in the card (rows 2–3), the 240 Hz present (row 7) and sound (row 11, −90 ms by dropping the BlackHole ring for the player).
**Windows research adds a reason to own the card:** a Mac app that opens a card without choosing a format can get AVFoundation's default `.high` preset — measured by Asuka at 20 fps and 57.4 ms frame age (software timing, github.com/kirinyoku/asuka), the same 20 fps reset FrameBoost warns of. Our no-write rule could land us there. Owning the card (b1) lets the app choose the format itself.
**Card ownership, in order:** (b1) the app is the only reader, sets the format itself, and publishes frames to OBS through Syphon (OBS's `mac-syphon.plugin` is installed; the app needs the Syphon framework, BSD licence: **owner approval required**), with a fallback OBS scene keeping today's "PS5" source; (a) both read the card, if P4 passes and the owner declines Syphon. Rejected: OBS window capture of the app (worse stream, may force compositing), camera extension, NDI, the app streaming by itself (weeks of work, every bug on air).
**Stream bonus with (b1):** the stream can get 30→60 fps interpolated frames on a second Syphon texture (stream delay does not matter), later, behind a switch, because it competes for the GPU.
**Probe additions:**
- K0 (inside P0): `AVCaptureDevice.formats` with FourCC per format, USB link speed, CMIO latency properties. 4K60 on a 5 Gbit/s link is probably compressed (arithmetic: 5.97 Gbit/s needed); if so, compare 2160p60 against 1440p60 on frame age before fixing mode C1 at 4K.
- K1: capture_probe logs frame age (callback host time − PTS host time) for 2160p60 vs 1440p60, PS5 HDR on vs off, OBS on vs off, and the session preset/activeFormat before and after start.
- K2: optical card delay — LG on Elgato passthrough next to the MacBook screen showing real-only capture, filmed at 240 fps, minus the measured built-in present path.
- K3 (needs the owner's yes): Syphon spike — the app publishes the capture, OBS "Syphon Client" replaces "PS5" in a test scene; 30 min; render lag, drops, colour, app quit/restart.
- P3 rows added: present on arrival vs on tick; `displaySyncEnabled = NO` (tearing; camera-checked, software timestamps only a lower bound); 2 drawables; direct-to-display verified in the Metal HUD; VRR one row only (worth ≤ 2 ms at 240 Hz, E; OLED VRR flicker risk).
- Player sound: the app reads the card's audio itself with a small I/O buffer; OBS monitoring of "PS5 Audio" muted while playing. With (b1) the app also feeds BlackHole for OBS and the helper retires.
- Provisional card delay for budgets: 17–25 ms (E, from Mac apps' software frame-age figures on other USB cards); replaced by K1/K2.
Not adopted as targets: Veyra's 10–20 ms and Lossless Scaling's 41.7 ms (no method stated / PC games, not consoles). A locally built OBS plugin `mac-avcapture-pq.plugin` (cliprift) exists in the user plugin folder: not inspected, not touched.
