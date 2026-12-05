# Status — 2026-11-29 (night build + morning fix rounds, final)

The player app is built and tested offline. Hardware test is today: follow plan/TOMORROW.md.
Old paused status: plan/STATUS.paused-20261128.md. Full model log: plan/LOG.md (rows 15-84).

## What exists
- **Player/** — the app (Swift, 12 files). Build: `Player/build.sh` -> `Player/build/PS5Player.app`. How to run: Player/README.md.
  - Reads the Elgato itself (picks the format, forces 420v, checks the first real buffer, HDCP hint after 5 s with no picture), shows every real frame the moment it arrives, fills the gap with a predicted frame (the newest real frame warped forward by half the measured motion), on the LG at 240 Hz in 4K. Plays the Elgato's sound itself, delayed to land with the picture. Feeds OBS through Syphon ("PS5 Capture"): every captured frame by default.
  - Keys: G gen on/off, R real-only, 1/2/4 factor, [ ] strength, H HUD, S sync, A/Z audio trim (Shift x10), Esc quit.
  - HUD shows rolling real arrival->presented p50/p99 (measured presentedTime only), frames with no presentedTime, misses, holds, retired/GPU failures. Esc prints the same numbers in Terminal.
- **testclips/** — colourful GTA 6 scenes (Day 8 stream, 4K60 + 4K30), native Elgato 4K, and a true-60 fps GTA V PC clip from YouTube for real in-between ground truth (testclips/README.md).
- **plan/** — player-spec.md, LATENCY.md, TOMORROW.md (hardware runbook), reviews, LOG.md.

## Tested (all measured, headless = simulated 240 Hz screen)
- Final build 11:58 (all fix rounds 4-7 + Ctrl-C fix): `--test unit` 9/9 PASS (colour conversion within 1 code, presenter ordering and leases, cadence detector 14 cases, prediction engine incl. thin HUD exactness, audio sync math).
- Final matrix on the round-7 code (Player/out/matrix/20261129-114521/, log Player/out/matrix-final-r7.log), 2x generation, 4K60 and 4K30, with and without a stand-in OBS GPU load: **ALL PASS**.
  - Predicted frame shown for 82.5-83.5% of game frames; 99.7-100% of them on time.
  - Real frame arrival -> committed to screen: p50 2.3-3.1 ms, p99 3.1-6.0 ms. Prediction does not slow real frames (p99 change vs real-only: -10.1 to +0.8 ms).
  - Real frame shown after its own predicted midpoint (judder): 0 in every cell. Audio: 1 dropout in two cells, each at the end of the 15 s clip (printed after the file finished), none mid-run.
  - 4x mode: FAIL (46% coverage, 54% on time): experimental.
- Quality (true-60 clip, predicted frame vs the real in-between frame, moving pairs): +3.28 dB, 96.1% wins (re-run 11:02 with today's engine, identical to last night). GTA 6 colourful clips: colourC +3.49 dB 91.3% wins; colourA +2.85 dB 89.0% (4K60) / 87.8% (4K30); Elgato native +3.46 dB 97.4%.
- Colour vs ffmpeg on colourful clips: mean error 0.003-0.004 codes (out of 255).
- Syphon: 1200 of 1200 (4K60) and 600 of 600 (4K30) captures published in replays.
- Ctrl-C (Terminal-like): normal run exits cleanly in < 10 ms; `--test` runs stop; a stuck shutdown force-quits after 5 s (that last path not exercised).
- Soak 10 min on the round-7 code (colourC 4K60 looped 30 times, 2x, Syphon, audio to BlackHole): PASS. 36,000 frames, 12,261 predicted shown, memory +13.1 MiB (bar 32), 0 stale, 0 video drops, 0 judder, no audio dropout at the 29 loop seams (1 after the file stopped).
- Visual: "liquid ripple" on flat clothing fixed; SenseNova-9B blind check picked the fixed version. Previews: Player/out/preview/*.mp4.

## Reviews
- GPT 6.2 Astra final review (plan/review-astra-final.md): 1 P1 + 7 P2, fixed in rounds 5-6. Re-review of round 5 (plan/review-astra-round5.md): 1 P1, fixed in round 6. Round 6 review (plan/review-astra-round6.md): 2 P1 + 3 P2, fixed in round 7. Round 7 review by Claude Fable 5.2 for Astra (Codex limit until 4 PM; plan/review-fable-round7.md): **no P1 left**; its 2 P2 (Ctrl-C) fixed by the lead; Fable re-checked the lead's fix: OK, no P1/P2.
- GPT 6.2 Sol checked others' edits to its files (plan/review-sol-own-files.md): 1 P1 (watchdog) + 5 P2, fixed by Sol in round 5.

## Not tested (needs hardware, today)
Elgato live capture (incl. the new first-buffer check and the new start/stop path, never run against a card: K0 is its first test), real card latency per format, LG at 240 Hz with real presentedTime and direct-to-display, A/V sync by ear, OBS reading Syphon, glass-to-glass with the iPhone. A presented handler that really arrives late (only simulated).

## Known limits
- Prediction guesses wrong for one frame when motion stops or reverses suddenly; the engine holds the real frame when unsure (5-7% of slots).
- Tearing/shards at occlusion edges (poles, sleeves) on fast motion; a fix attempt cost picture quality and was not adopted.
- Some soft blotches / mild wobble can remain on large flat moving surfaces.
- If the card passes HDR through (PQ/HLG tag), the app stops with a message: turn PS5 HDR off.
- AirPods lag cannot be fixed by delaying audio (status line shows how late); LG speakers for tight sync.
- 4x mode (120 fps look) misses its first slot too often: experimental.
- VTOpticalFlow engine (`--motion vtof`) looks smoother but is too slow under load (14-19 ms).

## Model attribution (corrected)
Three agents launched as Opus 5.5 actually ran on Sonnet 5.5 (subagent transcripts): the P1 prediction probe, the whole prediction engine (Motion.swift) and AudioOut rounds 3-4. Opus 5.5 really wrote Pipeline.swift (all rounds), the round-6 Presenter changes and the K3 Syphon fix. GPT 6.2 Sol wrote Video/Presenter/AudioOut and the round-5 fixes; GPT 6.2 Astra and Claude Fable 5.2 reviewed. LOG.md row 66.
