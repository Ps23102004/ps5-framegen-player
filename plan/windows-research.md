# Windows: console + capture card + frame generation

Claude Sonnet 5.5, 2026-11-28. Read-only. Labels: **vendor** (maker or developer claim), **measured (method)**, **inf** (our inference).

## 1. Tools

| Tool | Method | Vendor claim | Measured (method) | Includes |
|---|---|---|---|---|
| Lossless Scaling LSFG 3 (closed) | Interpolation, fixed x2-4 or adaptive | "24% lower than LSFG 2" | OSLTT, 40 fps base, x2: 28.47 → 41.70 ms (LSFG 2: 54.31), reported by CptTombstone [S1]. A Steam user, method unstated: 60 base, x2, 29-32 → 36-42 ms [S2] | PC game, no card. No console measurement found; a "66 ms" PS5 figure is secondhand, unverified [S3] |
| Veyra / PushFPS (GPL) | Interpolation (VFG, DLSS FG, RIFE, AMD FRC). **"Predict" = extrapolation, experimental, off by default** | Developer: 10-20 ms at 1440p60 NV12, 30-40 ms at 4K60 NV12 (10 Gbps or PCIe card), 80-100 ms at 4K30 HDR; interpolation adds up to 33 ms at 30 fps; Predict "up to one frame less, on paper" [S4]. "10-20 ms below OBS": press, unverified [S5] | Software clock, callback → Present return, p95: 2.64 ms YUY2 1080p60, 4.12 MJPEG, 17.5 with NR+SR+FG x2 [S6]. No optical test published | Software only; excludes card, scan-out, display |
| FrameDoubler (Veyra fork) | Interpolation | Developer: 25-40 ms, 4K60, VFG x2 [S7] | none | App readout |
| Glasir | Interpolation | none | Software, window, no card: Reflex 2-5 ms sooner [S8] | Software |
| Elgato 4K S / 4K X | Capture | Elgato: "as low as 30 ms" in software preview [S9]; its own comparison page gives none [S10] | none independent found | 4K S: 5 Gbps USB; 4K X: 10 Gbps [S10] |
| OBS forum guide | Capture | n/a | Leo Bodnar tester, 1080p60, fullscreen preview, display lag subtracted: Elgato 4K Capture Utility up to 200 ms, Game Capture 63+ ms [S11] | Card + preview app, old cards |
| Magewell Pro Capture | Capture | 1080p60 32.04 → 17.68 ms with low-latency + partial notification; 4K60 120.37 → 91.15 ms [S12] | method unstated | Card + SDK + JPEG encoder |
| NVIDIA Smooth Motion, AMD AFMF | Driver | none | **No evidence** they work on a capture preview | n/a |
| Asuka, Clarion (Mac; not in survey.md) | VT interpolation | none | Software timestamps, M4 Air, 1080p60 USB card: 20.8-22.8 ms VSync off, 45.5 on, ML 720p 38.4 off [S13]; Clarion 43-66 ms VSync on, about 31 off [S14] | Capture timestamp → Metal present |

## 2. Techniques behind the best numbers

