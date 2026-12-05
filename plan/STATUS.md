# Status — 2026-11-29 evening (live sessions with the owner)

Morning status (offline build): plan/STATUS.20261129-morning.md. Full log: plan/LOG.md rows 85-96.

## 2026-12-01 night (LOG 116)
- Owner: flicker mostly gone; fps capped ~35 and Mac hot while streaming with OBS.
- Cause: OBS stream (1440p60, two H.264 encoders, OpenGL renderer) + player = GPU 82-91% busy (OBS ~65%). Player motion 8.4 -> 13 ms, in-betweens miss the 15 ms deadline and are dropped (~41-44 fps shown). No thermal throttling recorded. OBS also forces the Elgato to 1440p.
- Fix (flags only): while OBS streams use the streaming command below (19 ms deadline, Syphon off, 1440p). Estimate ~53 fps; not yet measured live (owner ended the session right after the restart).
- Heat, owner to decide: OBS preview off while live; OBS Settings > Advanced > Renderer: Metal; stream 1080p; or OBS takes the player's Syphon feed (LG back to 4K, one Elgato reader; needs `--syphon on`).

## 2026-12-01 afternoon (LOG 113-115)
- Owner: smoother and much better; small light flicker on camera moves; colour still a little off; wants more fps.
- Flicker cause found (screen recording + raw feed): fast pans moved past the +-96 px search, in-betweens shattered (wires, balconies, lights). Fix: coarse-to-fine search (PS5_PYR=0 = old). +0.6...1.2 dB on every clip, artifacts -10...-35%. Review clean. Remaining: ghost outlines at disocclusions.
- Colour: key B cycles HDR brightness mapping presets (raw/w100/w150/w203) to match the PS5 direct picture; owner to pick.
- FPS: live 43-52 while another session's benchmark holds ~80% of the GPU; re-measure when it is idle.

## 2026-12-01 live session (LOG 112)
- Sound: AirPods silent for all Mac audio (macOS routing stuck in a "call" state); owner switched to Ray-Ban Meta glasses. PS5Audio now runs `--audio-out "RB Meta"` (~0.35 s audio delay vs ~0.18 s on AirPods). Fix AirPods later: unpair and re-pair.
- BlackHole bridge (cliprift ps5audio) carries the Elgato sound at matching level; feeds OBS only.
- New build live for the first time (HDR): 43-48 fps while another session's 27B benchmark held 58-76% of the GPU. Re-measure after it ends.

## 2026-11-30 evening update (LOG 109-111)
- Owner: crops looked better; colours and sharpness "a little off"; asked about AMD FSR.
- Colour: generated frames do not shift colour (< 1 code vs real). The crop pictures are the SDR tone map (same as the OBS feed), not the HDR the LG shows. Real limit is the card: 8-bit PQ only on macOS, ~2 chroma steps in typical scenes. Options: PS5 HDR off (SDR, finer colour steps, no HDR), a 10-bit-capable card (purchase), or a deband pass (hides steps only).
- Sharpness: in-betweens used bilinear samples and were softer than real frames. Catmull-Rom luma sampling at warped positions now on by default (+5-7% real detail kept, -0.04 dB, no measurable time). RCAS (FSR 1 sharpener) tested and rejected: crunchier than real frames, more artefacts.
- FSR frame generation cannot run here: needs the game's motion vectors and depth, or a Radeon on Windows (AFMF). Upscaling not needed (card gives 4K30).
- Installed in helper/PS5Player-live.app. Fallbacks: helper/PS5Player-pick.app (pick_vec, bilinear), PS5Player-whip.app, PS5Player-prev.app.
- Not verified: live look on the LG; on-time bar on a fully idle GPU.

