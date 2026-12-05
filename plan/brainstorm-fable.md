# Brainstorm (Claude Fable 5.2): lower latency, 2–3 modes

Labels: **M(file)** measured, **H** read in the macOS 27 SDK header today, **E** estimate, **mem** from memory, unchecked. Times in ms. R = research/RESULTS.md.

## Findings

### 1 Prediction (extrapolation): feasible, and the only way to generate frames at real-only latency
- Flow: real frame Rn arrives and is shown at the next pick, exactly as in real-only. In parallel: motion Rn-1→Rn, warp Rn forward by α·motion (α = 0.5), show it one refresh later in place of the card's duplicate. Rn+1 then replaces the guess.
- **Added latency vs real-only: 0** (E). Mac-side ≈ 8.3 wait + 24.4 pick→presented (M(R), built-in panel) ≈ **33**, against ≈55 (N=1) and ≈66 (N=2) for interpolation.
- No ready-made API. No VideoToolbox or MetalFX header contains "extrapolat" (H, grep). The low-latency interpolator's phase "must be greater than 0 and less than 1.0" (H). `MTLFXFrameInterpolator` needs a game engine's depth and motion textures (H).
- Motion sources, none timed yet:
  - `VTMotionEstimationSession` (H, macOS 26+): block vectors, 16×16 or 4×4, in a CVPixelBuffer whose layout the header does not describe.
  - `VTOpticalFlowConfiguration` (H, 15.4+): dense forward and backward flow; probably too slow (mem).
  - Own Metal block match on 640×360 luma: 2–4 (E).
- Budget: Rn's arrival to the next pick is 16.7, so motion + warp must finish in ≈10 p99 (E). The warp is one full-screen pass; convert + bilinear at 3456×1944 is 0.63 p50 (M(R)).
- **The warp samples the full-resolution real frame**, so guessed frames are as sharp as real ones, at 1440p or 4K. Only the motion field is low-resolution.
- Artifacts: interpolation sees both ends and cannot overshoot; prediction can.
  - Acceleration, stops, direction changes: overshoot for one refresh, then snap back; a 30 Hz shake on edges.
  - Disocclusion: nothing to fill revealed background with; edges stretch.
  - HUD/text swims where motion leaks onto it. Cuts give garbage motion.
  - Verdict (E): equal to interpolation on steady pans and driving, visibly worse in fights and fast turns.
- Hiding errors:
  - α as a knob (0.3–0.5): under-predicting shrinks the overshoot.
  - Per-pixel confidence from match residual; low confidence shows the real pixel.
  - Static mask: pixels unchanged over the last few real frames never move (HUD).
  - Whole-frame fallback on a cut, broken cadence or very large motion.
  - Free self-check, the "verify" half of speculative decoding: when Rn+1 arrives, compare the full-step prediction with it; a large error switches prediction off for a second.
- Every fallback is "repeat the real frame", so a late or bad guess never leaves a hole and 60 presented fps holds.

### 2 Other latency tricks (all need the LG; none measured there)
| Trick | Expected gain (E) | Probe | Risk |
|---|---|---|---|
| VRR: `NSScreen.minimumRefreshInterval`, `maximumRefreshInterval`, `displayUpdateGranularity` (H; granularity 0 = "can update at any time") | removes the 8.3 mean wait and the 60.00 vs 59.94 beat | read the values on the LG; present real frames on arrival | LG or cable may not offer it on macOS; flicker |
| Direct-to-display: opaque layer at native size, no overlay | 0–16.7; the built-in runs sat one refresh after the slot (M(R)) and a notched panel may never have gone direct (E) | Metal HUD (`developerHUDProperties`, H) reports direct or composited (mem) | any overlay ends it |
| `displaySyncEnabled = NO` (H, default YES) | up to 16.7 | 240 fps camera; `presentedTime` may mislead | tearing |
| LG at 120/144 Hz fixed | wait 8.3 → 4.2; the built-in panel gained nothing at 120 (M(R)) | same matrix | worse pacing (M(R)) |
| Game Mode (full screen, games category) | fewer GPU spikes beside OBS: p99 40 → 25 (E; spikes M(R)) | A/B with OBS streaming | none |

