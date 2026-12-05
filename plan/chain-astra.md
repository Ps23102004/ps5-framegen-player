## Recommendation

1. Have the player read the Elgato directly. OBS’s measured **3.2 ms** canvas render and its H.264 encode are already on the stream branch. Removing OBS saves player time only if capture negotiation or resource contention is costing it. [Chain brief](/Users/parthsingh/Developer/ps5-framegen/plan/CHAIN-BRIEF.md)
2. Start with both readers at 2160p60. Keep this arrangement if opening OBS preserves capture format, player latency and stream health.
3. If sharing fails, give the app sole video ownership. Trial a dedicated ScreenCaptureKit window first, then an owner-approved Syphon server if capture overhead or cadence warrants it.
4. Present each distinct real frame immediately. Give prediction and stream export separate deadlines so either can drop work without delaying play.
5. Keep OBS for production and HDMI passthrough as the optical reference. The plan’s **10–15 ms Mac-side figure is an estimate**. HDMI-to-photon latency on this LG remains unmeasured. [Plan §14](/Users/parthsingh/Developer/ps5-framegen/plan/PLAN.md:157)

## C1 latency audit

Stages overlap. Measure three intervals separately on a common timebase where possible: HDMI event to callback, callback to reported presentation, and presentation to light.

| Stage | Cost, control and decisive probe |
|---|---|
| PS5 HDMI output | At 60 Hz, each transport frame spans **16.67 ms** calculated. A 30 fps game can repeat each image twice. Keep 60 Hz capture to catch the first copy. Trace frame IDs or luma differences to locate first distinct arrivals. |
| Elgato processing | Scaling, HDR→SDR mapping and compression have unknown individual costs. Elgato’s advertised **30 ms** describes preview. Alternate PS5 HDR on/off at identical resolution, cadence and LG settings. Compare repeated optical measurements against passthrough in each condition. This estimates the HDR-path difference, including any changed processing. [Elgato specifications](https://www.elgato.com/us/en/p/game-capture-4k-s) |
| USB and host decode | Raw 3840×2160 NV12 at 60 requires **746 MB/s or 5.97 Gb/s**, calculated before overhead. The card’s **5 Gb/s** link therefore requires compression or another lower-payload transport. A delivered `420v` buffer can already be decoded. Connect directly. Inspect negotiated UVC format, frame interval and payload trace alongside AVFoundation’s delivered subtype. Measure transfer span and decode where traceable. [Elgato specifications](https://www.elgato.com/us/en/p/game-capture-4k-s) |
| UVC / AVFoundation queue | Each stale 60 Hz frame costs about **16.7 ms** estimated. Driver depth is unknown. Set `alwaysDiscardsLateVideoFrames=true`, use a dedicated serial delivery queue and replace a single pending frame. Log host-converted PTS, callback arrival and drop reasons. Their difference exposes jitter, but absolute HDMI delay requires an external reference. [SDK header](/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/AVFoundation.framework/Headers/AVCaptureVideoDataOutput.h:242) |
| Conversion and prediction | 4K costs unmeasured. Map IOSurface-backed Y/UV planes with `CVMetalTextureCache`, convert in the display shader and honor color attachments. Submit real frames first. Estimate motion at reduced resolution, warp the full-resolution frame for the missing game sample, repeat on cuts or misses. Timestamp both GPU passes and compare real-frame p99 with prediction off/on. |
| Display scheduling and composition | Fixed 240 Hz gives **0–4.17 ms** phase wait, mean **2.08 ms** estimated for random arrivals. Use arrival-driven `present()` and a display clock for prediction. Compare fixed 240 with advertised VRR modes. Start with two drawables and opaque fullscreen RGB Metal. Verify direct-to-display in Metal HUD. Log drawable wait and `presentedTime`. Built-in 59.94 Hz pick-to-presentation measured **24.18/25.21 ms p50/p99** in one clean run. [Probe results](/Users/parthsingh/Developer/ps5-framegen/research/RESULTS.md:150) · [Apple display guidance](https://developer.apple.com/documentation/metal/managing-your-game-window-for-metal-in-macos) |
| LG scanout and OLED | Top-to-bottom scanout can span roughly **4.17 ms** at 240 Hz estimated. Panel processing and pixel response remain unmeasured. Enable LG Game Mode, disable motion processing, and film top/center/bottom flashes or use photodiodes. Compare inputs at the same screen position. |
| Sound at ear | HDMI audio → card → AVCapture → ring → CoreAudio → LG speakers or AirPods. Direct ring target **10 ms** estimated. The BlackHole helper targets **90 ms** in code. Keep it feeding OBS, mute duplicate monitoring, and test direct player audio independently. Record synchronized flash/click at ear position per output route. Adjust trim against real-frame presentation and count output latency once. [Helper](/Users/parthsingh/Developer/ps5-framegen/base/ps5audio-blackhole-stable.swift:10) |

## Who feeds OBS?

| Route | Player and stream consequences |
|---|---|
| Two card readers | Lowest effort. Player needs capture permission. OBS retains its scenes, audio and encoders. Shared-device renegotiation, decode load and GPU contention are the risks. Stream receives original cadence. |
| App → ScreenCaptureKit → OBS | Low effort, built-in, OBS needs Screen Recording permission. Capture a clean dedicated 60 fps window. Extra rendering, capture queues, scaling or color conversion can affect stream cadence and player GPU time. |
| App → Syphon → OBS | Medium effort. Installed OBS includes `mac-syphon.plugin`. App needs approval to bundle the BSD framework. Publish a GPU texture asynchronously with bounded lifetime. Avoids window recapture. Check color, stream audio alignment and recovery when the publisher exits. [Syphon framework](https://github.com/Syphon/Syphon-Framework) |
| Virtual camera / custom IOSurface | High effort. CoreMediaIO needs a signed camera system extension and user approval. IOSurface IPC needs a custom OBS receiver, synchronization and buffer ownership. Both add maintenance and stream failure modes without an established player gain. |
| App streams itself | Highest effort and outage risk. Match OBS camera, scenes, filters, mic suppression, audio mix and sync. Build VideoToolbox H.264 renditions for YouTube 1440p60/20 Mbps and Twitch/Kick 1080p60/6 Mbps, AAC, muxing, three reconnecting RTMP outputs and monitoring. Requires camera/mic access and stream credentials. Encoder contention persists. |

Either app-fed route can export generated 60 fps. Stream-only interpolation can wait for the next distinct real frame, approximately **33 ms** at 30 fps, and delay stream audio accordingly. Bound export buffers and let slow consumers drop frames.

## Ordered probes

| Order | Acceptance evidence | Owner / reviewer | Hardware |
|---|---|---|---|
| 1 | P0/T4/P4: inspect wire/delivered formats. Compare app alone, OBS alone and both across five reopen cycles. Require stable 4K60 and zero audio gaps. | GPT 6.2 Sol / GPT 6.2 Astra | PS5, card, Mac |
| 2 | P1/P2: time conversion and prediction at 4K under load. Compare predicted images against the next real image and repeat-frame baseline. | Claude Opus 5.5 / Claude Fable 5.2 | Mac, saved clip |
| 3 | P3/P5: compare HDR, direct presentation, VRR and prediction individually. Film ≥30 presses per condition against passthrough. Measure flash/click sync per route. | Claude Sonnet 5.5 / GPT 6.2 Astra | Full rig, 240 fps phone |
| 4 | M6: compare chosen handoff with OBS baseline for 30 minutes. Require stable player p99, no excess render/encode drops, correct colors and continuous synchronized audio. Exercise app restart and OBS source recovery. | GPT 6.2 Sol / Claude Fable 5.2 | Full streaming rig |