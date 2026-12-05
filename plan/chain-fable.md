# Chain audit, and OBS out of the capture path (Claude Fable 5.2)

**M** measured (file), **E** estimate, **S** seen on this Mac today, **H** SDK header read today, **mem** from memory. Times in ms. Elgato and LG not attached: nothing was run on them.

## 1 Chain, mode C1
| # | Stage | Cost | What we control; best trick | Probe |
|---|---|---|---|---|
| 1 | PS5 → HDMI | not ours | PS5 fixed at 2160p60, 120 Hz and VRR off: the card never rescales | P0 |
| 2 | Card: HDMI → USB (scale, HDR→SDR, packetise) | never measured; 1–3 frames (E, mem) | PS5 settings only. Test HDR off: the Mac path is SDR anyway (BRIEF:12) | K2 |
| 3 | USB | 2160p60 NV12 = 746 MB/s, above a 5 Gbit/s link; a frame's last byte lands about one frame period after its first (E). 1440p60 = 332 MB/s, may land ≈7 earlier (E) | direct port, no hub; compressed 2160p60 would add decode | P0 link speed + FourCC; K1 |
| 4 | UVC/CMIO → our callback | <1–3 (E) | `alwaysDiscardsLateVideoFrames` YES is the default (H, AVCaptureVideoDataOutput.h:244); callback only retains the buffer and wakes the renderer; native 420v, no converter | K1: callback host time − PTS, p50/p99; read `kCMIODevicePropertyLatency`, `kCMIOStreamPropertyLatency` (H, CMIOHardwareDevice.h:484, CMIOHardwareStream.h:253) |
| 5 | Copy/convert | ≈0 CPU, <1 GPU (E) | no copy: CVMetalTextureCache on the IOSurface planes, YUV→RGB in the present shader | P1 GPU time |
| 6 | Prediction | 0 on real frames by design; bar p99 ≤ 10 | off the present path; a miss repeats the real frame | P1 |
| 7 | Present + compositor | built-in 59.94 Hz: 24.2 p50 (M, RESULTS:183); LG 240 Hz: 10–15 (E, §14) | present on arrival, not on a tick; `maximumDrawableCount` 2 (H, CAMetalLayer.h:108; 3 cost +16.7, M, RESULTS:160); full-screen opaque layer for direct-to-display (mem); try `displaySyncEnabled` NO (H, :143) | P3 |
| 8 | 240 Hz grid | mean 2.1, max 4.17 (E) | fixed 240 | P3 |
| 9 | VRR | saves ≤ 2.1 mean (E) | off: gain is below the risk of OLED VRR flicker (mem) | one P3 row |
| 10 | LG panel | 2–3 input lag, pixel ≈0 (E, mem) | SDR from the Mac, picture processing off | P5 |
| 11 | Sound | direct: 10 ring + device latency (E). Helper + BlackHole: +90 (E). Today the ear hears OBS monitoring of "PS5 Audio" (S), longer still. AirPods 150–250 (E) | app reads the card's audio itself with a small I/O buffer (`kAudioDevicePropertyBufferFrameSize`); OBS monitoring muted | T8 click to ear |

Largest unknowns: rows 2–3. Largest known wins: row 7 (about −10 to −15, E) and row 11 (−90, E).

## 2 OBS out of the capture path
OBS and its encoder are not in the play path. Removing OBS as a reader changes the player's median by ≈0 (E). It changes who owns the card's single USB format, and it removes one 4K60 client. Tail spikes come from GPU sharing (p99 25.2 → 40–42 under other GPU load, M, RESULTS:184; OBS render 3.2 per frame, brief). GPU sharing stays in (a) and (b); only (c) removes it.

| Option | Player | Stream | Installs, permissions | Effort | Risk |
|---|---|---|---|---|---|
| (a) both read | baseline; app may never write the format; OBS source moves to 4K and scales to 1440p | unchanged | none | P4 only | second client may reset the card's rate (survey §3.2); if P4 fails there is no plan B |
| (b1) Syphon, app is sole reader | ≈0 median; app locks and sets 2160p60 itself; +<1 GPU for a BGRA publish (1440p is enough) (E) | +≤1 frame; same OBS filters; game picture stops if the app stops | Syphon framework inside the app (BSD, owner approval). OBS side is present: `mac-syphon.plugin` (S) | ≈150 lines | medium; keep a fallback scene with today's "PS5" source |
| (b2) OBS Screen Capture of the app window | may force compositing (unknown, P3); extra 4K capture load | gets the 240 Hz screen sampled at 60: predicted frames, HUD, uneven cadence | Screen Recording permission for OBS | none | medium; worse stream |
| (b3) camera extension | ≈0 | as b1, more copies | system extension, signing, user approval | 400+ lines | high, no gain over b1 |
| (b4) NDI or own IOSurface plugin | ≈0 | NDI compresses 4K60 on the CPU | NDI SDK and OBS plugin; or a custom OBS plugin (`IOSurfaceCreateXPCObject`, H, IOSurfaceAPI.h:27): rewriting Syphon | high | reject |
| (c) app streams | best tails: no OBS GPU work | all ours | none | weeks: two VT encodes, RTMP ×3 (no system API: new library or ≈600 lines), AAC, mic noise suppression, camera with background removal (S: the scene uses it), CLUT, sharpen, scenes, reconnect | high: every bug is on air |

Sound in (b1): the app replaces the helper and feeds BlackHole for OBS.

Generated frames on the stream: a 60 fps game leaves nothing to add. For a 30 fps game, yes, with (b1): a second Syphon texture carrying VT interpolation 30 → 60 (≤1080p, M, RESULTS:33), about 50 late (E), with OBS's sync offset on "PS5 Audio". It competes with play for GPU: later, behind a switch.

## 3 Recommendation
1. Removing OBS from capture does not make the owner's picture faster; it makes capture safer. The milliseconds are in the card, the 240 Hz present, and sound.
2. Aim for (b1), app as sole reader with Syphon to OBS, if the owner approves the dependency and K3 passes; else (a) after P4.
3. Do not build (c) or (b3).
4. Present on arrival at 240 Hz, direct-to-display, VRR off; play sound direct from the card.
5. Before fixing C1, test PS5 HDR off and 1440p against 2160p capture: either may beat 4K on delay.

Added probes, in order (owner / reviewer / hardware):
- **K0**, inside P0: CMIO latency properties, USB link speed, FourCC at 2160p60 — Sonnet 5.5 / Astra / Elgato.
- **K1**: `capture_probe` adds callback − PTS and arrival jitter; 2160p vs 1440p, HDR on/off, OBS on/off — Sol / Fable / Elgato + PS5.
- **K2**: optical card delay: LG on passthrough beside the MacBook screen showing real-only capture, filmed at 240 fps, minus the built-in present path (M) — owner + Sonnet 5.5 / Fable / all.
- **K3**: Syphon spike: app publishes the capture, OBS Syphon Client replaces "PS5"; 30 min; render lag, drops, colour, app quit — Opus 5.5 / Astra / Elgato + OBS; needs the owner's yes.
- **P3** gains rows: present on arrival, `displaySyncEnabled` NO, Screen Capture on/off.
- **P4** stays as the test of fallback (a).
