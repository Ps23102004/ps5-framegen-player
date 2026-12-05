# PS5 Player C1 specification

Build one fullscreen macOS 27 player. The Mac owns the Elgato, shows each distinct game frame at the earliest opportunity, predicts between arrivals, plays card audio directly, and publishes **PS5 Capture** to OBS. Start with **2× prediction using Metal block matching at 640×360**. The owner’s target is approximately 33 ms from Mac capture callback to visible response. Report card delay and controller-to-glass latency separately.

Numbers labeled **M** are measurements. Other thresholds below are proposed acceptance bars or starting estimates. No player acceptance run has been performed under this specification.

## 1. Capture, ownership, and presentation

The session queue selects the Elgato by device ID, preflights camera and microphone permission, installs both inputs in one `AVCaptureSession`, and locks the video device across format selection and `startRunning()`. Verify active format, frame durations, delivered dimensions and FourCC after startup. Observe format/duration changes and dropped samples. On change, invalidate outstanding work, drain, rebuild pools and recheck. An explicit unavailable format fails with the enumerated choices.

| Input | Player behavior |
|---|---|
| 2160p60 or 59.94 | Detect 2:2. The first copy advances the real image. Its duplicate preserves the pending midpoint. Genuine 60-distinct footage plays real-only at source rate. |
| 2160p30 or 29.97 | Treat every timely arrival as a candidate distinct frame. Lock from consecutive single-slot intervals. Static repeats suppress prediction. Preserve 4K detail and measure which HDMI copy the card delivers. |
| 1440p60 or 59.94 | Apply the same 2:2 rule. Warp at 1440p and scale once to the native drawable. |

Video and audio callbacks timestamp arrival immediately and convert source PTS from `session.synchronizationClock` to host seconds. Video hands a retained buffer to a latest-frame mailbox. A short GPU pass compares adjacent delivered luma planes. Port the online `cadence_ref.py` thresholds and eight-observation 2:2 lock. For 30 Hz, use a separate eight-interval 1:1 lock. Track the median of eight valid distinct PTS intervals, initially 33.37 ms. Re-anchor phase at each distinct arrival. On uncertainty, show the candidate real immediately and suspend generation until lock returns.

**240 Hz rule.** A serial presenter wakes on a real-frame notification, acquires a drawable late and plain-presents immediately. It never waits for motion or a display-link tick. The nominal refresh grid is 4.17 ms. `CADisplayLink` tracks screen phase and measures realized refresh. A host timer wakes the presenter at `arrival(B) + kT/f`, with `f=2` or `4` and `1 ≤ k < f`. Compute ahead offscreen. At due time present only a ready prediction for the current B. Otherwise retain or restore B and count the miss. Expire each missed slot permanently.

A newly classified real invalidates all older prediction tokens. Real wins ties. Recheck the token and latest real after `nextDrawable()` and immediately before serialized commit. A committed present is irreversible, so allow at most one outstanding presentation and give the newest real the next drawable. Use two layer drawables. Compare sync on/off on the LG. `R` cancels generation and immediately restores the latest real.

AppKit owns window, keys and display configuration. Separate queues own capture, cadence, motion, presentation, Syphon and CSV draining. Preallocate IOSurface-backed decoded frames, adjacent luma history, motion fields, masks and bounded real/prediction targets. Lease slots through every consuming GPU completion, retaining pixel buffers and CVMetalTexture wrappers. Reuse shared conversion results via GPU dependencies. On exhaustion discard speculative work first. Callbacks never wait for GPU, disk or OBS. Syphon’s bounded mailbox publishes capture-rate real frames by default, optionally the generated sequence, without the HUD.

Decode file input ahead into a bounded rolling pool, retaining both NV12 planes and color attachments. Pace against absolute rational-rate host deadlines, stamp actual arrival, and report missed emissions. Real and predicted paths share the spike’s range, matrix and chroma-siting conversion. Use tagged BT.709 SDR for the first hardware run. Reject unsupported HDR transfers explicitly.

## 2. Files and integration contracts

All paths below are relative to `Player/`. Freeze `Types.swift` first. Swift signatures below are the cross-file surface. `Double` timestamps are monotonic host seconds.

