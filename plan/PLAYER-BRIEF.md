# Brief: spec for the player app (mode C1), built tonight, tested offline, hardware tomorrow

Read first: plan/STATUS.md, plan/PLAN.md sections 11-15, and skim the probes we will reuse:
research/probes/syphon_spike.swift (owns the Elgato, picks format, NV12->BGRA Metal convert, Syphon publish),
research/probes/predict_probe.swift (motion: VTOpticalFlow / VTMotionEstimation / own Metal block match at low res; full-res warp; detect cadence),
research/probes/present_probe.swift (CADisplayLink + late nextDrawable + plain present, display mode selection `--screen`, `hz:`),
research/probes/capture_probe.swift (format/KVO guards, frame age, permission preflight).
Timing facts so far (measured, research/probes/out/predict/timing/*.log, M3 Pro, 4K output, beside a 4 ms-on/2 ms-off GPU load):
own block match @640x360 + 4K warp = 5.95 p50 / 10.80 p99 ms (meets 12 ms); VTOpticalFlow @1280x720 = 20.6 p50 / 33 p99 (misses);
VTOpticalFlow @640x360 is being re-measured tonight (the earlier run was contaminated by another process). Quality (luma, 573 pairs, Elgato clip):
VTOpticalFlow 27.1 dB / better than repeat on 99.1%; block 26.0 dB / 98.3%; repeat-frame 22.8 dB.
Read-only: write only your own output file. Grep SDK headers under
/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk for API facts; say when a fact is from memory.

## What the owner wants (2026-11-29)
Build the whole player tonight; he tests with the PS5 tomorrow. PS5 Pro (GTA 6, 30 fps game in a 60 Hz HDMI signal) -> Elgato 4K S (USB) -> our app
-> LG UltraGear 4K OLED driven by the Mac at 240 Hz. Lowest latency (about 33 ms or less end to end on the Mac side), 4K, frame generation by
prediction (extrapolation: show each real frame the moment it arrives; fill the gap with the newest real frame warped forward by alpha x the motion
measured from the previous distinct frame). Sound (Elgato audio) in sync with the picture. No safe mode, but a real-only key.
He wants it tested properly tonight on colourful game footage (not grey), at 4K60 (2:2 cadence, 30 fps game) and 4K30 (every frame distinct),
and the capture format chosen tomorrow from what the card really offers (2160p60 may be compressed over the 5 Gbit/s link; 2160p30 NV12 fits
uncompressed; 1440p60 is the fallback). The app owns the card and feeds OBS through Syphon ("PS5 Capture").
Team: Sonnet 5.5 writes most code; Opus 5.5 and GPT 6.2 Sol take the hard parts; GPT 6.2 Astra and Claude Fable 5.2 plan and review.

## Lead's proposed shape (change it if you see a better one, say why)
- One Swift executable built by `Player/build.sh` (xcrun swiftc, -O, macOS 27 target, Syphon from vendor/Frameworks) into `Player/build/PS5Player.app`
  (Info.plist: NSCameraUsageDescription, NSMicrophoneUsageDescription, LSApplicationCategoryType public.app-category.games; ad-hoc signed).
  Same binary has a headless test mode (`--test <name>`) so tests run without a window. Metal shaders compiled at run time from source strings.
- Source protocol with two implementations: LiveSource (AVCaptureSession on the Elgato, format chosen by flag or best available, lock held across
  startRunning, format checked after start; audio from the card in the same session) and FileSource (decodes a clip ahead into an IOSurface pool,
  then emits frames on real-time 1/60 s slots, or at the file's own rate, stamped with host arrival time, so the whole pipeline runs as if live).
- Cadence: low-res luma difference on the GPU decides "new distinct frame" vs "duplicate"; tracks the game frame period (33.37 ms) and phase.
- On each new distinct frame B: present B at once (real), then motion(A->B) at low res and warp of full-res B by alpha (0.5 by default) into an
  output texture, scheduled for B's arrival + half the measured game frame period (and optional 4x mode: alpha 0.25/0.5/0.75 at quarter periods).
  Fallbacks: cut, broken cadence, huge motion, missed deadline, verify-step failure -> repeat real frame. Confidence mask and static/HUD mask.
- Presenter: full-screen CAMetalLayer at the screen's native size, 2 drawables, `displaySyncEnabled` switchable, display mode set to the wanted Hz,
  frame rendered when due (real: immediately on arrival; predicted: at its due time), converted NV12->RGB with correct BT.709 limited-range
  matrix and chroma siting, scaled to the drawable; presentedTime logged.
- Audio: card audio -> chosen output device (LG speakers or AirPods) with a small buffer and a delay so sound lands with the picture
  (delay = measured video present latency - audio output latency, clamped >= 0, plus a manual offset key). Optional feed into BlackHole 2ch for OBS.
- Syphon out: real frames (option: also predicted) as "PS5 Capture".
- Overlay HUD (toggle): fps real/predicted, misses, motion ms, arrival->present ms, audio offset. Keys: G gen on/off, R real-only, 2/4 gen factor,
  [ ] alpha, H HUD, S sync on/off, A/Z audio offset, Esc quit. Per-frame CSV log.

## Answer in plan/player-spec.md (under 2,200 words)
1. Architecture: threads/queues and who owns what; frame lifetime and pools (no per-frame allocation); the exact present rule at 240 Hz
   (real on arrival vs on tick, predicted due time, what happens when a real frame arrives while a predicted one is pending); behaviour for
   2160p60 (2:2), 2160p30 (1:1, 30 fps arrivals) and 1440p60 inputs.
2. File list with one owner each (Sonnet / Opus / Sol) and the Swift interface of every file (types and function signatures), so workers can
   build in parallel without touching each other's files. Put shared types in one file written first.
3. Motion method choice rule (VTOpticalFlow vs own block match, by measured time), the warp (forward splat vs backward sampling; holes),
   the masks, and the verify step, with numbers to start from.
4. Audio sync design with formulas, device latency sources (kAudioDevicePropertyLatency, safety offset, stream latency, buffer size), drift.
5. Test plan for tonight with pass bars: unit selftests, offline quality on colourful clips (RGB metrics, not luma only; stills and side-by-side
   video for the owner), real-time replay at 4K60 and 4K30 through the real pipeline (with and without a stand-in GPU load and Syphon on),
   presenter run on the built-in display (it is the only display tonight), soak (10 min, memory flat), and what each test cannot cover.
6. Tomorrow's hardware runbook outline (K0, K1, P3 on the LG at 240 Hz, K3 Syphon in OBS, A/V sync with a clap, iPhone 240 fps presses).
7. Work order: which tasks run in parallel, which reviewer checks what.
Label numbers measured (file) or estimate.