Already in the plan: 2 drawables (H: only 2 or 3 allowed; 3 costs +16.7, M(R)). "Present on arrival" only helps with VRR or sync off; on a fixed grid the next pick already does it.

### 3 4K plan
- Bandwidth: 3840×2160×1.5×60 = 746 MB/s = 5.97 Gbit/s, more than a 5 Gbit/s link carries. Yet the Codex note records "2160p60 SDR on the recording feed", 8-bit NV12, 59.66 displayed fps (M, Smooth60-4K-Live-Verification.md). So the link is 10 Gbit/s or the feed is not what it seems: read the link speed and format list first.
- "4K real + 1080p midpoints": the 1080p midpoint costs 12.8–18.1 p50, 14.3–22.3 p99 under load (M(R)); idle unmeasured. That misses N=1's ≈8 window, so it runs at N=2: **≈66** (E). Fine detail and HUD flicker sharp/soft at 30 Hz; copying real pixels where nothing moves hides the HUD part.
- 4K real + **predicted** frames: sharp every frame, ≈33 (E), if the motion step fits.
- Per millisecond: staying at 1440p costs only the MetalFX upscale, 3.4–4.7 (M(R)). On a 1440p LG, 4K capture buys nothing. On a 4K LG it costs an OBS source change, 2.25× the bytes per frame and a new coexistence test: an optional mode, not the default.
- Stable 60: never write the format; T4 proves no rate reset. The owner switches the card to 4K in OBS, never the app.

## Modes
| | A "Predict" | B "Interp" | C "4K" |
|---|---|---|---|
| Input | 1440p 420v 60, OBS unchanged | same | 2160p NV12 60, OBS source changed |
| Generation | motion + warp of the real frame | VT midpoint at 720p (4.84 p50, 8.04 p99, M(R)), N=1 | C1: warp as A. C2: VT midpoint at 1080p, N=2 |
| Output | LG native, MetalFX | LG native, MetalFX | LG native |
| Mac-side latency (E) | 8.3 + 24.4 ≈ **33** | 33 + 16.7 to 21.7 ≈ **50–55** | C1 ≈ **33–35**; C2 33 + 33.4 ≈ **66** |
| Look | sharp; shake and stretch on fast changes | cleanest motion; soft midpoints | sharpest stills; C2 flickers on detail |
| Must pass first | P1, P2 | T4, T6 (existing) | P0, P4, then as A or B |

One key switches modes and real-only live. VRR or direct display (P3) would take up to 8–16 off every column (E).

## Probes, in order
| # | Measures | Pass bar | Owner | Reviewer | Hardware |
|---|---|---|---|---|---|
| P0 | LG modes, NSScreen refresh values, Elgato format list, USB link speed (read-only) | facts recorded; 4K60 NV12 listed or not | Claude Sonnet 5.5 | GPT 6.2 Astra | LG, Elgato |
| P1 | Motion cost on a recorded clip (three sources above) and warp at 1440p and 4K | motion + warp p99 ≤ 10 beside a second GPU process | Claude Opus 5.5 | Claude Fable 5.2 | no |
| P2 | Prediction quality offline: full-step prediction vs the actual next frame; the nine `motion_1..9` moments; a 60 s clip | ≥ 6 of 9 no worse than "minor"; owner prefers the clip to real-only | GPT 6.2 Sol | Claude Fable 5.2 | no |
| P3 | LG display matrix: 60/120/144, VRR, sync off, direct or composited, Game Mode | pick→presented p50 ≤ 16, 0 glitches per 15 s, camera-checked; else best found | Claude Sonnet 5.5 | GPT 6.2 Astra | LG, iPhone |
| P4 | T4 at 4K: OBS on a 4K source plus our no-write session, 30 min, 20 start/stops | format and frame duration never change; 60 ± 0.1 fps | GPT 6.2 Sol | GPT 6.2 Astra | LG, Elgato, OBS |
| P5 | Live mode A/B/C, 240 fps camera, ≥ 30 presses each | owner picks, numbers alongside | Claude Opus 5.5 | Claude Fable 5.2 | all |

P1 and P2 need no hardware and can start now.