| File | Owner | Contract |
|---|---|---|
| `Types.swift` | Sonnet | `Frame(id: UInt64, pts: Double, arrival: Double, image: CVPixelBuffer, format: CMFormatDescription)`; `AudioChunk(pts: Double, sample: CMSampleBuffer)`; `Picture(epoch: UInt64, id: UInt64, fraction: Double, texture: MTLTexture, lease: Lease)`; `Lease` releases on last consumer. `Source.start(video: @escaping (Frame)->Void, audio: @escaping (AudioChunk)->Void) throws`, `stop()`. Define `Config`, `Action`, `Verdict(distinct: Bool, locked: Bool, cut: Bool, period: Double)`, `Event` with CSV fields below. |
| `LiveSource.swift` | Sonnet | `LiveSource.init(_ c: Config) throws`, conforms to `Source`. Adapt `capture_probe` guards and `syphon_spike` format selection. |
| `FileSource.swift` | Sonnet | `FileSource.init(_ c: Config) throws`, conforms to `Source`. Supports native PTS, 2:2 replay, 1:1 replay and timestamped PCM. |
| `Video.swift` | Sol | `Video.init(_ c: Config) throws`; `prepare(_ f: Frame, done: @escaping (Picture,Double)->Void)` returns real image and adjacent-frame luma MAD. Owns conversion shaders and target leases. |
| `Motion.swift` | Opus | `Motion.init(_ c: Config) throws`; `predict(_ a: Frame, _ b: Frame, epoch: UInt64, fractions: [Double], ready: @escaping (Picture)->Void)`; `verify(_ c: Frame)->Bool?` returns latest completed verdict. Owns motion shaders and asynchronous verification. |
| `Pipeline.swift` | Opus | `Pipeline.init(_ c: Config, video: Video, motion: Motion, present: Presenter, stream: StreamOut, audio: AudioOut, log: Trace)`; `ingest(_ f: Frame)`, `apply(_ a: Action)`, `stop()`. Owns cadence, epoch, timers and cancellation. |
| `Presenter.swift` | Sol | `Presenter.init(_ c: Config, shown: @escaping (Picture,Double?)->Void) throws`; `invalidate(_ epoch: UInt64)`, `submit(_ p: Picture)`, `apply(_ a: Action)`, `stop()`. Supports window and timed headless sink. |
| `AudioOut.swift` | Sol | `AudioOut.init(_ c: Config) throws`; `push(_ a: AudioChunk)`, `setVideoDelay(_ seconds: Double)`, `trim(_ seconds: Double)`, `stop()`. |
| `StreamOut.swift` | Sonnet | `StreamOut.init(_ c: Config) throws`; `publish(_ p: Picture)`, `stop()`. Embed the vendored Syphon framework and license. |
| `Trace.swift` | Sonnet | `Trace.record(_ e: Event)`, `close()`. CSV includes source ID/PTS, arrival, verdict, epoch, fraction, due/ready/commit/presented times, drawable wait, miss reason, audio trim and underruns. |
| `Tests.swift` | Sonnet | `Tests.run(_ name: String, config: Config) throws` uses production components. |
| `Main.swift`, `build.sh`, `Info.plist` | Sonnet | `@main PlayerMain.main() throws` wires CLI, controls and shutdown. `Player/build.sh` invokes optimized `xcrun swiftc`, embeds and ad-hoc signs `Player/build/PS5Player.app`. Include camera/microphone usage strings and games category. Compile shader strings at startup. |

`G` toggles generation, `2`/`4` select factor, `[`/`]` adjust warp strength independently of due time, `H` toggles real/predicted fps, misses, motion time, arrival-to-present and audio offset. `S` toggles sync, `A`/`Z` adjust audio trim and Escape quits.

## 3. Prediction and verification

**M, M3 Pro, 4K output under load.** Clean wall-time p50/p99 was **4.96/9.53 ms** for block matching and **14.42/19.31 ms** for VT at 640×360. VT at 1280×720 took **20.58/33.02 ms**. Across 573 locked pairs, full-step luma PSNR was 22.78 dB repeating B, 26.00 block and 27.07 VT. Select VT only when the complete loaded player passes 12 ms p99 arrival-to-ready at 2× and improves RGB quality. Qualify 4× separately against its first 8.34 ms deadline and each subsequent slot. [Block timing](research/probes/out/predict/timing/3840x2160_m640_block_on_night.log) · [VT 360p](research/probes/out/predict/timing/3840x2160_m640_vtof_on_night.log) · [VT 720p](research/probes/out/predict/timing/3840x2160_m1280_vtof_on.log) · [Quality](research/probes/out/predict/run_3840x2160_quality.log)

