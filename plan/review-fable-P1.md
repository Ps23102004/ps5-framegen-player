# Review of P1 (predict_probe) — Claude Fable 5.2, 2026-11-29

**Verdict: ACCEPT WITH FIXES.** Signs, scales and warp math are right. The quality ranking holds for luma at alpha 1.0 on one clip. The timing verdicts are weaker than the MET/MISSED labels suggest, and block match has a visible defect that PSNR hides.

Line numbers refer to `research/probes/predict_probe.swift`. Night logs used: block off/on and vtof off/on at 640x360, vtof on at 960.

## 1. Correctness

**Correct**
- Cadence (270-310): the threshold sits in a clean bimodal gap; 578 of 588 gaps are 2 slots. It is offline and uses whole-clip quantiles (295), so it is not the player's detector.
- `out(q) = B(q + alpha*conf*d)` with `B(p) ~ A(p+d)` (152): sign and low-to-full scaling are right.
- Both NV12 planes are warped with the same coordinates and share `ycc2rgb` (137); static pixels are bit-identical between `convert` and `warp`.

**Defects**

| # | Line | Defect | Changes numbers? |
|---|---|---|---|
| D1 | 125, 150, 90 | Vector clamp ±18 and search ±16 are in low-res pixels: ±54/±48 px at 4K for 1280x720, against ±108/±96 for 640x360. | Yes. Understates every @1280x720 quality row. |
| D2 | 935, 625 | "Clean" is relative (p99 ≤ 4×p50). A uniformly slow run passes: `m640_vtof_on.log` (p50 59 ms) and `vtofcb_on.log` (p50 62 ms) are labelled clean with llama-server at 63-69 %. | Yes. Both void; no valid vtofcb timing exists. |
| D3 | 935-939 | Retrying until p99 ≤ 4×p50 discards the tail that p99 measures. `block_on.log` attempt 2: p99 58 ms at 0.0 % other-process share, thrown away. | Yes, optimistic. |
| D4 | 665 | n=231: p99 is the third-worst sample of 7.7 s. | A 1-2 ms margin is noise. |
| D5 | 524 | Backward flow is chosen because it is listed first. A global shift cannot tell B's grid from A's, or a half-texel offset. Right in theory, unverified. | Unknown |
| D6 | 527 | VTOF scale taken from the first shift (4.0256), not 4.0. | 0.6 % |
| D7 | 443 | vtme16 at 640x360: 360/16 is not an integer, field misregistered by 2 %. | vtme16 only |
| D8 | 150-152 | Field sampled at the destination, not advected: a moving object keeps its leading edge and is squeezed. Confidence scales the vector and does not fall back. | In all quality rows |
| D9 | 133 | Static test uses only the current pair. Camera-locked content over moving background is dragged: in still `max3_pair0065` block warps the player car's tail lights, plate and minimap edge; VTOF keeps them. | PSNR barely sees it |
| D10 | 664 | rlo/rhi/tau tuned on the scored clip, which has 0 scene cuts. | In-sample |

**Metrics.** Luma only, alpha 1.0. Missed: chroma fringing, matrix or range errors, 30 Hz sharp/soft alternation (the bilinear warp at 153 softens predicted frames), HUD damage, overshoot then snap-back. Alpha 0.5, the shipped point, was never scored.

**Timing.** Chained wall time is the right headline. Limits:
- It starts from wrapped NV12 textures (237) and ends at an offscreen BGRA texture; capture conversion, drawable and present are excluded.
- Block motion GPU p50 is 2.0-3.0 ms with load off and 0.7-1.1 ms with load on: the load raises the GPU power state. A 4 ms in-process burn is not OBS.
- VTOF at 640x360 took 6.1 ms p50 (night) and 15.0 ms (28 Nov), both "clean". Only GPU time is monitored, not CPU.

## 2. Conclusions

- **VTOF best quality: supported** for luma, alpha 1.0, this clip (+1.0 dB over block, visibly cleaner in the still).
- **Block meets 12 ms p99 at 4K: weakly supported** at 640x360 (6.75 off; 9.53 and 10.80 on; max 11.51), subject to D3 and D4. At 1280x720 it misses under load (12.85).
- **VTOF at 1280x720 misses: supported** (27-33 ms).
- Unstated: VTOF at 640x360 meets with load off (9.78) and misses with load on (19.31).

Needed before choosing:
1. A 60 fps capture decimated to 30, scoring alpha 0.5 against real frames, on 3 or more games with cuts, menus and fast pans.
2. A block-match clip for the owner; the only clip is VTOF at 1440p.
3. Ten minutes in the real player with real OBS: p99.9, max, miss count, no retries.
4. A clean vtofcb timing, and the 720p rows after fixing D1.

## 3. Player recommendations

- **Method:** block at 640x360 by default; VTOF at 640x360 behind a switch until item 3 passes under load. Switch on measured miss rate.
- **Deadline:** if the prediction is late, show B again and count the miss.
- **Alpha:** 0.5 for the mid slot, scaled by the actual slot gap; 0 on cadence break, cut, or a gap other than 2.
- **Confidence:** `mix(B(q), warped, conf)`, not vector scaling.
- **Static/HUD mask:** a pixel unchanged over about 8 real frames gets conf 0, dilated one block. If the zero vector's residual is close to the best, take zero.
- **Holes:** dilate the field toward the longer vector (3x3 blocks) before warping; clamp at frame borders; no inpainting.
- **Verify:** when C arrives, compare the prediction with repeat-B in low-res luma; if worse for N frames, switch prediction off for a cool-down.
- **Colour:** one shader function for both paths, both planes warped, identical pixel format and colour attachments on real and predicted BGRA. Read matrix and range from the capture buffer. PS5 HDR needs a P010 path or HDR off.
- **Sharpness:** Catmull-Rom luma sampling in the warp.
- **Do not carry over:** D1 (use full-res pixels), D6, D8, vector-scaling confidence, in-sample thresholds as constants, retry-until-clean in any benchmark.
