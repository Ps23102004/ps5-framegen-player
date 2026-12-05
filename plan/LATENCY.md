# Latency estimate for the player (mode C1), 2026-11-29 night

M = measured tonight (file named), E = estimate (arithmetic shown). The physical measurements happen tomorrow (TOMORROW.md).

## Real frame: PS5 HDMI out -> photons on the LG, through the Mac
| Stage | 1440p60 capture | 2160p30 capture | 2160p60 capture | Basis |
|---|---|---|---|---|
| Elgato receives the whole frame, tone-maps/scales | ~17 | ~17 | ~17 | E: a card must hold one 60 Hz frame (16.7 ms) before USB; plus 0-3 ms processing |
| USB transfer of one frame | 0-14 | 0-31 | ? | E: NV12 frame 5.5 MB (1440p) / 12.4 MB (4K) at ~400 MB/s usable on a 5 Gbit/s link; 0 if the card streams lines while receiving. 2160p60 NV12 needs 746 MB/s, more than the link: the card must compress it or not offer it (K0 tells) |
| Which HDMI copy the card sends | 0 | 0-16.7 | 0 | E: at 30 fps capture the card may send the second copy of each game frame (PLAN §14) |
| macOS delivers the buffer to the app | ~1 | ~1 | ~1 | E |
| **Our app: arrival -> presented** | **3.5-4.6 p50, 4.7-7.6 p99** | same | same | **M**, headless replay with a simulated 240 Hz grid (Player/out/replay/*, run 2): real-only p50 4.63 / p99 4.65; with prediction p50 3.46 / p99 7.63 |
| Compositor (if not direct-to-display) | 0 or 4.2 | same | same | E: one 240 Hz refresh; Metal HUD tells tomorrow |
| Scan-out to the middle of the screen | ~2.1 | same | same | E: half of 4.17 ms |
| OLED pixel response | ~0.1 | same | same | E |
| **Total Mac path** | **~24-40** | **~24-70** | **? (K0)** | E sum. Passthrough (LG on the Elgato's HDMI out) adds ~0 |

Reading: the app itself costs about 4-8 ms. Almost all the rest is the capture card and USB, which no software on the Mac can remove. 1440p60 capture is likely the fastest input; the warp then outputs at 4K (sharpness stays close to 1440p). 2160p30 may be sharper but can cost up to ~30 ms more. Tomorrow's K1 run measures the real numbers per format.

## Generated (predicted) frames
- A predicted frame is shown at B's arrival + half the game frame (16.7 ms), within one 240 Hz refresh (M: due -> presented p50 2.0-4.8 ms, all shown slots inside one refresh + 1.5 ms).
- It shows the scene extrapolated to that moment, so motion is not delayed. Real frames are not held back: turning prediction on changed real-frame p99 by +3.0 ms in run 2 (bar 8.3 ms).
- Interpolation (the method other Mac apps use) must wait for the next real frame: +16.7 ms at best. Prediction avoids that wait.
- Cost: when motion changes suddenly the guess is wrong for one 16.7 ms frame; the engine holds the real frame when unsure (motion holds: 28 of 457 slots on clip A, 6%).

## Sound
- The app plays the Elgato's audio itself (not through OBS/BlackHole) and delays it so it lands with the picture: delay = picture delay (V) + trim - capture age (A) - output latency (L), never below one buffer + a jitter margin.
- LG speakers over HDMI: small fixed delay (E); sync tomorrow with a clap test, adjusted with A/Z (1 ms) or Shift-A/Z (10 ms).
- AirPods Pro: Bluetooth adds ~150-250 ms (E, not measured here). Sound will be late relative to the picture; delaying audio cannot fix a late sound. The status line prints how late. A "delay the picture to match AirPods" switch is NOT built (it would add that delay to the controller feel).

## What tomorrow measures (see TOMORROW.md)
K0 formats/link, K1 frame age per format (capture PTS -> arrival in the app), LG at 240 Hz with real presentedTime, Metal HUD direct-to-display, clap test for A/V, iPhone 240 fps button -> photon on passthrough vs app.