## 2026-11-30 update (LOG 105-108)
- Owner report from 11-29 play: white see-through patches at hair/edges on fast camera moves, in-between wobble (belly most), dips to ~45 fps (live log: SHOWN 47 fps, 72% evenly paced, 15% motion holds, old build).
- Fix: per-pixel vector pick for the in-between (pick_vec). Better on 60 fps truth (+0.57 dB, SSIM +0.010, 10% fewer artifact pixels) and on all 4 owner GTA 6 clips. PS5_PICK=0 restores the old field.
- Installed in helper/PS5Player-live.app (includes the never-live-tested whip gate + 15 ms budget). Fallback: helper/PS5Player-whip.app (same without pick), helper/PS5Player-prev.app (older).
- Not verified: live look by the owner; timing on an idle GPU (this hour's replays were disturbed by another session's video job).
- PS5 Pro facts (secondary sources): GTA 6 targets 30 fps on all consoles, no 60 fps mode; ~1440p internal, PSSR to 4K. Our job stays 30 -> 60 in-betweens, no upscaling.

## How the owner runs it now
- Sound: `helper/PS5Audio.app --audio-only --audio-out AirPods` runs on its own (keeps playing when the video app restarts).
- Picture: `open -n helper/PS5Player-live.app --args --format 2160p60 --gen 2 --screen LG --hz 240 --hud on --hdr pq --hdr-display on --audio off --syphon on --interp on --out <dir>`
  (copy build/PS5Player.app to helper/PS5Player-live.app only while it is not running).
- Picture while OBS streams from the Elgato: same command with `--format 1440p60 --syphon off --deadline-ms 19` (OBS holds the card at 1440p; GPU is shared).
- Record gameplay: add `--record <file.mov> --hud off` (HEVC 50 Mbit/s HDR PQ + AAC sound; stops itself under 3 GB free disk).
- PS5 HDR stays on. The card sends raw PQ labelled SDR, so `--hdr pq` is required.

## Measured
- Live (play5, interp): card->Mac 14.7 ms p50; Mac->screen 35.9 ms interp / 8.5 ms predict; total ~51 ms interp, ~23 ms predict, plus the card's own delay (not measurable here).
- Interp vs predict on true 60 fps ground truth: 28.01 dB / SSIM 0.8685 vs 25.68 / 0.8295.
- Interp budget 15 ms (block): replay on owner footage, GPU idle: 100% of in-betweens on time with and without the stand-in OBS load, 95% evenly spaced, 0 order reversals.
- Whip gate: no in-between on camera whips (raw luma MAD > 10): removes 78 of the 109 worst shattered in-betweens in 5 segments of owner footage; fires on ~1% of frames.
- Recorder with sound: verified offline (HEVC PQ + AAC); live recording gameplay-20261129-2039.mov in progress.
- Unit 10/10 PASS on the current build.

## Not done / not verified
- Whip gate, 15 ms budget and the review fixes (LOG 96-99) not yet seen live: the running live copy predates them. Copy the build when the live app is closed.
- Timing replays while the owner's live app runs are invalid (GPU 50-97% busy): re-run when idle.
- Boxes on medium-fast motion remain (the gate only takes the worst whips). Next lever: a coarse global-motion search so the block search can follow fast pans.
- Colour: owner to match LG input 2 picture settings to input 1.
- OBS: "youtube (HDR fix)" scene with the Syphon source and stream settings for YouTube/Twitch/Kick need the owner's OK (back up first). Never go live.
- Apple optical flow (--motion vtof): measured too slow for live (needs ~26 ms budget, 22-35% fallbacks). Not adopted.
- Disk: internal SSD has ~12 GB free; heavy files belong on /Volumes/Project Dev (not mounted).

## Model attribution (this session)
Lead: Opus 5.5 (HDR pipeline, pacing, interp pipeline, budget, whip gate, recorder). GPT 6.2 Sol: interp Motion part. GPT 6.2 Astra: HDR reviews r1/r2, interp review, budget/whip/recorder review (row 96). SenseNova-9B: one visual verdict, discounted (compared non-matching frames).
