# Brief: audit every stage of the chain, and take OBS out of the capture path

Read plan/PLAN.md sections 13 and 14 first (mode C1: 4K60 capture + prediction, 4K OLED LG at 240 Hz from the Mac, present on arrival). Read-only; write only your own output file. Grep SDK headers under /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk for API facts; say when something is from memory.

## Owner's question (2026-11-28)
"What if we remove OBS from the equation? Keep it only for streaming. Why do we encode frames from OBS reading the card, rather than our own app reading the capture card and handing the frames on (or encoding them itself)? Remove the junk in between and make it faster. Check everything in the equation for the lowest latency."

## Today's setup
PS5 Pro (HDR on) → Elgato 4K S (HDMI in; HDMI out to the LG's other input; USB to the Mac) → macOS. OBS 33 reads the card (source "PS5", macos-avcapture-fast, now 1440p60 420v; would move to 4K60), composites a 1440p canvas (camera overlay, colour-fix filter, sharpen, mic with noise suppression), encodes on Apple VideoToolbox H.264 (YouTube 1440p60 20 Mbps; Twitch+Kick 1080p60 6 Mbps via the Multiple RTMP Outputs plugin). Game audio: a small helper reads the Elgato's audio via AVCaptureSession and plays it into BlackHole 2ch, OBS reads BlackHole (OBS reading the card's CoreAudio device directly drops chunks). OBS canvas render ≈3.2 ms per frame (measured today from OBS stats). Our player app (to be built) would be a second reader of the card next to OBS; T4/P4 test that sharing.

## Answer these
1. **Latency chain audit.** List every stage from PS5 frame out to photons on the LG and sound at the ear, for mode C1. For each: what it costs (measured with file, or estimate), what we control, the best trick to cut it on macOS (API or setting), and the one probe that measures it. Include at least: the card's HDMI→USB processing (does HDR→SDR tone mapping add delay? PS5 HDR off as a test), USB transfer of 4K60 (bandwidth, NV12 vs compressed), the macOS UVC/AVFoundation queue (buffer count, alwaysDiscardsLateVideoFrames, delivery thread), our copy/convert, prediction, the compositor (direct-to-display), the display link at 240 Hz, VRR, the OLED's own processing (game mode), audio path.
2. **OBS out of the capture path.** Compare, for latency of the PLAYER (the owner's screen) and for stream safety:
   (a) as planned: OBS and the app both read the card;
   (b) the app is the only reader and hands frames to OBS: options on macOS — OBS "Syphon Client" source (OBS for macOS ships one; the app would need a Syphon server, a third-party BSD-licensed framework: a new dependency the owner must approve), OBS macOS Screen Capture of a dedicated app window (ScreenCaptureKit), a virtual camera (CoreMediaIO camera extension: system extension, signing, user approval), anything else (e.g. IOSurface sharing, NDI);
   (c) the app streams by itself (VideoToolbox encode + RTMP to three services + mic, camera overlay, scenes): what it would take and the risk to the stream.
   For each: what it changes in the player's latency (probably little: OBS is not in the play path; contention and format negotiation are the real effects), what it changes in stream quality/latency, what new installs or permissions it needs, effort, and risk. Also: could the stream get the 60 fps generated frames (stream latency does not matter, so it could even use interpolation)?
3. **Recommendation** in 5 lines, and the ordered list of probes/tasks this adds (owner model from GPT 6.2 Sol / Claude Opus 5.5 / Claude Sonnet 5.5; reviewer GPT 6.2 Astra / Claude Fable 5.2; hardware or not).

Label numbers measured (file) or estimate. Under 1,100 words.