Match 8×8 blocks within ±16 low-resolution pixels. Normalize both engines to `B(x) ≈ A(x+d)`. Gather full-resolution B at `uv + α*d/lowSize`, with `α=k/f` at default strength. Sample luma and chroma at corresponding positions. Invalid coordinates and disocclusions use B at the original pixel. Freeze static/HUD pixels below 1 luma code of local change. Fade confidence across residuals of 15–40 codes. Reject inconsistent reverse vectors above 2 low-resolution pixels where available. Hold B on cuts, cadence breaks, or when over 25% of moving blocks saturate the search. Compare a cached low-resolution full-step forecast with the next timely distinct C. If mean absolute error exceeds 12 codes and 1.2× repeat error, suppress predictions for one second, then require lock.

## 4. Audio

Use LG speakers for calibration. Let `V = median(real presentedTime − host video PTS)`. Target acoustic time for audio PTS `t` is `t + V + trim`. Estimate callback-to-ear latency `L` from output device latency, safety offset, selected stream latency and buffer frames divided by actual sample rate, plus calibrated residual. With audio callback age `A`, extra delay is `max(0, V + trim − A − L)`. When scheduling from HAL `inOutputTime`, that timestamp already locates hardware handoff. Add only remaining downstream latency. Report unavoidable AirPods lag at zero added delay.

Start at 128 frames if supported. A timestamped PCM ring uses slow occupancy feedback and bounded ±0.5% resampling for drift. Re-anchor on discontinuity, underrun or route change. Tee optional BlackHole audio independently and mute OBS monitoring. SDK contracts checked in `AudioHardware{,Base}.h`, `AVCaptureSession.h`, `CAMetalLayer.h` and `MTLDrawable.h`.

## 5. Tonight’s acceptance runs

- **Headless** `--test unit` must pass cadence golden traces, translated color squares, cuts, static HUD, early-real races, blocked drawables, lease exhaustion, clock drift and trim sign. Color bars must match reference RGB within two codes per channel. These exercise logic and shaders.
- **Color quality** `--test quality` uses colorful gameplay with pans, HUD and occlusions. Check decoded chroma and exported RGB. Score full-step against held-out C and half-step against withheld frames from verified distinct 60 fps footage. Report per-channel PSNR/SSIM, repeat baseline, wins and fallback coverage. Target ≥1 dB mean RGB gain and ≥90% wins on moving pairs. Export labeled typical/worst PNG crops and synchronized repeat/predicted/reference video. A 2:2 recording has no midpoint ground truth.
- **Replay** `--test replay` runs identical 4K content at 60-slot 2:2 and 30-slot 1:1, crossing GPU load off/on (4 ms work, 2 ms gap) with Syphon off/on and a consuming client. Require zero stale commits, ≥99% eligible midpoints ready on time, and real-frame p99 regression ≤1 built-in refresh versus `R`. Report fallback and decode drops separately. Simulated arrivals exclude USB delay.
- **Window and soak.** Repeat both inputs fullscreen on the built-in panel. Check keys, color, resize, audio and measured refresh. Exclude missing `presentedTime` from latency percentiles and report coverage. Loop the loaded case ten minutes. Require zero underruns, bounded slots and final-minute median RSS within 32 MiB of minute two. LG scanout, Bluetooth acoustics and OBS streaming remain hardware tests.

## 6. Tomorrow and work order

1. **K0/K1.** Connect Elgato directly. Enumerate USB speed, FourCCs and rates. Compare offered 2160p60, 2160p30 NV12 and 1440p60 for PTS age, drops, color and compression. Select the lowest-delay stable 4K mode, retaining 1440p60 as fallback.
2. **P3/K3.** Run `--screen LG --display-mode hz:240 --link-hz 240`. Verify actual refresh, direct display via Metal HUD, sync/tearing and 120/60 Hz comparisons. In an OBS test scene consume **PS5 Capture** for 30 minutes. Check color, render drops and reconnection after restart.
3. **Physical acceptance.** Record flash/clap at the ear on LG and AirPods. Target p95 sound lead ≤15 ms and lag ≤45 ms. Film controller and LG together at 240 fps for ≥30 presses each on passthrough, `R` and 2×. Report median/p95 alongside software timing.
4. **Build order.** Sonnet freezes contracts, then builds sources, packaging and tests while Opus implements cadence/prediction and Sol implements display/audio. Integrate real-only first, then 2×, Syphon and 4×. Fable reviews motion sign, masks and RGB evidence. Astra reviews ownership, stale-present races, clock arithmetic and end-to-end traces before hardware sign-off.


