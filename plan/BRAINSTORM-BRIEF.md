# Brainstorm brief: cut latency further, and pick 2–3 modes

Read plan/PLAN.md (sections 2–4, 11, 12) and plan/survey.md first. Read-only: no builds, runs or edits except your own output file.

## Owner's new input (2026-11-28, his words summarised)
- OBS only encodes and uploads while streaming (VideoToolbox H.264 on the media engine, OBS canvas compositing ≈3.2 ms per frame measured earlier today from OBS stats), so he expects little GPU contention.
- He wants a **stable 60** (never the 20 fps reset FrameBoost's docs warn about).
- Preferred look: **4K from the PS5 Pro (30 fps game), generated in-between frames made at 1080p, everything shown at 4K**. Also wants 2–3 options to try (e.g. a 1080p-based one), then pick after testing. Lowest possible latency.
- His idea: **predict the next frame instead of waiting for it**, like speculative decoding in LLMs (a small draft model guesses tokens, the big model confirms). I.e. extrapolate rather than interpolate.

## Facts to use (check them, do not assume)
- Interpolation must wait for the next real frame: +16.7 ms (N=1, when the midpoint is ready in time) or +33.4 ms (N=2), PLAN §2.
- SDK on this Mac (VideoToolbox headers, macOS 27 SDK): `VTFrameProcessor_OpticalFlow.h` (VTOpticalFlowConfiguration, macOS 15.4+, quality prioritisation normal/quality), `VTMotionEstimationSession.h` (macOS 26+), `VTFrameProcessor_LowLatencyFrameInterpolation.h`, `VTFrameProcessor_LowLatencySuperResolutionScaler.h`, `VTFrameProcessor_FrameRateConversion.h`, MotionBlur, TemporalNoiseFilter. No header mentions extrapolation. MetalFX spatial scaler 1080p→3456×1944 measured 3.4–4.7 ms GPU (research/RESULTS.md).
- VR runtimes already extrapolate to hide missing frames (Meta's Asynchronous SpaceWarp: motion vectors from the previous frames, warp the last frame forward). Each wrong guess is visible for one refresh and corrected by the next real frame.
- The Elgato delivers one USB format to all clients. OBS currently takes 2560×1440 420v 60.00 fps. 4K60 uncompressed NV12 is about 746 MB/s, above a 5 Gbps USB link's practical rate (estimate), so 4K over USB may be 4K30, compressed or impossible: check `research/RESULTS.md` and the Codex verification (base/codex-0.8/Smooth60-4K-Live-Verification.md: "2160p60 SDR on the recording feed", NV12). Changing the card to 4K means OBS's source must also accept 4K (owner's OBS settings would change).
- The play screen is the LG UltraGear+, driven by the Mac. Its native resolution and refresh range (and whether it supports Adaptive-Sync/VRR on macOS) are unknown until it is attached.
- Display path measured on the built-in panel only: ≈24 ms pick→presentedTime with CADisplayLink + late nextDrawable; one 16.7 ms refresh looked uncuttable there.

## Questions
1. **Extrapolation ("predict the next frame").** Is it feasible here: e.g. optical flow (VTOpticalFlow or VTMotionEstimationSession) between the last two distinct real frames, then a Metal warp of the newest real frame forward by half the motion, shown one refresh later; real frame shown as soon as it arrives. Expected added latency vs real-only, compute cost (estimate; what probe would measure it), artifact risk (disocclusion, direction changes, HUD/text, camera cuts), and how to hide errors (blend with real, confidence masks, fall back on large motion). Compare honestly with interpolation quality.
2. **Other latency tricks** worth testing on this Mac, each with expected gain, how to test in one small probe, and risk: e.g. direct-to-display / no-compositor full-screen presentation (does an opaque full-screen CAMetalLayer at native size skip a compositor refresh on macOS 27?), Adaptive-Sync/VRR on the LG with present-at-time, presenting real frames immediately on arrival instead of on a fixed grid, smaller drawable queues, running the app at higher priority (Game Mode), anything else concrete.
3. **4K plan.** Is "4K card feed → 1080p midpoints → 4K output" viable given USB bandwidth, OBS sharing and alternating sharp/soft frames? Compare with: card stays 1440p (OBS unchanged) and everything is upscaled to the LG's native size. Which gives the better picture per millisecond?
4. **Recommend 2–3 modes** the owner can switch between, each with: input format, generation method, output size, expected Mac-side latency (estimate, with arithmetic), expected look, what it needs (OBS changes or not), and the probe that must pass first.

Format: findings first, then a table of modes, then a list of probes in order (each: what it measures, pass bar, owner model from GPT 6.2 Sol / Claude Opus 5.5 / Claude Sonnet 5.5, reviewer from GPT 6.2 Astra / Claude Fable 5.2, needs hardware or not). Label numbers measured (file) or estimate. Under 1,200 words.
