# 4K frame generation for PS5 Pro

The goal is a smoother camera pan while retaining the PS5's genuine 3840×2160 frames. Smooth60 should show the generated result on the Mac and send the same signal to OBS.

1. **Preserve the originals.** Select the Elgato's 4K USB mode if it is available. Deduplicate the repeated HDMI frames in a 30 fps game. Copy and present each distinct original at full resolution. Skip picture enhancement on this path.
2. **Generate the missing frame.** Take a 1080p copy of each original for VideoToolbox. Generate one midpoint, upscale only that frame with a single VideoToolbox transfer, and match the original's capture pixel format. Interleave the originals and generated frames at their capture-derived timestamps.
3. **Limit delay.** Start the app's synchronized audio and video buffer at 40 ms. Allow it to adapt up to 65 ms in 4K mode. Omit a midpoint when it misses its timing window or work backs up. Keep the original at its timestamp. The playback buffer is part of the overall delay measured on the play screen.
4. **Verify with movement.** Test both 30 and 29.97 fps timing, native frame preservation, output format, skipped midpoints, and a short recording. With the Elgato connected, pan the camera for ten minutes while OBS runs. Confirm approximately 60 distinct output frames per second and check late and skipped frame counts. Film the passthrough display and Mac display together at 240 fps to compare controller-to-picture delay. Each camera frame is about 4.2 ms.

TwIL-8B provided local implementation drafts. Review corrected the previous-frame state and the timing units before integrating the code. The generated-frame scaler was selected by comparing the time needed by the VideoToolbox transfer and MetalFX paths under the same synthetic recording workload. The live hardware test determines whether the build meets the desired feel and cadence on the user's actual setup.

## Result

The build passed synthetic tests on the M3 Pro. Original input planes matched byte-for-byte after copying. Generated image motion landed between the two source positions. Tests covered 4K capture selection, both 30 and 29.97 fps inputs, missed deadlines, and clearing the preceding frame on reset.

The 179-frame, 3840×2160 H.264 test recording had 59.94 fps presentation spacing. The recorder uses a 60,000-tick timebase to preserve that cadence. The measured stage included the 4K copy, 1080p interpolation, and 4K expansion while recording. Over 85 warm pairs it measured 29.5 ms at p50, 32.7 ms at p95, and 36.2 ms maximum, against 33.4 ms between source frames at 29.97 fps.

The Elgato was unavailable for the live playthrough. HDMI negotiation, real gameplay cadence, controller-to-screen latency, and stability with OBS still require the connected test above.
