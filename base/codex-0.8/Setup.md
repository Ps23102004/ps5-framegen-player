# Smooth60 Capture

Smooth60 0.8 keeps the PS5's distinct 3840×2160 capture frames at their original resolution. It generates each midpoint at 720p and scales that frame to 4K. If a midpoint misses its display slot, the source frames continue on schedule.

## 4K play on the Mac

1. Connect the Elgato over USB 3 and use a 2160p HDMI signal. You can keep PS5 HDR on for the monitor connected to the Elgato's HDMI Out. The Elgato 4K S supplies tone-mapped SDR over USB to the Mac. Leave **Colour → Auto** selected for normal range handling.
2. Set **Source → Capture resolution → Prefer 4K**, choose **Start**, and turn **Frame generation** on. Check that **Input** reads **3840×2160**.
3. Open full screen and pan the game camera. Compare **Game** near 30 fps with **Preview** near 60 fps. Preview counts frames the macOS renderer presents. The separate **Queued** count shows frames submitted to the renderer. A static scene can stay on one image. Check **Late** and **Skipped** in the detailed overlay during motion.
4. 4K mode uses a fixed 65 ms target buffer and a 48 kHz stereo PCM audio monitor. The **Audio** panel shows the playback state and lets you adjust sync. To measure controller-to-display latency, film the passthrough monitor and Mac preview together at 240 fps while triggering a visible in-game action.
5. Use **F8** or **⌘R** for a local 4K HEVC recording. The 4K recorder waits for 3840×2160 frames. To stream, enable **Stream output** and use the OBS settings below.

## 1440p capture and alternate settings

1. Connect PS5 Pro HDMI to the Elgato HDMI In, Elgato HDMI Out to the TV or monitor, and Elgato USB directly to the Mac with a USB 3 cable.
2. For this SDR setup, set PS5 **Settings → System → HDMI → Enable HDCP** to off and **Settings → Screen and Video → Video Output → HDR** to off. Use **Test 1440p Output** to check compatibility. You can keep a working 2160p display signal if the card exposes a 1440p USB capture mode with that input.
3. Open **Smooth60 Capture.app** and allow camera and microphone access for the card. Choose the Elgato and **Prefer 1440p60** under **Source**, then start capture. The mode is a preference and falls back if the card cannot offer it. Confirm the live input reads **2560×1440**, and compare the **Input**, **Game** and **Output** frame rates while panning the camera.
4. If **Game** is about 60 fps, turn **Frame generation** and **Upscaling** off for the full-resolution 1440p feed. For the shortest path in OBS, you can capture the Elgato directly in this case.
5. If **Game** is about 30 fps, enable frame generation with **60 fps** selected. Choose **Upscaling → 1440p** for a 1440p-sized feed, or keep it off for 1080p streaming. Start with enhancement off. Choose the output mode before recording. Use **F8** to start and stop a local recording.
6. For low-latency play, use the Elgato HDMI Out to a TV or monitor in Game Mode. OBS can receive interpolated motion at the same time. If you want interpolation on the MacBook play screen, the app has to receive the next real frame before it can draw the midpoint. To measure the extra delay, film the passthrough display and Smooth60 preview together at 240 fps while triggering a visible in-game change. Each camera frame is about 4.2 ms. Smooth60's latency readout is its playback buffer.

[Elgato 4K S specifications](https://help.elgato.com/hc/en-us/articles/37196014096017-Elgato-Game-Capture-4K-S-Technical-Specifications)

## OBS and multistreaming

1. Use a duplicate OBS profile and scene collection for the test. In Smooth60, enable **Stream output**. In OBS add **macOS Screen Capture → Window Capture → Smooth60 Stream Output**, fit the source to the canvas, and disable the direct Elgato video source. Smooth60 owns the card and OBS captures its processed feed.
2. Check the game-audio meter for that capture source. If a separate **macOS Audio Capture** source targeting Smooth60 is needed, use only one game-audio route. Add the mic separately and check sync with a visible game action and its sound.
3. Start with **1920×1080, 60 fps, H.264 CBR, 6,000 kbps video, 2-second keyframes, AAC stereo 128 kbps**. In Advanced Output, **x264 veryfast** is Kick's documented Mac path. Use the installed **Multiple RTMP Outputs** plugin to reuse the OBS encoder for Kick and YouTube. Three direct sends at this setting use about 18.4 Mbps before transport overhead. Budget around 25 Mbps of sustained upload.
4. YouTube accepts **2560×1440 at 60 fps**. For a YouTube-only stream, choose 1440p60 output and set **34 Mbps for H.264** or **24 Mbps for HEVC** if your encoder and RTMPS output support it. Keep the OBS canvas at 1440p and check that the captured window fills that space with at least 1440p of source pixels. For simulcasts, start with equal video settings. Twitch requires its viewer experience to be at least as good as the other destinations. Verify your Twitch 1440p eligibility and quality before pairing it with a 1440p YouTube simulcast. If you are in the Kick Partner Program, use its multistream toggle for Twitch or YouTube.
5. Record a ten-minute fast-motion sample before going live. Open **View → Stats** in OBS and check rendering lag, encoding lag, and network drops during an authorized test broadcast. Check Smooth60 for generated or skipped frames and whether upscaling stays active. If encoding falls behind, turn upscaling off for the stream test or test 1440p before returning to a 4K local output.

[OBS macOS Screen Capture](https://obsproject.com/kb/macos-screen-capture-source) · [OBS Multi-RTMP](https://github.com/sorayuki/obs-multi-rtmp) · [Twitch broadcast settings](https://help.twitch.tv/s/article/broadcasting-guidelines?language=en_US) · [Twitch simulcasting](https://help.twitch.tv/s/article/simulcasting-guidelines?language=en_US) · [Kick encoder settings](https://help.kick.com/en/articles/7066931-how-to-stream-on-kick-com) · [Kick Partner simulcasting](https://help.kick.com/en/articles/11091744-how-to-multistream-on-kick) · [YouTube encoder settings](https://support.google.com/youtube/answer/2853702?hl=en)

## Verification

See Plan.md for the live PS5 and Elgato measurements and the scope of the audio and recording tests.
