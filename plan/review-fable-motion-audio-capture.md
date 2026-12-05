# Review: Motion, AudioOut, LiveSource — Claude Fable 5.2, 2026-11-29

From reading the code and the macOS SDK headers. I ran nothing; numbers are estimates.

| File | Verdict |
|---|---|
| `Motion.swift` | **ACCEPT WITH FIXES** (M1, M2 first) |
| `AudioOut.swift` | **ACCEPT WITH FIXES** (A1 is the likely underrun cause) |
| `LiveSource.swift` | **REJECT as written**: L1 throws on the first start. L1 and L2 fixed makes it acceptable |

## 1. Motion.swift

Sign, scale and units are right: matcher `B(p) ~ A(p+d)` (102), warp `B(q + alpha*d/lowSize)` (250), advection to `centre - alpha*v` (205), radius scaled from full-res pixels (688), VTOF exact size ratio (624). Luma and chroma share one coordinate and one confidence, so I expect no colour fringing.

**Deviations**
- **(a) advection: justified.** It is the real fix for D8; plain dilation hands the mover's vector to background blocks beside it.
- **(c) confidence at the source: justified.** It fixes D9 (camera-locked character over a pan). Cost: over a static background the trailing edge is kept too, so the silhouette stays and the interior slides.
- **(b) erode 2, grow 2: not proven safe**, see M1.
- **Leading-edge freeze vs HUD: keep the freeze.** A frozen edge looks like no frame generation there; a damaged HUD is a new artefact. Luma history cannot tell a static overlay from a flat background.

| # | Line | Defect and scenario | Fix | Sev |
|---|---|---|---|---|
| M1 | 530, 827, 160 | The static mask uses 6×6 averaged luma, then an opening of radius 2. Static elements thinner than 30 px at 4K are removed; under about 12 px they never register. Crosshair, ammo digits, subtitles and thin bars over a pan fade in place and ghost at `q - alpha*d` every other frame. Selftest 3 uses a 700×260 HUD and cannot see it. | Selftest with a 4 px crosshair, 16 px bar, 24 px text over a pan; export HUD crops from colourA. If they wobble, erode 0 or 1 and accept the PSNR cost. | High |
| M2 | 669-674, 986 | `_verdict` is sticky and one frame late. After a 1 s suppression the first new pair is judged with the old `false`: each bad verdict costs 2 s and two lock drops. | Read-and-clear in `verify()`, or tag with B's id. | Med |
| M3 | 985 | `maeF > 12` is a whole-frame mean. 20 % of the frame wrong by 40 codes gives 8: verify fires only on total failure. | Average over changed pixels (`abs(B-C) > 3`). | Med |
| M4 | 863-864 | Whole-frame fallback has no hysteresis: a pair near 0.25 toggles prediction, seen as pulsing judder. | Enter below 0.25, leave above 0.35. | Med |
| M5 | 198 | VTOF only: advect is 21×21 taps per flow pixel at alpha 0.5, about 100 M samples per slot. | Advect on an 8 px grid, or skip. | Med |
| M6 | 240-268 | No vector-consistency term (spec §3, 2 px). A mover over a differently moving background can halo. | Try `c *= 1 - smoothstep(1, 2, length(F(q) - Fbase(suv)))` on real clips first. | Low |
| M7 | 688 | 1440p input gives R = 24 (2.2× the candidates). Untimed. | Time the 1440p60 fallback. | Low |
| M8 | 870-933 | Per-frame heap traffic: arrays, sort, closures, about 25 string-keyed pipeline lookups. | Properties and fixed arrays. | Low |
| M9 | selftest 2 | "Bit-identical" is tested against Motion's own `convert_plain`, never `Video.prepare` (a fragment shader). | One cross-test at alpha 0. | Low |

Thread safety is sound: state on `work`, one GPU queue, shared values locked. `disableFallback` and `literalDilation` are unsynchronised but test-only.

## 2. AudioOut.swift

