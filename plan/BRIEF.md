# Brief: lowest-latency PS5 Pro → Mac player with frame generation, in sync

You are planning the next phase of an existing project. Read this brief fully, then the files it names. Read-only: do not build, run, install or edit anything.

## Goal (from the owner, 2026-11-28)
Play GTA 6 (PS5 Pro, 30 fps game inside a 60 Hz HDMI signal) on the Mac with generated in-between frames so motion looks like 60 fps, **with the lowest possible added latency**, and with **controller, sound and picture matching**: what the player sees and hears must line up with each other, and lag behind the controller as little as possible. Others online already show 30→60 fps on a Mac with a capture card (FrameAmp, Smooth60); the owner's bar is lower latency and tight sync than those.

Side constraint: the owner streams at the same time with OBS (YouTube 1440p60, Twitch and Kick 1080p60, Apple hardware encoders, OBS composites on the GPU). The plan must not make the stream worse.

## Hardware and current setup (measured or observed on this Mac)
- PS5 Pro → Elgato Game Capture 4K S (HDMI in) → USB 3 → MacBook Pro M3 Pro, macOS 27. The Elgato's HDMI out passes through to an LG UltraGear+ monitor (zero added delay on that path). The LG monitor also now appears as an audio output on the Mac, so it may be attached to the Mac as well.
- On macOS the Elgato delivers SDR only (HDR capture is Windows-only); with PS5 HDR on, the card tone-maps for USB and passes HDR10 to the monitor. USB feed: 8-bit NV12/420v, limited range, up to 2160p60.
- Elgato audio: OBS reading the Elgato's CoreAudio device directly drops 0.3–1.9 s chunks. Current working route: a small helper (`base/ps5audio-blackhole-stable.swift`) reads the Elgato with AVCaptureSession and plays into BlackHole 2ch; OBS reads BlackHole. OBS monitors to the owner's AirPods Pro (Bluetooth).
- Mic: DJI Mic Mini, sometimes via USB receiver (48 kHz), sometimes Bluetooth (16 kHz).
- Elgato's own spec quotes ~30 ms for its preview path; USB capture latency of the card has never been measured.

## What already exists
1. `research/` — our earlier research (public repo Ps23102004/ps5-framegen). Read `research/README.md`, `research/RESULTS.md` (all measurements), `research/PLAN.md` (version 5: pacer rule, interfaces; never confirmed), `research/probes/present_probe.swift` (the display-path probe), `research/probes/pacer_sim.py`.
   Key numbers (M3 Pro, under load from other jobs, so pessimistic):
   - VTLowLatencyFrameInterpolation: max 1920×1080, 420v, one call in flight; 1080p p50 12.8–18.1 ms, p99 14.3–22.3 ms; 720p ≈5 ms; 1600×900 ≈10–12 ms.
   - Frame generation must wait for the next real frame: holding real frames costs ≈33.4 ms (one 29.97 fps frame) by construction.
   - Display: CAMetalDisplayLink full screen = 41.6 ms (120 Hz) / 49.9 ms (59.94 Hz) callback→presentedTime; preferredFrameLatency had no effect. CADisplayLink clock + nextDrawable + plain present with render start 8 ms after the tick, 59.94 Hz mode = 24.2–24.7 ms p50 (p99 25.2 ms without GPU spikes, 40–42 ms with them). A queued frame flips it to +16.7 ms and stays until one drawable is dropped (`--drain-ms`). 120 Hz mode needs a 25 ms hold every 8.34 s.
   - Estimated total with frame generation: ≈33 + ≈24 + compute ≈ 58 ms + card latency.
2. `base/smooth60-upstream/` — Smooth60 0.5 by Tanmay Ghorai (MIT, 4454 lines, one file). Reviewed by us: no network, safe. Uses AVSampleBufferDisplayLayer + AVSampleBufferRenderSynchronizer, adaptive A/V delay starting at 40 ms (20–140 ms), duplicate detection on a 160×90 luma grid, 1080p interpolation, MetalFX upscale, audio through the same synchronizer. Known bugs: changes the card's active format and never restores it (conflicts with OBS at 1440p); recordings lost on quit; unbounded queues if behind; Stop-while-connecting race.
3. `base/codex-0.8/` — the owner's Codex session extended Smooth60 to "Smooth60 Capture 0.8" (4972 lines): 1440p/4K capture options, 4K mode with midpoints generated at 720p and scaled to 4K, 65 ms playback buffer, direct PCM audio engine. Read `Smooth60-4K-Live-Verification.md`: live preview averaged 59.66 fps (720p interpolation path); live recordings averaged 46–54 fps; controller-to-screen latency never measured.
4. Measured with OBS: one-way game-to-AirPods monitoring goes over Bluetooth (latency of Bluetooth AAC typically 150–250 ms: not measured here).

## What the plan must answer
1. **Latency budget, honest.** Where every millisecond goes from PS5 frame out to photons on the Mac screen and sound in the player's ears, for (a) no frame generation and (b) frame generation. Which parts can be cut and by how much. Say plainly what is physically impossible (for example, frame generation cannot avoid waiting for the next real frame).
2. **Sync.** How sound is delayed to land exactly with the picture (same clock, compensating the output device's own latency), and what to do about Bluetooth AirPods (their delay may exceed the whole video path). How the owner keeps controller feel tight.
3. **Architecture.** Build on Codex 0.8, on Smooth60 upstream, or a new minimal app reusing pieces? Which present path (our CADisplayLink + nextDrawable probe path, or AVSampleBufferDisplayLayer)? Must leave the Elgato's capture format alone so OBS keeps working, and must not disturb the BlackHole audio route.
4. **Measurement.** How each number is measured on this Mac without guessing: in-app timestamps (capture host time → presentedTime), audio output timestamps, and one glass-to-glass test the owner can do (240 fps phone video of a light/sound event, or an equivalent). Pass/fail bars.
5. **Work split for the team:** workers GPT 6.2 Sol, Claude Opus 5.5, Claude Sonnet 5.5; planners/reviewers/judges GPT 6.2 Astra and Claude Fable 5.2. One bounded task per worker call, each with its own check, in order, with what each reviewer checks.
6. **Risks and what to cut** if the M3 Pro cannot do it while OBS is streaming.

## Output format
Markdown, under 1,500 words. Sections: 1 Verdict in 5 lines; 2 Latency budget table (no-framegen vs framegen, each stage, measured or estimate with source); 3 Sync design; 4 Architecture choice and why; 5 Measurement plan with pass bars; 6 Tasks (id, owner model, files, input, output, check, reviewer); 7 Risks/cuts; 8 Open questions for the owner (at most 5). Label every number "measured (file)" or "estimate".
