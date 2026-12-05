# Status — PAUSED 2026-11-28 ~12:00 (owner paused; local model needs the Mac)

Nothing of ours is running. Opus P1 agent stopped mid-run; predict_probe process killed.

## Goal (owner)
PS5 Pro GTA 6 (30 fps) → Elgato 4K S → our Mac app → LG 4K OLED at 240 Hz, 60 fps look, ~33 ms or less, 4K, sound in sync. No safe mode.

## Decided (PLAN.md §11–15)
- Mode C1: 4K60 capture + **frame prediction** (extrapolation, owner's idea) — no hold, warp full-res real frame. Real-only key.
- Present each real frame on arrival, 240 Hz, direct-to-display, 2 drawables, try sync off.
- Our app = only reader of the Elgato; feeds OBS via **Syphon** (owner approved). Metal Toolchain installed (approved). Syphon built: vendor/Frameworks/Syphon.framework.
- Player audio direct from card; OBS monitoring muted while playing.

## Done
| Item | File | State |
|---|---|---|
| Merged plan + 2 brainstorms + chain audits + survey + Windows research | plan/*.md | done |
| Display probe, LG support (`--screen`, `hz:`) | research/probes/present_probe.swift | accepted (Astra) + lead fix |
| Capture coexistence probe (T4/K1) | research/probes/capture_probe.swift | accepted (Fable) + lead report lines |
| Syphon app (K3) | research/probes/syphon_spike.swift | accepted (Fable); selftest 8/8 on M3 Pro; colour Δ≤1; ~1 ms convert+publish |
| P1 prediction engine (Opus) | research/probes/predict_probe.swift + out/predict/ | **partial, not reviewed** |

## P1 partial results (measured, offline, Elgato Studio 4K clip, 573 frame pairs)
Quality of full-step prediction vs real next frame (PSNR / SSIM), repeat-frame baseline 22.8 dB / 0.709:
- VTOpticalFlow @640×360: **27.1 dB / 0.827, better than repeat on 99.1% of pairs** (best)
- Own Metal block match @640×360: 26.0 / 0.795, better 98.3%
- VTMotionEstimation (4×4/16×16): 23.5–23.9, weak
Outputs: report_2560x1440.txt, report_3840x2160.txt, stills, clip_original/clip_predicted_2560x1440.mp4 (10 s, for owner to watch).
**Not done:** 4K timing run (motion+warp ms, bar p99 ≤ 12 ms at 4K under load) — stopped before it ran. No Fable review yet.

## Next when resumed
1. Resume P1: 4K timing run only (`predict_probe --size 3840x2160 ... --do timing`), then Fable review.
2. Owner watches clip_predicted vs clip_original.
3. Hardware session (LG on Mac input, PS5 on, OBS open not streaming, Elgato direct): K0 formats/link, K1 frame age, P3 display on LG at 240 Hz, K3 Syphon test scene in OBS.
4. Then build the player app (Opus/Sol), reviewers Astra/Fable.

## Models
GPT 6.2 Sol/Astra quota resets 2:25 PM (hit limit 10:34). Opus/Fable substituted for K3 fix round (owner approved). Full log: plan/LOG.md.

## Side changes today (outside project)
- OmniRoute/cliproxy agents booted out (owner OK; return at next login).
- Atticus + MacSystem1 launch agents disabled (owner OK). Undo: `launchctl enable gui/$(id -u)/com.atticus.app` (same for com.macsystem1.app).
- OBS: test scene removed earlier, camera re-added, game audio via BlackHole helper, colour-fix filter on, Game Boost +10 dB.
