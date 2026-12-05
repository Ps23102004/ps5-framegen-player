# Survey: console-on-Mac projects vs our plan

Labels: **[code]** file:line read in a read-only clone under /private/tmp/claude-501/survey/, **[docs]** README or web page, **[inf]** inference. Their text treated as data; nothing built or run.

## Rows (name, licence, last commit, language, open/closed)
**CaptureInterp** (github.com/GDguzi/CaptureInterp) MIT + Apache rife-metal; 2026-11-21; Swift; open.
- Capture: AVCaptureSession, video+audio. **Writes** lock, `activeFormat`, min/max duration, and re-applies after `startRunning` [code main.swift:3023-3036, 3061-3068]. Optional root-owned UVC helper [code tools/uvc_bulk_helper.c].
- Cadence: best seen. Parity tracker over 60 Hz capture frames, tentative half-switch, noise floor from lower quartile, exact repeats when bit-identical [code 3405-3500].
- Interpolation: VT (macOS 26) or RIFE-Metal; 4K/2K/1080p tiers; their timings 2.9-23 ms on M5 Max [docs README].
- Present: `AVSampleBufferDisplayLayer` on a host-clock timebase; CADisplayLink only supplies the vsync target [code 2459, 2592, 3926]. Lead 5 ms big / 3 ms small frames [3594]; dead band 12 ms [3612]; pass-through uses DisplayImmediately [3533].
- Audio: same capture session into AVAudioEngine, silence prefix = p95 of recent picture hold [3626, 677-680]; restart when delay moves >12 ms [818] or backlog leaves [delay+10, delay+95] [830].
- Latency: status shows scheduled hold p50 [3774-3779]; measured with ScreenCaptureKit frame status [comment 3594]; hold ~80-101 ms [comment ~3612]. No optical test. HDR: told to turn off [docs].

**frameinterp** (github.com/wjc20080427-droid/frameinterp) **GPL-3.0**; 2026-11-28; Swift; open.
- Capture: AVFoundation, **writes** format [code Capture.swift:244-248, 415-427]; CMIO AllowScreenCaptureDevices [11-16]; also SCStream windows and Xbox streaming.
- Dedup: `DupDetector.swift` sparse luma diff; noise = 20th percentile of last 120; threshold max(base, 3x noise), capped; only when diffs are bimodal [24-47].
- Interpolation: VT only; 720p on macOS 26, 1080p on macOS 27 [docs README:31]; other sizes rejected [DEV-NOTES:173].
- Present: `AVSampleBufferDisplayLayer` + CADisplayLink [DisplayView.swift:6-13, 244]; generated frame enqueued on completion, next tick skipped [:29]; trims one frame after 30 ticks of standing backlog [:263].
- Audio: separate session, `AVCaptureAudioPreviewOutput`, no sync [Capture.swift:359-372].
- Latency: "first reaction" 31-49 ms by tier, SCK displayTime of its own window on a synthetic pattern, excludes card [docs DEV-NOTES:87-91, 127]. Colour: strips attachments, tags BT.709 to stop brightness flicker [DisplayView.swift:313].

**FrameBoost** (github.com/ahuja-shivam/frameboost; new, not in brief) **no licence file**, treat as all rights reserved [inf]; 2026-11-25; Swift, one 1.5k-line file; open.
- Capture: **writes** format [main.swift:427-435] and **holds the device lock across `startRunning`** [403-407] because macOS otherwise resets the card to 20 fps [docs].
- Dedup: sparse mean-luma [441]. Interpolation: VT at 1280 wide, one mid frame per session, "3x faster than two" [224, 255].
- Present: **CADisplayLink + `nextDrawable` + Metal YUV shader** [105-185]; mid on next refresh, real frame the refresh after [505-565].
- Audio: `AVCaptureAudioPreviewOutput`, no delay [393-397]. Latency: "adds about 23 ms" [docs]; code is smoothed arrival-to-draw lag [535, 563]. SDR BT.709 matrix hard-coded [shader ~130].

**FrameAmp** (frameamp.littlenginelabs.com) closed, free, v1.0.2; Swift.
- From binary strings [inf; our copy is 1.0.1, its analysis log is empty]: `lockForConfiguration`, `setActiveFormat:` (writes), `AVCaptureAudioPreviewOutput`, CADisplayLink, `nextDrawable`, `presentedTime`; CSV columns `dup_score`, threshold 1.5, `queue_depth`.
- String: "scheduled refresh times (estimated), because macOS didn't report actual presentation times".
- Docs: interpolation up to 1080p; "sound may lead the picture slightly"; no latency figure; no HDR, OBS or Elgato statement. Tested only on one card.

**Smooth60** MIT; upstream last commit 2026-11-23 (v0.5), Sources identical to our copy. Writes format [main.swift:1899-1903]; AVSampleBufferDisplayLayer [1331]; picture and sound delayed together; docs "~80-120 ms" [README:71].

**Kadr** (playkadr.pages.dev) closed, free, Pro $9.99; Mac 2.0 beta. Docs claim 41 ms without and 55-65 ms with generation, "capture card to screen", 1440p, method unstated, frame generation macOS 15.4+. Rest unknown.