1. **Uncompressed capture** (YUY2/NV12/P010, never MJPEG/H.264) [S4, S11]. Veyra's log: MJPEG +1.5 ms at 1080p60, +7 ms at 4K18, CPU [S6].
2. **Lower resolution:** the developer's 1440p60 vs 4K60 gap (vendor) is about 20 ms.
3. **No converters, one-slot overwrite mailbox, no waiting on source timestamps** [S6].
4. **Present:** flip-discard, 3 buffers, `SyncInterval 0` + `ALLOW_TEARING`; low-latency mode adds a waitable object (max frame latency 1) and fullscreen to skip the compositor [S15 `PresentSink.cpp` 205-210, 375, 554]. Microsoft: independent flip bypasses the compositor, waitable gives one frame, allow-tearing is lower still [S16]. A windowed region or layered overlay blocks independent flip, +8-16 ms (Veyra's inference) [S6].
5. **VRR:** "almost no delay"; without it a frame waits up to a refresh [S4].
6. **Console at 120 Hz** where the card captures 120: frames arrive about 8 ms sooner (vendor) [S4].
7. **Pacing repair:** line fit through arrival times, at most one capture refresh late [S4].
8. **Audio:** delay sound by the picture's time in the app, plus manual 10 ms steps [S4].
9. **Interpolation holds one source frame (about 33 ms at 30 fps).** Only Predict avoids it: newest real frame at once, forecast next, every pixel from a real frame, "Guard" shows the nearer real frame where motion is too large [S4]. No latency number published.
10. **LS settings:** queue target 1 (0 unstable), max frame latency 2-3, sync mode off (allow tearing) lowest, DXGI slightly faster, WGC recommended [S17]. These act on a captured game window, not on a card.

## 3. Lessons for the Mac plan

| Lesson | Mac mapping |
|---|---|
| 4K60 may be compressed on the 4K S: 3840×2160 NV12 at 60 fps is 5.97 Gbit/s, above 5 Gbps (inf, arithmetic). PushFPS says uncompressed 4K60 needs 10 Gbps or PCIe [S4]. | P0: `AVCaptureDevice.formats`, record subtype per format and USB speed. |
| Measure the card as frame age at callback (Asuka). | Sample timestamp vs `CMClockGetTime(CMClockGetHostTimeClock())` in the `AVCaptureVideoDataOutput` delegate. Asuka, 1080p60, measured (software): uncompressed 17.4 ms (CoreMediaIO), 17.6 (AVFoundation, forced format), MJPEG 22.2, AVFoundation default `.high` **57.4 ms at 20 fps** [S13]. About one frame time is the floor (inf). |
| Set format explicitly. | Conflicts with our no-write rule: T4 logs what the default gives. |
| Tearing present is lowest (VSync on: +23 ms at 60 Hz, Asuka [S13]). | `CAMetalLayer.displaySyncEnabled = NO`. Clarion: timestamps then mean hand-over, not photons, so the camera decides [S14]. |
| Short queue. | `maximumDrawableCount = 2` (Apple: 2 minimizes latency) plus a semaphore of 2 [S18]. No waitable object; the semaphore is the equivalent. |
| Independent flip. | Direct-to-display: fullscreen, opaque layer, `framebufferOnly = YES`, verify in Metal HUD [S18; third-party mirror of an Apple skill, verify]. No overlay windows. |
| VRR. | Needs validated display, "Variable" in Display settings, fullscreen [S19]; detect with `NSScreen.minimumRefreshInterval != maximumRefreshInterval`. Apple advises against HDMI [S20]: check the LG cable. |
| Predict has a Windows design match but no latency evidence. | No Mac API; our own Metal block match + warp (§13); Guard = our confidence mask. |
| Console 120 Hz saves about 8 ms (vendor). | 4K S lists 1440p144; 1440p120 NV12 is 5.3 Gbit/s, so compressed on 5 Gbps (inf). Add to P0; a 30 fps game may not output 120 Hz. |
| Magewell partial delivery. | No Mac/UVC equivalent for the Elgato (whole frames). |
| Audio delay = time in app. | Already in plan §3 (`AVAudioEngine`). |

## 4. Suggested PLAN §13-14 changes

1. **Card delay "never measured":** add a provisional 17-25 ms (inf, other cards on Mac [S13, S14]); T4 logs frame age at callback for every P0 format.
2. **§14 "2160p60":** gate on P0. If 4K60 is compressed, measure frame age and decode cost at 2160p60 vs 1440p60 first; Windows (vendor) says about +20 ms for 4K.
3. **§13 "VRR or direct-to-display 8-16 ms":** true at 60 Hz. At 240 Hz one refresh is 4.2 ms, so about 4 ms ceiling (inf). Keep direct-to-display, demote VRR.
4. **P3:** add `displaySyncEnabled = NO` with 2 drawables; software numbers there are lower bounds, optical only.
5. **T4:** log session preset and `activeFormat` before and after start.
6. **Do not adopt** LSFG's 41.7 ms (PC only) or Veyra's 10-20 ms (no stated method) as targets.

Coverage: no optical measurement of any console + card + frame-generation chain found; Elgato latency modes undocumented; LS is closed source.

## 5. Sources

- S1 tomshardware.com/video-games/pc-gaming/lossless-scaling-3-update-touts-greatly-improved-latency-and-performance-universal-frame-gen-tool-boasts-24-percent-reduced-latency; OSLTT via forum.beyond3d.com/posts/2363851 (via search summary)
- S2 steamcommunity.com/app/993090/discussions/0/598517164755927068 (search summary)
- S3 gamefaqs.gamespot.com/boards/264562-playstation-5/81212128 (search summary)
- S4 github.com/DosukaSOL/PushFPS README.md
- S5 tweaktown.com/news/114702 (403; search summary)
- S6 PushFPS docs/history/reports/CAPTURE_LATENCY_INVESTIGATION_2026-09-16.md, CAPTURE_LATENCY_AUDIT_2026-09-11.md, CAPTURE_LATENCY_REVIEW_2026-09-22.md
- S7 github.com/deuxdoom/FrameDoubler; S8 github.com/Abhito/Glasir
- S9 notebookcheck.net Elgato Game Capture 4K S review; S10 elgato.com/fr/en/explorer/products/capture/whats-the-difference-between-4k-s-and-4k-x/
- S11 obsproject.com/forum/resources/capture-card-documentation-latency-decode-modes-formats-more.777/
- S12 magewell.com/developer/26/detail
- S13 github.com/kirinyoku/asuka; S14 github.com/ashenknight-afk/Clarion
- S15 github.com/DosukaSOL/PushFPS src/gfx/PresentSink.cpp
- S16 learn.microsoft.com/en-us/windows/win32/direct3ddxgi/for-best-performance--use-dxgi-flip-model
- S17 sageinfinity.github.io/docs/Guides/LS settings Info
- S18 claudepluginhub.com/skills/apple-game-porting-skills-game-porting-skills/presenting-metal-drawables
- S19 developer.apple.com/videos/play/wwdc2021/10147; S20 support.apple.com/102144
