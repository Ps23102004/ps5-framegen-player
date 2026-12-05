You are GPT 6.2 Sol, implementer for ONE bounded task. Read plan/PLAN.md (sections 3, 4, 6 row T4, 7, 10, 11) first.

Task T4 (code only now; the run happens later with the hardware attached): write `research/probes/capture_probe.swift`, a single-file command-line Swift probe that opens the Elgato 4K S as a SECOND capture client next to OBS and the BlackHole helper, and measures whether that disturbs anything.

Hard rules (fail the task if broken):
- Never call `lockForConfiguration`, never set `activeFormat`, `activeVideoMinFrameDuration`, `activeVideoMaxFrameDuration`, never set a session preset (`.inputPriority` is unavailable on macOS; leave the default and do not assign `sessionPreset` at all). `grep -n "lockForConfiguration\|activeFormat *=\|FrameDuration *=\|sessionPreset" capture_probe.swift` must print nothing that assigns.
- Video output: request NO pixel format conversion (`videoSettings = [:]`), `alwaysDiscardsLateVideoFrames = true`.
- Do not run it against a device in this task (the Elgato is not attached now). Do not touch OBS, BlackHole, the helper, or anything outside `research/probes/`. No installs, no network.

What it does (flags): `--seconds N` (default 600), `--cycles K` (default 5: the run is split into K open/close cycles of the second client with 5 s closed gaps), `--video 1|0`, `--audio 1|0`, `--csv <path>`.
- Finds the device whose localizedName contains "Elgato 4K S" (video and its audio device).
- Before, during (every 1 s) and after each cycle: logs the device's `activeFormat` (dimensions, FourCC, max frame rate) and `activeVideoMin/MaxFrameDuration`. Any change from the first sample is a FORMAT CHANGE event (counted, timestamped).
- Video callbacks: per frame log host time (CMSampleBuffer PTS converted to host clock via the session's synchronizationClock and `CMSyncConvertTime`), callback arrival `CACurrentMediaTime()`, delivered width/height/FourCC, a sparse luma difference vs the previous frame (every 32nd row, every 4th pixel, mean absolute difference) to classify new vs duplicate frames.
- Rates: measured delivered fps to 0.001 over the whole run (frames / (last PTS − first PTS)), distinct-frame rate, and the main display's refresh (`CGDisplayCopyDisplayMode(CGMainDisplayID())` and `NSScreen.main.maximumFramesPerSecond`), so the 60.00 vs 59.94 question is answered. Also report the drift (phase) between distinct-frame times and a 59.94 Hz grid over time.
- Audio callbacks: per buffer host time and frame count; detect gaps (> 1.5 buffer durations between consecutive buffers) and count them.
- Jitter: callback arrival − PTS (host): p50/p99/max.
- End report: format-change events (must be 0), delivered fps, distinct fps, display refresh, cadence pattern counts (new/dup), jitter stats, audio gaps, and two lines: `VIDEO VERDICT: PASS|FAIL (<reason>)` (fail on any format change or any change in delivered format during the run) and `AUDIO VERDICT: PASS|FAIL (<reason>)` (fail on any audio gap). Note in the report that OBS dropped frames and helper underruns are checked separately from OBS stats and the helper's own counters.

Build: `xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 research/probes/capture_probe.swift -o research/probes/capture_probe` must succeed with 0 errors. Put the build command in the file's first comment. Run it once with no device present and show that it exits cleanly with "Elgato 4K S not found" (that is the only run allowed).

Output (your final message): the full source path, the build output, the no-device run output, the grep line above with its (empty) result, and a "Not done" list. Do not claim any measurement.