The formula matches the spec (806-824) and the trim sign is right. With `extra > 0` the capture age cancels: source time is `acoustic - V - trim`. The render callback takes no locks and allocates nothing. The resampler is stable; 100 ppm drift settles near 0.4 ms.

| # | Line | Defect and scenario | Fix | Sev |
|---|---|---|---|---|
| A1 | 811-824, 504 | **No margin at the write head.** With `extra = 0` the callback wants PTS `now - A` to `now - A + buffer`, but just before a chunk lands the newest sample is `now - A`: one callback per chunk runs dry. `A` is a slow mean, so a late chunk is not covered. FileSource stamps chunks at their start and its timer overshoots up to about 9 ms; with small V, `V - A - L` is below buffer plus overshoot. That gives a few underruns per second at about 6 chunks/s, consistent with 18-54 in 20 s. Live, the same holds whenever `L + A >= V`: **AirPods always**. | Peak-hold `A` (max over 1 s, slow decay) and floor the delay: `extra = max(buffer/rate + jitter, V + trim - A - L)`. Log `extra`, `A` and chunk lateness per underrun to confirm. | High |
| A2 | 131, 807-810 | The BlackHole tee is `synchronized: false`, so `extra` is always 0: about one click per capture chunk into OBS. Its underruns are not in `underruns` (73) or the CSV. | Same floor; add tee underruns to the trace. | High |
| A3 | 55-58 | V starts at 0, arrives after 0.5 s, then updates every 0.5 s. At 240 Hz the median can flip by 4.17 ms and the resampler chases it for 0.8 s. | Hold start until the first V; ignore changes under 2 ms. | Med |
| A4 | 75-88 | AirPods: status shows "added 0 ms" but not the unavoidable lag. | Print `max(0, A + L - V - trim)`. | Low |
| A5 | 40 | Routes are polled at 500 ms: up to half a second of silence on a switch. | Fine tonight. | Low |

## 3. LiveSource.swift

| # | Line | What breaks tomorrow | Fix | Sev |
|---|---|---|---|---|
| L1 | 171-178, 216 | The `defer` with `commitConfiguration()` is at function scope, so `startRunning()` runs inside an open configuration. `AVCaptureSession.h:586`: commit first, "otherwise an NSGenericException is thrown". The spike's `defer` sat in a helper that returned before start. | Commit after setting the durations, keep the device locked, start, then unlock. | Blocker |
| L2 | 95-105, 166 | `2vuy`, `yuvs`, BGRA and planar count as uncompressed and are delivered untouched, but `Video.swift:258` accepts only 420v/420f. A mode offered only as YUY2 gives no picture. | If the chosen subtype is not 420v/420f, request 420v in `videoSettings`. | High |
| L3 | 44, Main.swift | `onFault` is never wired: unplug, runtime error or format change only prints, and the last frame stays up (spec §1 wants invalidate and rebuild). | Wire to a pipeline reset or clean exit. | Med |
| L4 | 235-239 | Zero frames after 1 s is not a fault: PS5 HDCP on gives a silent black window. Delivered size and FourCC are logged, not checked. | Fault on `delivered == 0`, naming HDCP; compare the shape with the choice. | Med |
| L5 | 330-336 | Video PTS NaN means V never updates (audio stays in A1); NaN audio chunks are rejected whole. | Fall back to `arrival`, log once. | Low |
| L6 | 104, 118 | P010 (PS5 HDR on) is labelled "compressed" and, with `--allow-compressed`, converted without tone mapping. | Reject HDR formats by name. | Low |
| L7 | 151, 304 | Microphone denied aborts the whole start. | Degrade to video only. | Low |

Correct as written: the `best` ladder with uncompressed first (133-140), 59.94/29.97 matching, lock across start, mismatch check, KVO after our own changes, in-use guard, arrival stamped first, 48 kHz float stereo, both usage strings in Info.plist.

**Order:** L1, L2, A1/A2, M1 test and crops, M2, then L3/L4.