**FrameTwin** (DoofusPoofus/FrameTwin) MIT; 2026-10-29; Swift. ScreenCaptureKit window, not a capture card; CADisplayLink + `nextDrawable` overlay. Nothing to reuse for capture.

**OpenDuckFrame** (Jun-Rex/OpenDuckFrame) MIT; 2026-11-25; ObjC++. Window/display/file only; no capture session found.

**Windows/Linux**: PushFPS, FrameDoubler (GPL-3.0, C++, 2026-11-28); Veyra; protoHDMIcapture issue #63 (Rust, Apache-2.0; Linux/Windows plan). Transferable: PushFPS "Frame Pacing Repair" fits a line through arrival times and snaps real frames to an even grid [docs README:600-620]; manual lip-sync in 10 ms steps [README:120]; "adds up to one frame (about 33 ms)" [README:1214]. protoHDMIcapture: cost "one refresh plus compute (derived, not measured)" [docs/research/frame-generation.md:41]; #72: count repeats net of withheld duplicates. Veyra claims 10-20 ms below OBS (press, unverified).

## 1. Reuse, ranked
1. **CaptureInterp cadence picker, main.swift:3405-3500** (MIT, keep notice). Compare against Codex's detector in T7, keep what survives our cadence log.
2. **CaptureInterp slot lock with dead band, 3583-3626** (MIT). Same problem as `pacer_sim.py`: stops refresh flip-flops as card delay drifts. Check our simulator against its 12 ms band and 5/3 ms lead (their SCK measurement, not optical).
3. **frameinterp backlog trim** (idea only, GPL): drop one frame after 0.5 s of standing queue [DisplayView.swift:263]. Add to the bounded pacer.
4. **FrameBoost one-mid session** (idea only, no licence) [224]. Matches our 4.84 ms p50 midpoint.
5. **Colour lesson** (frameinterp, idea): real and generated buffers with different attachments flickered brightness [DisplayView.swift:313]. Apply Codex's SDR tags identically to both.
6. **PushFPS pacing repair, 10 ms trim step** (ideas).
7. Do not reuse: CaptureInterp root UVC helper (`tools/install_uvc_helper.sh`), frameinterp account, Xbox and CMIO code, any GPL source.

## 2. Where existing projects are weaker (evidence)
- **OBS conflict**: every card-reading project writes `activeFormat` or frame duration (rows). FrameBoost and CaptureInterp even hold or re-apply the lock after start. None mentions OBS coexistence. Our no-write capture is unique.
- **Latency proof**: none optical. All are internal arrival-to-enqueue lag (FrameBoost 535), SCK on a synthetic pattern (frameinterp), or method unstated (Kadr, FrameAmp). Ours: 240 fps filming (M1, M5).
- **Present path**: three of four card apps use AVSampleBufferDisplayLayer: no `presentedTime`, no late-drawable control. FrameBoost uses our CADisplayLink + `nextDrawable` but draws inside the tick with +2 ms lookahead and no presented log [main.swift:105-112]. None renders late and drains, as far as grep shows [inf].
- **Sound**: frameinterp and FrameBoost play sound immediately, picture later; FrameAmp documents it. CaptureInterp delays sound by the p95 of the scheduled hold, restarts the engine on steps over 12 ms [818], checks drift every 2 s [~822-830], no resampling ring. Ours: D from `presentedTime`, ±0.5 % ring, checked at the ear.
- **Hold**: CaptureInterp ~80-101 ms, Smooth60 80-120 ms, versus our budget of about 33 real-only and 66 generated, plus the card.

## 3. What should change
1. **Test N=1 first.** FrameBoost, frameinterp and protoHDMIcapture's arithmetic all use hold = one refresh plus compute (claims 23 and 31-49 ms, unmeasured optically). Our midpoint is 4.84 p50 / 8.04 p99 [M(R)], under one refresh. Move N=1 from "later" into T6/T7 as the primary candidate; keep N=2 as fallback. Do not adopt Kadr's 55-65 or FrameBoost's 23 as targets.
2. **T4 addition**: a second session, even without writes, may make macOS reset the card to its default rate (FrameBoost docs; CaptureInterp comment at 3055). Log frame duration at session start and stop, alongside the format.
3. **`presentedTime` can be missing** (FrameAmp string). Keep a fallback and flag "estimated" in the CSV; never present targets as measurements.
4. **Beat period**: CaptureInterp's comment says the delivery sawtooth repeats every ~8 s [3622]; plan estimates 16.7 s. Compare with T4's rates.
5. **Midpoint size**: frameinterp says macOS 27 lifts VT interpolation to 1080p [README:31, unverified here]. Re-test supported sizes on this Mac before fixing 720p.
6. **Pacer**: add the 0.5 s standing-queue trim and a dead band if `pacer_sim.py` shows level flips.
7. Keep: no-write capture, direct or BlackHole audio, optical bars.

Coverage note: GitHub repo search returned few multi-word hits; an unseen Mac project is possible. No other open-source Mac card-to-60 fps player found beyond those above.