## 7. Lead decisions (binding; added after Astra's spec, Fable's P1 review plan/review-fable-P1.md, and display facts read tonight)

**Display facts (measured 2026-11-29 01:50, scratchpad modes tool):** LG ULTRAGEAR+ is attached to the Mac now. Current mode 6016x3384 pixels ("looks like 3008x1692") @144 Hz, a SCALED mode (compositor downsamples to the 3840x2160 panel). Offered: 3840x2160 pixels @240/144/95/60 both as "looks like 1920x1080" (HiDPI, backing 3840x2160) and 1x 3840x2160 points. NSScreen at 144: min = max refresh 6.94 ms (no VRR exposed). Built-in: 3456x2234 @120 (min 8.33 ms, max 41.7 ms, granularity 4.17 ms). The Elgato is not connected tonight.
- Presenter selects, on the chosen screen, the mode whose **pixel size equals the panel's native size (3840x2160 on the LG)** at the wanted Hz, preferring the HiDPI 1920x1080-point variant; `drawableSize` = native pixels, `contentsScale` = backingScaleFactor, so nothing scales after us. Restore the previous mode at exit (also on Esc, SIGINT, crash path where possible). Built-in: keep native 3456x2234 @120.
- Layer colorspace option `--colorspace none|srgb|709` (default none: no ColorSync conversion, like Elgato passthrough). Same for real and predicted.

**Prediction engine (Fable's review items, all adopted):**
- Block match 8x8 at 640x360 is the default engine; VTOpticalFlow 640x360 behind `--motion vtof`. Switch by measured miss rate, not by default.
- Search radius and vector clamp defined in FULL-RES pixels (default ±96 px at 4K, i.e. ±16 low-res px at 640x360) and scaled per motion size (fixes D1). VTOF scale = exact ratio of sizes, not a calibration sample (D6).
- Output = `mix(B(q), B(q + a*d(q)), conf(q))` (confidence blends pixels; do NOT scale vectors). conf from residual (fade 15..40 codes), zero-vector preference (if zero-vector residual <= best + 2 codes, d = 0), static/HUD mask (pixel unchanged < 1 code over the last 8 real frames -> conf 0, dilated by one block).
- Field dilation toward the longer vector over 3x3 blocks before warping (reduces D8 leading-edge squeeze); clamp coordinates to the frame; no inpainting.
- Luma sampled Catmull-Rom (keeps predicted frames as sharp as real); chroma bilinear at the matching coordinate. Real and predicted frames go through ONE ycbcr->rgb function with matrix/range read from the buffer attachments.
- alpha for a slot = (slot target host time - B's arrival time) / measured game period, so a late slot gets the right alpha; alpha = 0 (repeat B) on cut, cadence break, gap other than the locked one, or confidence collapse.
- Verify step per Astra §3 (low-res full-step forecast vs next real C; suppress 1 s when worse).
- Deadline: if the prediction for a slot is not ready at its due time, show B (already on screen: present nothing) and count the miss.
- No retry-until-clean in any benchmark; report p99, p99.9, max and miss counts from the full run.

**Picture path:** `Picture.texture` is BGRA8Unorm at source size (both real and predicted, identical attachments). Presenter draws it to the drawable with one pass (straight copy when sizes match). Syphon publishes the real `Picture.texture`.

**Sources for tests:** testclips/colour{A,B,C,D}_4k60.mov (GTA 6 Day 8 stream, 1080p60 upscaled to 3840x2160 HEVC, 2:2 cadence, colourful, HUD + webcam overlay), colour{A..D}_4k30.mov (every other frame, 30 fps, 1:1), elgato_native_4k60.mov (true 4K capture, 2:2, low saturation), elgato_native_4k30.mov. FileSource modes: `--pace 60` (emit each file frame on 1/60 s slots), `--pace 30`, `--pace native`; `--loop`. A true-60-fps clip for half-step ground truth may be added as testclips/truth60_*.mov.

**Process:** one owner per file. Nobody edits another owner's file; report needed changes to the lead. Every file compiles with `Player/build.sh`. Shaders are runtime-compiled source strings, one shader file per owner (inside their own Swift file).
